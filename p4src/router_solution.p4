/* -*- P4_16 -*- */
/*
 * P4 Static Router with Dynamic Flow Monitoring
 *
 * This P4 program implements a layer-3 router with:
 *   - IPv4 longest-prefix-match forwarding
 *   - ARP request/reply handling
 *   - ICMP error generation (echo reply, TTL exceeded, destination unreachable)
 *   - Flow tracking via registers for elephant flow detection
 *
 * STUDENT EXERCISES:
 *   Exercise A: Implement IPv4 forwarding (ipv4_forward action, ipv4_lpm table)
 *   Exercise B: Implement ICMP handling (echo reply, TTL exceeded, dest unreachable)
 *   Exercise C: Implement flow tracking (compute_flow_hash, update_flow_stats, classify_flow)
 */
#include <core.p4>
#include <v1model.p4>



const bit<16> TYPE_IPV4 = 0x800;
const bit<16> TYPE_ARP  = 0x806;
// CPU port for PacketIn (clone-to-controller)
const bit<9> CPU_PORT = 255;

const bit<8> PROTO_ICMP = 1;
const bit<8> PROTO_TCP  = 6;
const bit<8> PROTO_UDP  = 17;

const bit<16> ARP_OP_REQUEST = 1;
const bit<16> ARP_OP_REPLY   = 2;

const bit<8> ICMP_ECHO_REQUEST = 8;
const bit<8> ICMP_ECHO_REPLY = 0;
const bit<8> ICMP_DEST_UNREACHABLE = 3;
const bit<8> ICMP_TIME_EXCEEDED = 11;

const bit<8> ICMP_CODE_NET_UNREACHABLE = 0;
const bit<8> ICMP_CODE_HOST_UNREACHABLE = 1;
const bit<8> ICMP_CODE_PORT_UNREACHABLE = 3;
const bit<8> ICMP_CODE_TTL_EXCEEDED = 0;

// Flow classification constants
const bit<8> CLASS_MOUSE = 0;
const bit<8> CLASS_ELEPHANT = 1;
const bit<8> CLASS_STREAMING = 2;

// Thresholds for flow classification
const bit<32> ELEPHANT_THRESHOLD = 10;  // packets
const bit<48> ELEPHANT_BYTE_THRESHOLD = 1048576;  // 1MB
const bit<16> LARGE_PACKET_SIZE = 1400;   // bytes
const bit<16> SMALL_PACKET_SIZE = 100;    // bytes

const bit<16> DNS_PORT = 53;
const bit<16> HTTPS_PORT = 443;

typedef bit<9>  egressSpec_t;
typedef bit<48> macAddr_t;
typedef bit<32> ip4Addr_t;


header ethernet_t {
    macAddr_t dstAddr;
    macAddr_t srcAddr;
    bit<16>   etherType;
}

header ipv4_t {
    bit<4>    version;
    bit<4>    ihl;
    bit<8>    tos;
    bit<16>   totalLen;
    bit<16>   identification;
    bit<3>    flags;
    bit<13>   fragOffset;
    bit<8>    ttl;
    bit<8>    protocol;
    bit<16>   hdrChecksum;
    ip4Addr_t srcAddr;
    ip4Addr_t dstAddr;
}

header arp_t {
    bit<16> hwType;
    bit<16> protoType;
    bit<8>  hwAddrLen;
    bit<8>  protoAddrLen;
    bit<16> opcode;
    macAddr_t srcMac;
    ip4Addr_t srcIP;
    macAddr_t dstMac;
    ip4Addr_t dstIP;
}

header icmp_t {
    bit<8>  type;
    bit<8>  code;
    bit<16> checksum;
    bit<16> identifier;
    bit<16> seqNum;
}

header tcp_t {
    bit<16> srcPort;
    bit<16> dstPort;
    bit<32> seqNo;
    bit<32> ackNo;
    bit<4>  dataOffset;
    bit<3>  res;
    bit<3>  ecn;
    bit<6>  ctrl;
    bit<16> window;
    bit<16> checksum;
    bit<16> urgentPtr;
}

header udp_t {
    bit<16> srcPort;
    bit<16> dstPort;
    bit<16> length;
    bit<16> checksum;
}

struct metadata {
    ip4Addr_t   next_hop;
    bit<9>      egress_port;
    macAddr_t   next_hop_mac;
    macAddr_t   router_mac;
    ip4Addr_t   router_ip;
    bit<32>     flow_id;
    bit<32>     flow_packet_count;
    bit<48>     flow_byte_count;
    bit<8>      flow_class;
    bool        is_router_ip;
    bool        send_to_controller;
    bool        icmp_modified;
}

struct headers {
    ethernet_t  ethernet;
    arp_t       arp;
    ipv4_t      ipv4;
    icmp_t      icmp;
    tcp_t       tcp;
    udp_t       udp;
}



parser MyParser(packet_in packet,
                out headers hdr,
                inout metadata meta,
                inout standard_metadata_t standard_metadata) {

    state start {
        transition parse_ethernet;
    }

    state parse_ethernet {
        packet.extract(hdr.ethernet);
        transition select(hdr.ethernet.etherType) {
            TYPE_IPV4: parse_ipv4;
            TYPE_ARP:  parse_arp;
            default: accept;
        }
    }

    state parse_arp {
        packet.extract(hdr.arp);
        transition accept;
    }

    state parse_ipv4 {
        packet.extract(hdr.ipv4);
        transition select(hdr.ipv4.protocol) {
            PROTO_ICMP: parse_icmp;
            PROTO_TCP:  parse_tcp;
            PROTO_UDP:  parse_udp;
            default: accept;
        }
    }

    state parse_icmp {
        packet.extract(hdr.icmp);
        transition accept;
    }

    state parse_tcp {
        packet.extract(hdr.tcp);
        transition accept;
    }

    state parse_udp {
        packet.extract(hdr.udp);
        transition accept;
    }
}


control MyVerifyChecksum(inout headers hdr, inout metadata meta) {
    apply {
        verify_checksum(
            hdr.ipv4.isValid(),
            { hdr.ipv4.version,
              hdr.ipv4.ihl,
              hdr.ipv4.tos,
              hdr.ipv4.totalLen,
              hdr.ipv4.identification,
              hdr.ipv4.flags,
              hdr.ipv4.fragOffset,
              hdr.ipv4.ttl,
              hdr.ipv4.protocol,
              hdr.ipv4.srcAddr,
              hdr.ipv4.dstAddr },
            hdr.ipv4.hdrChecksum,
            HashAlgorithm.csum16);
    }
}


control MyIngress(inout headers hdr,
                  inout metadata meta,
                  inout standard_metadata_t standard_metadata) {

    
    // Flow tracking registers
    register<bit<32>>(8192) flow_packet_count;
    register<bit<48>>(8192) flow_byte_count;
    register<bit<48>>(8192) flow_last_seen;

    action drop() {
        mark_to_drop(standard_metadata);
    }

    // =========================================================================
    // TODO Exercise A: IPv4 Forwarding
    // =========================================================================
    // Implement the ipv4_forward action that:
    //   1. Sets the egress port (standard_metadata.egress_spec)
    //   2. Sets the destination MAC address (hdr.ethernet.dstAddr)
    //   3. Decrements the TTL (hdr.ipv4.ttl)
    //
    // Parameters:
    //   - dstAddr: Next-hop MAC address (provided by controller via P4Runtime)
    //   - port: Egress port number (provided by controller via P4Runtime)
    // =========================================================================
    action ipv4_forward(macAddr_t dstAddr, egressSpec_t port) {
        standard_metadata.egress_spec = port;
        hdr.ethernet.dstAddr = dstAddr;
        hdr.ipv4.ttl = hdr.ipv4.ttl - 1;
    }

    // =========================================================================
    // TODO Exercise A: IPv4 LPM Routing Table
    // =========================================================================
    // This table performs longest-prefix-match on the destination IP address.
    // The controller populates this table via P4Runtime WriteRequest.
    //
    // Key: hdr.ipv4.dstAddr with LPM (longest prefix match)
    // Actions: ipv4_forward (forward packet), drop (discard packet)
    //
    // When a packet arrives:
    //   1. Extract destination IP from IPv4 header
    //   2. Find longest matching prefix in table
    //   3. Execute associated action (forward or drop)
    // =========================================================================
    table ipv4_lpm {
        key = {
            hdr.ipv4.dstAddr: lpm;
        }
        actions = {
            ipv4_forward;
            drop;
            NoAction;
        }
        size = 1024;
        default_action = drop();
    }

    // =========================================================================
    // TODO Exercise B: ARP Reply Action
    // =========================================================================
    // Implement ARP reply generation. When a host sends an ARP request for
    // the router's IP, this action generates an ARP reply.
    //
    // Steps:
    //   1. Swap Ethernet src/dst addresses
    //   2. Set ARP opcode to REPLY (2)
    //   3. Swap ARP sender/target fields
    //   4. Set the router's MAC as the ARP source MAC
    //   5. Send packet back out the ingress port
    // =========================================================================
    action arp_reply(macAddr_t mac) {
        // Swap Ethernet addresses
        hdr.ethernet.dstAddr = hdr.ethernet.srcAddr;
        hdr.ethernet.srcAddr = mac;

        // Set ARP opcode to reply
        hdr.arp.opcode = ARP_OP_REPLY;

        // Swap sender/target in ARP
        macAddr_t tmp_mac = hdr.arp.dstMac;
        ip4Addr_t tmp_ip = hdr.arp.dstIP;

        hdr.arp.dstMac = hdr.arp.srcMac;
        hdr.arp.dstIP = hdr.arp.srcIP;

        hdr.arp.srcMac = mac;
        hdr.arp.srcIP = tmp_ip;

        // Send back out ingress port
        standard_metadata.egress_spec = standard_metadata.ingress_port;
    }

    table arp_table {
        key = {
            hdr.arp.dstIP: exact;
        }
        actions = {
            arp_reply;
            NoAction;
        }
        size = 1024;
        default_action = NoAction();
    }

    // Interface information (populated by controller)
    action set_interface_info(macAddr_t mac, ip4Addr_t ip) {
        meta.router_mac = mac;
        meta.router_ip = ip;
        meta.is_router_ip = (hdr.ipv4.dstAddr == ip);
    }

    table interface_info {
        key = {
            standard_metadata.ingress_port: exact;
        }
        actions = {
            set_interface_info;
            NoAction;
        }
        size = 64;
        default_action = NoAction();
    }

    // =========================================================================
    // TODO Exercise B: ICMP Echo Reply
    // =========================================================================
    // When the router receives a ping (ICMP Echo Request) destined to one of
    // its own IP addresses, it must generate an ICMP Echo Reply.
    //
    // Steps:
    //   1. Swap source and destination IP addresses
    //   2. Swap source and destination MAC addresses
    //   3. Change ICMP type from ECHO_REQUEST (8) to ECHO_REPLY (0)
    //   4. Zero the checksum (will be recalculated)
    //   5. Send back out the ingress port
    // =========================================================================
    action send_icmp_echo_reply() {
        // Swap IP addresses
        ip4Addr_t tmp_ip = hdr.ipv4.srcAddr;
        hdr.ipv4.srcAddr = hdr.ipv4.dstAddr;
        hdr.ipv4.dstAddr = tmp_ip;

        // Swap Ethernet addresses
        macAddr_t tmp_mac = hdr.ethernet.srcAddr;
        hdr.ethernet.srcAddr = hdr.ethernet.dstAddr;
        hdr.ethernet.dstAddr = tmp_mac;

        // Set ICMP type to reply
        hdr.icmp.type = ICMP_ECHO_REPLY;
        hdr.icmp.checksum = 0;

        standard_metadata.egress_spec = standard_metadata.ingress_port;
    }

    // =========================================================================
    // TODO Exercise B: ICMP Time Exceeded
    // =========================================================================
    // When a packet's TTL reaches 0, the router must send an ICMP Time Exceeded
    // message back to the original sender.
    //
    // Steps:
    //   1. Swap IP and MAC addresses (send back to source)
    //   2. Set ICMP type to TIME_EXCEEDED (11)
    //   3. Set ICMP code to TTL_EXCEEDED (0)
    //   4. Send back out the ingress port
    // =========================================================================
    action send_icmp_time_exceeded() {
        // Swap IP and Ethernet addresses
        ip4Addr_t tmp_ip = hdr.ipv4.srcAddr;
        hdr.ipv4.srcAddr = hdr.ipv4.dstAddr;
        hdr.ipv4.dstAddr = tmp_ip;

        macAddr_t tmp_mac = hdr.ethernet.srcAddr;
        hdr.ethernet.srcAddr = hdr.ethernet.dstAddr;
        hdr.ethernet.dstAddr = tmp_mac;

        // Set ICMP type and code
        hdr.icmp.type = ICMP_TIME_EXCEEDED;
        hdr.icmp.code = ICMP_CODE_TTL_EXCEEDED;
        hdr.icmp.checksum = 0;

        standard_metadata.egress_spec = standard_metadata.ingress_port;
    }

    // =========================================================================
    // TODO Exercise B: ICMP Destination Unreachable
    // =========================================================================
    // When the router cannot deliver a packet, it sends an ICMP Destination
    // Unreachable message. The code parameter specifies the reason:
    //   - NET_UNREACHABLE (0): No route to destination network
    //   - HOST_UNREACHABLE (1): Cannot reach specific host
    //   - PORT_UNREACHABLE (3): TCP/UDP to router's own IP (no listening service)
    // =========================================================================
    action send_icmp_dest_unreachable(bit<8> code) {
        ip4Addr_t tmp_ip = hdr.ipv4.srcAddr;
        hdr.ipv4.srcAddr = hdr.ipv4.dstAddr;
        hdr.ipv4.dstAddr = tmp_ip;

        macAddr_t tmp_mac = hdr.ethernet.srcAddr;
        hdr.ethernet.srcAddr = hdr.ethernet.dstAddr;
        hdr.ethernet.dstAddr = tmp_mac;

        hdr.icmp.type = ICMP_DEST_UNREACHABLE;
        hdr.icmp.code = code;
        hdr.icmp.checksum = 0;

        standard_metadata.egress_spec = standard_metadata.ingress_port;
    }

    // =========================================================================
    // TODO Exercise C: Flow Tracking - Compute Flow Hash
    // =========================================================================
    // This action computes a hash of the 5-tuple (src IP, dst IP, protocol,
    // src port, dst port) to identify a flow. The hash is used as an index
    // into the flow tracking registers.
    //
    // The hash function maps flows to one of 8192 register entries.
    // Collisions are possible but acceptable for elephant detection.
    // =========================================================================
    action compute_flow_hash() {
        bit<16> src_port = 0;
        bit<16> dst_port = 0;

        if (hdr.tcp.isValid()) {
            src_port = hdr.tcp.srcPort;
            dst_port = hdr.tcp.dstPort;
        } else if (hdr.udp.isValid()) {
            src_port = hdr.udp.srcPort;
            dst_port = hdr.udp.dstPort;
        }

        hash(meta.flow_id,
             HashAlgorithm.crc32,
             (bit<32>)0,
             { hdr.ipv4.srcAddr,
               hdr.ipv4.dstAddr,
               hdr.ipv4.protocol,
               src_port,
               dst_port },
             (bit<32>)8192);
    }

    // =========================================================================
    // TODO Exercise C: Flow Tracking - Update Flow Statistics
    // =========================================================================
    // This action updates per-flow packet and byte counters in registers.
    // Registers persist across packets, allowing cumulative statistics.
    //
    // The controller reads these registers via P4Runtime ReadRequest to
    // detect elephant flows (flows exceeding threshold).
    //
    // Steps:
    //   1. Read current packet count from register
    //   2. Read current byte count from register
    //   3. Increment both counters
    //   4. Write updated values back to registers
    //   5. Update timestamp for last seen
    // =========================================================================
    action update_flow_stats() {
        bit<32> pkt_count;
        bit<48> byte_count;

        // Read current counts
        flow_packet_count.read(pkt_count, meta.flow_id);
        flow_byte_count.read(byte_count, meta.flow_id);

        // Increment counts
        pkt_count = pkt_count + 1;
        byte_count = byte_count + (bit<48>)hdr.ipv4.totalLen;

        // Write back
        flow_packet_count.write(meta.flow_id, pkt_count);
        flow_byte_count.write(meta.flow_id, byte_count);
        flow_last_seen.write(meta.flow_id, standard_metadata.ingress_global_timestamp);

        // Store in metadata for classification
        meta.flow_packet_count = pkt_count;
        meta.flow_byte_count = byte_count;
    }

    // =========================================================================
    // TODO Exercise C: Flow Tracking - Classify Flow
    // =========================================================================
    // This action classifies flows based on their characteristics:
    //   - MOUSE: Small, short-lived flows (e.g., DNS queries)
    //   - ELEPHANT: Large flows exceeding packet/byte thresholds
    //   - STREAMING: Medium flows (e.g., HTTPS video)
    //
    // When an elephant flow is detected, meta.send_to_controller is set to
    // true, which triggers the packet to be cloned to the controller via
    // clone(CloneType.I2E, 100). The cloned packet is sent to CPU port 255
    // as a PacketIn message over the P4Runtime StreamChannel.
    //
    // This approach is used because BMv2's P4Runtime does not support direct
    // register reads. Instead, the data plane notifies the controller by
    // cloning the actual packet, allowing the controller to extract the
    // 5-tuple (src_ip, dst_ip, protocol, src_port, dst_port) and apply
    // the appropriate policy (drop, redirect, etc.).
    //
    // This is the core of SDN: data plane detects, control plane decides.
    // =========================================================================
    action classify_flow() {
        // Default classification
        meta.flow_class = CLASS_MOUSE;
        meta.send_to_controller = false;

        // DNS traffic: small packets, UDP port 53
        if (hdr.udp.isValid() &&
            (hdr.udp.srcPort == DNS_PORT || hdr.udp.dstPort == DNS_PORT) &&
            hdr.ipv4.totalLen < SMALL_PACKET_SIZE) {
            meta.flow_class = CLASS_MOUSE;
        }
        // Elephant flows: large number of packets or bytes
        else if (meta.flow_packet_count > ELEPHANT_THRESHOLD ||
                 meta.flow_byte_count > ELEPHANT_BYTE_THRESHOLD) {
            meta.flow_class = CLASS_ELEPHANT;
            meta.send_to_controller = true;  // Notify controller
        }
        // HTTPS streaming: TCP port 443 with moderate traffic
        else if (hdr.tcp.isValid() &&
                 (hdr.tcp.srcPort == HTTPS_PORT || hdr.tcp.dstPort == HTTPS_PORT)) {
            meta.flow_class = CLASS_STREAMING;
        }
        // Large packets but not yet elephant
        else if (hdr.ipv4.totalLen > LARGE_PACKET_SIZE) {
            meta.flow_class = CLASS_STREAMING;
        }
    }

    apply {
        // Initialize metadata
        meta.is_router_ip = false;
        meta.send_to_controller = false;
        meta.icmp_modified = false;

        // Check interface info for IPv4 packets
        if (hdr.ipv4.isValid()) {
            interface_info.apply();
        }

        // Handle ARP packets
        if (hdr.arp.isValid() && hdr.arp.opcode == ARP_OP_REQUEST) {
            if (arp_table.apply().hit) {
                // ARP reply sent, done
                return;
            }
        }

        // Handle IPv4 packets
        if (hdr.ipv4.isValid()) {

            // Check TTL before processing
            if (hdr.ipv4.ttl <= 1) {
                send_icmp_time_exceeded();
                return;
            }

            // Check if packet is destined to router
            if (meta.is_router_ip) {
                if (hdr.icmp.isValid() && hdr.icmp.type == ICMP_ECHO_REQUEST) {
                    send_icmp_echo_reply();
                } else if (hdr.tcp.isValid() || hdr.udp.isValid()) {
                    send_icmp_dest_unreachable(ICMP_CODE_PORT_UNREACHABLE);
                } else {
                    drop();
                }
                return;
            }

            // Exercise C: Flow classification
            compute_flow_hash();
            update_flow_stats();
            classify_flow();

            // If elephant flow detected, clone to controller
            if (meta.send_to_controller) {
                clone(CloneType.I2E, 100);
            }

            // Forward the packet using routing table
            if (!ipv4_lpm.apply().hit) {
                // No route found - send ICMP Network Unreachable
                send_icmp_dest_unreachable(ICMP_CODE_NET_UNREACHABLE);
            }
        }
    }
}

control MyEgress(inout headers hdr,
                 inout metadata meta,
                 inout standard_metadata_t standard_metadata) {

    action set_src_mac(macAddr_t mac) {
        hdr.ethernet.srcAddr = mac;
    }

    table egress_interface_mac {
        key = {
            standard_metadata.egress_port: exact;
        }
        actions = {
            set_src_mac;
            NoAction;
        }
        size = 64;
        default_action = NoAction();
    }

    apply {
        // Check if this is a cloned packet for the controller
        // instance_type: 0=normal, 1=ingress clone, 2=egress clone
        if (standard_metadata.instance_type == 1) {
            // This is a cloned packet - send to CPU port
            // The original packet continues to its destination
            standard_metadata.egress_spec = CPU_PORT;
        } else {
            // Normal packet - set source MAC based on egress port
            egress_interface_mac.apply();
        }
    }
}


control MyComputeChecksum(inout headers  hdr, inout metadata meta) {
    apply {
        update_checksum(
            hdr.ipv4.isValid(),
            { hdr.ipv4.version,
              hdr.ipv4.ihl,
              hdr.ipv4.tos,
              hdr.ipv4.totalLen,
              hdr.ipv4.identification,
              hdr.ipv4.flags,
              hdr.ipv4.fragOffset,
              hdr.ipv4.ttl,
              hdr.ipv4.protocol,
              hdr.ipv4.srcAddr,
              hdr.ipv4.dstAddr },
            hdr.ipv4.hdrChecksum,
            HashAlgorithm.csum16);

        update_checksum(
            hdr.icmp.isValid() && meta.icmp_modified,
            { hdr.icmp.type,
              hdr.icmp.code,
              hdr.icmp.identifier,
              hdr.icmp.seqNum },
            hdr.icmp.checksum,
            HashAlgorithm.csum16);
    }
}


control MyDeparser(packet_out packet, in headers hdr) {
    apply {
        packet.emit(hdr.ethernet);
        packet.emit(hdr.arp);
        packet.emit(hdr.ipv4);
        packet.emit(hdr.icmp);
        packet.emit(hdr.tcp);
        packet.emit(hdr.udp);
    }
}


V1Switch(
    MyParser(),
    MyVerifyChecksum(),
    MyIngress(),
    MyEgress(),
    MyComputeChecksum(),
    MyDeparser()
) main;
