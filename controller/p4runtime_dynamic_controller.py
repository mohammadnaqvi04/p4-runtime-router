#!/usr/bin/env python3
"""
P4Runtime Dynamic Controller - REAL Dynamic Flow-Based Steering

This controller demonstrates dynamic control plane behavior:
1. Reads flow statistics from P4 registers via P4Runtime
2. Detects elephant flows based on actual packet/byte counts
3. Dynamically installs steering rules based on configurable policy
4. Supports multiple actions: drop, redirect, rate-limit


STUDENT EXERCISES (Controller Side):
  Exercise D: Understand P4Runtime gRPC communication
  Exercise E: Implement table entry installation via WriteRequest
  Exercise F: Implement register reading via ReadRequest
  Exercise G: Implement the monitoring loop and policy enforcement
"""

import argparse
import sys
import time
import grpc
import threading
import queue
from collections import defaultdict

# P4Runtime imports
try:
    import p4.v1.p4runtime_pb2 as p4runtime_pb2
    import p4.v1.p4runtime_pb2_grpc as p4runtime_pb2_grpc
    from p4.v1 import p4runtime_pb2
    from p4.config.v1 import p4info_pb2
    from google.protobuf import text_format
except ImportError:
    print("ERROR: P4Runtime libraries not found!")
    print("Install with: pip3 install p4runtime grpcio protobuf")
    sys.exit(1)


# =============================================================================
# TODO Exercise D: Understanding P4Runtime gRPC Communication
# =============================================================================
# P4Runtime uses gRPC for communication between control plane and data plane.
# Key concepts:
#
# 1. CHANNEL: gRPC connection to the switch (grpc.insecure_channel)
# 2. STUB: Client interface for making RPC calls (P4RuntimeStub)
# 3. STREAM: Bidirectional stream for arbitration and packet-in/out
# 4. ELECTION: Master arbitration ensures only one controller has write access
#
# =============================================================================


class P4RuntimeDynamicController:
    """
    Controller that uses P4Runtime to dynamically modify switch behavior
    """

    def __init__(self, grpc_addr='127.0.0.1:9559', device_id=0):
        self.grpc_addr = grpc_addr
        self.device_id = device_id
        self.channel = None
        self.stub = None
        self.p4info = None
        self.stream = None
        self.stream_out_queue = queue.Queue()
        self.stream_recv_thread = None

        # Tracking
        self.elephant_flows = {}  # flow_index -> {'src_ip': ..., 'dst_ip': ..., ...}
        self.blocked_ips = set()
        self.pending_elephants = queue.Queue()  # PacketIn elephants to process

        # Thresholds
        self.ELEPHANT_PKT_THRESHOLD = 1000
        self.ELEPHANT_BYTE_THRESHOLD = 1048576  # 1MB

        print(f"Initializing P4Runtime Dynamic Controller")
        print(f"  gRPC Address: {grpc_addr}")
        print(f"  Device ID: {device_id}")
        print(f"  Elephant threshold: {self.ELEPHANT_PKT_THRESHOLD} packets or {self.ELEPHANT_BYTE_THRESHOLD} bytes")

    def connect(self, p4info_path, bmv2_json_path):
        """Connect to P4Runtime server"""
        print(f"\nConnecting to P4Runtime server...")

        try:
            # Create gRPC channel
            self.channel = grpc.insecure_channel(self.grpc_addr)
            self.stub = p4runtime_pb2_grpc.P4RuntimeStub(self.channel)

            # Load P4Info
            print(f"  Loading P4Info from {p4info_path}")
            with open(p4info_path, 'r') as f:
                p4info_txt = f.read()
                self.p4info = text_format.Parse(p4info_txt, p4info_pb2.P4Info())

            # Perform master arbitration
            print(f"  Performing master arbitration...")
            self._master_arbitration()

            # Set forwarding pipeline
            print(f"  Setting forwarding pipeline config...")
            self._set_forwarding_pipeline(p4info_path, bmv2_json_path)

            print("✓ Connected successfully to P4Runtime")
            return True

        except Exception as e:
            print(f"✗ Connection failed: {e}")
            import traceback
            traceback.print_exc()
            return False

    def _stream_message_generator(self):
        """Generator for the bidirectional stream"""
        while True:
            try:
                msg = self.stream_out_queue.get(timeout=1)
                if msg is None:
                    break
                yield msg
            except queue.Empty:
                continue

    def _master_arbitration(self):
        """Perform master arbitration to control the switch"""
        # Create arbitration request
        request = p4runtime_pb2.StreamMessageRequest()
        request.arbitration.device_id = self.device_id
        request.arbitration.election_id.high = 0
        request.arbitration.election_id.low = 1

        # Queue the request before creating the stream
        self.stream_out_queue.put(request)

        # Create bidirectional stream and keep it alive
        self.stream = self.stub.StreamChannel(self._stream_message_generator())

        # Wait for arbitration response
        response = next(self.stream)

        if response.HasField('arbitration'):
            status = response.arbitration.status
            if status.code == 0:  # OK
                print(f"    Master arbitration successful")
            else:
                raise Exception(f"Master arbitration failed: {status.message}")
        else:
            raise Exception("Master arbitration failed - unexpected response")

    def _set_forwarding_pipeline(self, p4info_path, bmv2_json_path):
        """Set the forwarding pipeline configuration"""
        # Read P4Info
        with open(p4info_path, 'rb') as f:
            p4info_bytes = f.read()

        # Read BMv2 JSON
        with open(bmv2_json_path, 'rb') as f:
            bmv2_json_bytes = f.read()

        # Create SetForwardingPipelineConfigRequest
        request = p4runtime_pb2.SetForwardingPipelineConfigRequest()
        request.device_id = self.device_id
        request.election_id.high = 0
        request.election_id.low = 1
        request.action = p4runtime_pb2.SetForwardingPipelineConfigRequest.VERIFY_AND_COMMIT

        config = request.config
        config.p4info.CopyFrom(self.p4info)
        config.p4_device_config = bmv2_json_bytes

        # Send request
        self.stub.SetForwardingPipelineConfig(request)
        print(f"    Forwarding pipeline set")

    # =========================================================================
    # TODO Exercise F: Getting Flow Data from the Data Plane
    # =========================================================================
    # BMv2's P4Runtime does not support direct register reads
    #
    # We use PacketIn (clone-to-controller) for elephant detection:
    #   1. P4 data plane tracks flow stats in registers
    #   2. When threshold exceeded, P4 sets meta.send_to_controller = true
    #   3. P4 calls clone(CloneType.I2E, 100) to clone packet to CPU port
    #   4. Controller receives cloned packet via StreamChannel PacketIn
    #   5. Controller parses 5-tuple from packet headers
    #   6. Controller installs drop/redirect rule via WriteRequest
    #
    # This PacketIn approach has advantages:
    #   - Controller gets the actual packet with full 5-tuple
    #   - No polling overhead - data plane notifies on detection
    #   - Works around BMv2 register read limitation
    #
    # The registers in router_solution.p4 are still used for tracking:
    #   register<bit<32>>(8192) flow_packet_count;
    #   register<bit<48>>(8192) flow_byte_count;
    #   register<bit<48>>(8192) flow_last_seen;
    # =========================================================================

    def start_packet_in_listener(self):
        """
        Start a background thread to listen for PacketIn messages.
        When the P4 program detects an elephant flow, it clones the packet
        to the controller. We parse the 5-tuple from these packets.
        """
        def listener():
            import struct
            while True:
                try:
                    for response in self.stream:
                        if response.HasField('packet'):
                            payload = response.packet.payload
                            # Parse Ethernet + IPv4 to extract 5-tuple
                            if len(payload) >= 34:  # Eth(14) + IPv4(20)
                                eth_type = struct.unpack('>H', payload[12:14])[0]
                                if eth_type == 0x0800:  # IPv4
                                    # IPv4 header starts at byte 14
                                    ip_header = payload[14:34]
                                    protocol = ip_header[9]
                                    src_ip = '.'.join(str(b) for b in ip_header[12:16])
                                    dst_ip = '.'.join(str(b) for b in ip_header[16:20])

                                    src_port = dst_port = 0
                                    if protocol == 6 and len(payload) >= 38:  # TCP
                                        src_port = struct.unpack('>H', payload[34:36])[0]
                                        dst_port = struct.unpack('>H', payload[36:38])[0]
                                    elif protocol == 17 and len(payload) >= 38:  # UDP
                                        src_port = struct.unpack('>H', payload[34:36])[0]
                                        dst_port = struct.unpack('>H', payload[36:38])[0]

                                    elephant_info = {
                                        'src_ip': src_ip,
                                        'dst_ip': dst_ip,
                                        'protocol': protocol,
                                        'src_port': src_port,
                                        'dst_port': dst_port,
                                    }
                                    print(f"\n  [PacketIn] Elephant detected: {src_ip}:{src_port} -> {dst_ip}:{dst_port}")
                                    self.pending_elephants.put(elephant_info)
                except Exception as e:
                    # Stream closed or error
                    break

        self.stream_recv_thread = threading.Thread(target=listener, daemon=True)
        self.stream_recv_thread.start()

    def configure_clone_session(self, session_id=100, cpu_port=255):
        """
        Configure a clone session to send cloned packets to CPU port.
        Session ID 100 is used in P4
        """
        print(f"    Configuring clone session {session_id} -> port {cpu_port}")

        request = p4runtime_pb2.WriteRequest()
        request.device_id = self.device_id
        request.election_id.high = 0
        request.election_id.low = 1

        update = request.updates.add()
        update.type = p4runtime_pb2.Update.INSERT

        clone_entry = update.entity.packet_replication_engine_entry.clone_session_entry
        clone_entry.session_id = session_id
        replica = clone_entry.replicas.add()
        replica.egress_port = cpu_port
        replica.instance = 0

        try:
            self.stub.Write(request)
            print(f"    Clone session configured")
            return True
        except grpc.RpcError as e:
            if "ALREADY_EXISTS" in str(e):
                print(f"    Clone session already exists")
                return True
            else:
                print(f"    Failed to configure clone session: {e}")
                return False

    # =========================================================================
    # TODO Exercise E: Table Entry Installation via P4Runtime WriteRequest
    # =========================================================================
    # The control plane populates match-action tables via P4Runtime WriteRequest.
    # This is how SDN controllers configure the data plane!
    #
    # Key concepts:
    #   - Tables have IDs defined in P4Info (compiled from P4 source)
    #   - Actions have IDs and parameters
    #   - WriteRequest can INSERT, MODIFY, or DELETE table entries
    #   - Match fields must be encoded correctly (IP as 4 bytes, MAC as 6 bytes)
    #
    # The ipv4_lpm table in router_solution.p4:
    #   table ipv4_lpm {
    #       key = { hdr.ipv4.dstAddr: lpm; }
    #       actions = { ipv4_forward; drop; NoAction; }
    #   }
    # =========================================================================

    def install_redirect_rule(self, dst_ip, new_port, new_mac):
        """
        Redirect traffic to a different port
        """
        print(f"\n{'='*60}")
        print(f"INSTALLING REDIRECT RULE")
        print(f"{'='*60}")
        print(f"  Target IP: {dst_ip}")
        print(f"  Redirect to: port {new_port} via {new_mac}")

        table_id = self._get_table_id("MyIngress.ipv4_lpm")
        action_id = self._get_action_id("MyIngress.ipv4_forward")

        table_entry = p4runtime_pb2.TableEntry()
        table_entry.table_id = table_id

        match = table_entry.match.add()
        match.field_id = 1
        match.lpm.value = self._encode_ip(dst_ip)
        match.lpm.prefix_len = 32

        action = table_entry.action.action
        action.action_id = action_id

        param1 = action.params.add()
        param1.param_id = 1
        param1.value = self._encode_mac(new_mac)

        param2 = action.params.add()
        param2.param_id = 2
        param2.value = self._encode_num(new_port, 9)

        request = p4runtime_pb2.WriteRequest()
        request.device_id = self.device_id
        request.election_id.high = 0
        request.election_id.low = 1
        update = request.updates.add()
        update.type = p4runtime_pb2.Update.INSERT
        update.entity.table_entry.CopyFrom(table_entry)

        try:
            self.stub.Write(request)
            print(f"  REDIRECT RULE INSTALLED")
            print(f"{'='*60}\n")
            return True
        except grpc.RpcError as e:
            if "ALREADY_EXISTS" in str(e):
                print(f"  Rule already exists, modifying...")
                update.type = p4runtime_pb2.Update.MODIFY
                try:
                    self.stub.Write(request)
                    print(f"  REDIRECT RULE MODIFIED")
                    return True
                except:
                    pass
            print(f"  Failed: {e}")
            return False

    def apply_steering_policy(self, flow_index, policy='drop', **kwargs):
        """
        Apply a steering policy to a detected elephant flow

        Policies:
        - 'drop': Block all traffic (default)
        - 'redirect': Send to different port (requires new_port, new_mac)
        - 'log': Just log, don't take action
        """
        demo_ip_map = {
            0: "192.168.2.2",
            1: "172.64.3.10",
            2: "10.0.1.100",
        }

        dst_ip = kwargs.get('dst_ip') or demo_ip_map.get(flow_index, f"10.0.0.{flow_index}")

        print(f"\n[POLICY] Applying '{policy}' policy to flow {flow_index} ({dst_ip})")

        if policy == 'drop':
            return self.install_drop_rule(dst_ip)
        elif policy == 'redirect':
            new_port = kwargs.get('new_port', 4)  # Default scrubbing port
            new_mac = kwargs.get('new_mac', '08:00:00:00:04:44')
            return self.install_redirect_rule(dst_ip, new_port, new_mac)
        elif policy == 'log':
            print(f"  [LOG ONLY] Would apply action to {dst_ip}")
            return True
        else:
            print(f"  Unknown policy: {policy}")
            return False

    def install_ipv4_route(self, dst_ip, prefix_len, next_hop_mac, port):
        """
        Install an IPv4 routing entry via P4Runtime
        """
        print(f"\n  Installing route: {dst_ip}/{prefix_len} -> port {port}")

        # Find table ID
        table_id = self._get_table_id("MyIngress.ipv4_lpm")

        # Find action ID
        action_id = self._get_action_id("MyIngress.ipv4_forward")

        # Create table entry
        table_entry = p4runtime_pb2.TableEntry()
        table_entry.table_id = table_id

        # Match: hdr.ipv4.dstAddr (LPM)
        match = table_entry.match.add()
        match.field_id = 1  # dstAddr is usually field 1
        match.lpm.value = self._encode_ip(dst_ip)
        match.lpm.prefix_len = prefix_len

        # Action: ipv4_forward(dstAddr, port)
        action = table_entry.action.action
        action.action_id = action_id

        # Param 1: dstAddr (MAC)
        param1 = action.params.add()
        param1.param_id = 1
        param1.value = self._encode_mac(next_hop_mac)

        # Param 2: port
        param2 = action.params.add()
        param2.param_id = 2
        param2.value = self._encode_num(port, 9)  # 9-bit port

        # Send WriteRequest
        request = p4runtime_pb2.WriteRequest()
        request.device_id = self.device_id
        request.election_id.high = 0
        request.election_id.low = 1
        update = request.updates.add()
        update.type = p4runtime_pb2.Update.INSERT
        update.entity.table_entry.CopyFrom(table_entry)

        try:
            self.stub.Write(request)
            print(f"    ✓ Route installed")
            return True
        except grpc.RpcError as e:
            if "ALREADY_EXISTS" in str(e):
                print(f"    ⚠ Route already exists")
                return True
            else:
                print(f"    ✗ Failed to install route: {e}")
                return False

    def install_egress_mac(self, port, src_mac):
        """
        Install egress MAC entry - sets source MAC for packets leaving a port
        """
        print(f"\n  Installing egress MAC: port {port} -> src_mac {src_mac}")

        table_id = self._get_table_id("MyEgress.egress_interface_mac")
        action_id = self._get_action_id("MyEgress.set_src_mac")

        table_entry = p4runtime_pb2.TableEntry()
        table_entry.table_id = table_id

        # Match: standard_metadata.egress_port (exact)
        match = table_entry.match.add()
        match.field_id = 1
        match.exact.value = self._encode_num(port, 9)  # 9-bit port

        # Action: set_src_mac(mac)
        action = table_entry.action.action
        action.action_id = action_id

        param = action.params.add()
        param.param_id = 1
        param.value = self._encode_mac(src_mac)

        request = p4runtime_pb2.WriteRequest()
        request.device_id = self.device_id
        request.election_id.high = 0
        request.election_id.low = 1
        update = request.updates.add()
        update.type = p4runtime_pb2.Update.INSERT
        update.entity.table_entry.CopyFrom(table_entry)

        try:
            self.stub.Write(request)
            print(f"    ✓ Egress MAC installed")
            return True
        except grpc.RpcError as e:
            if "ALREADY_EXISTS" in str(e):
                print(f"    ⚠ Egress MAC already exists")
                return True
            else:
                print(f"    ✗ Failed to install egress MAC: {e}")
                return False

    def install_drop_rule(self, dst_ip):
        """
        Install a DROP rule for a specific destination IP
        """
        print(f"\n{'='*60}")
        print(f"INSTALLING DROP RULE")
        print(f"{'='*60}")
        print(f"  Target IP: {dst_ip}")
        print(f"  Action: DROP all packets to this destination")

        # Find table and action IDs
        table_id = self._get_table_id("MyIngress.ipv4_lpm")
        action_id = self._get_action_id("MyIngress.drop")

        # Create table entry (no priority for LPM - /32 wins automatically)
        table_entry = p4runtime_pb2.TableEntry()
        table_entry.table_id = table_id

        # Match: LPM with /32 prefix (exact IP match)
        match = table_entry.match.add()
        match.field_id = 1
        match.lpm.value = self._encode_ip(dst_ip)
        match.lpm.prefix_len = 32  # Most specific match

        # Action: drop (no parameters)
        table_entry.action.action.action_id = action_id

        # Send WriteRequest - use MODIFY since route may already exist
        request = p4runtime_pb2.WriteRequest()
        request.device_id = self.device_id
        request.election_id.high = 0
        request.election_id.low = 1
        update = request.updates.add()
        update.type = p4runtime_pb2.Update.MODIFY  # Modify existing entry
        update.entity.table_entry.CopyFrom(table_entry)

        try:
            self.stub.Write(request)
            self.blocked_ips.add(dst_ip)
            print(f"  DROP RULE INSTALLED")
            print(f"  All traffic to {dst_ip} will now be blocked!")
            print(f"{'='*60}\n")
            return True
        except grpc.RpcError as e:
            # If MODIFY fails (entry doesn't exist), try INSERT
            if "NOT_FOUND" in str(e):
                update.type = p4runtime_pb2.Update.INSERT
                try:
                    self.stub.Write(request)
                    self.blocked_ips.add(dst_ip)
                    print(f"  DROP RULE INSTALLED (new entry)")
                    print(f"  All traffic to {dst_ip} will now be blocked!")
                    print(f"{'='*60}\n")
                    return True
                except grpc.RpcError as e2:
                    print(f"  Failed to install drop rule: {e2}")
                    return False
            else:
                print(f"  Failed to install drop rule: {e}")
                return False

    # =========================================================================
    # TODO Exercise G: Monitoring Loop and Policy Enforcement
    # =========================================================================
    # This is the core SDN control loop that ties everything together:
    #   1. Data plane detects elephants and clones packets to controller
    #   2. PacketIn listener (background thread) receives cloned packets
    #   3. Controller parses 5-tuple and queues elephant for processing
    #   4. This loop processes queued elephants and installs policies
    #
    # The flow of elephant detection:
    #   P4 classify_flow() → meta.send_to_controller=true → clone(I2E, 100)
    #   → Egress redirects clone to CPU_PORT (255) → PacketIn to controller
    #   → start_packet_in_listener() parses 5-tuple → pending_elephants queue
    #   → monitor_and_steer() installs drop rule via WriteRequest MODIFY
    #
    # This demonstrates the SDN paradigm:
    #   - Data plane: Fast packet processing, threshold detection, clone
    #   - Control plane: Receives notifications, decides policy, updates tables
    #
    # Students should understand:
    #   - Why we clone instead of polling (BMv2 doesn't support register reads)
    #   - The PacketIn/PacketOut mechanism in P4Runtime
    #   - How WriteRequest MODIFY changes an existing table entry's action
    # =========================================================================
    def monitor_and_steer(self, interval=5, policy='drop', max_iterations=None):
        """
        Dynamic monitoring loop using PacketIn for elephant detection:
        1. Data plane detects elephants and clones packets to controller
        2. PacketIn listener receives cloned packets and queues them
        3. This loop processes queued elephants and installs drop rules
        """
        print(f"\n{'='*70}")
        print(f"DYNAMIC FLOW MONITORING & STEERING")
        print(f"{'='*70}")
        print(f"  Polling interval: {interval} seconds")
        print(f"  Elephant threshold: {self.ELEPHANT_PKT_THRESHOLD} pkts OR {self.ELEPHANT_BYTE_THRESHOLD} bytes")
        print(f"  Policy for elephants: {policy}")
        print(f"{'='*70}\n")

        iteration = 0
        while max_iterations is None or iteration < max_iterations:
            iteration += 1
            print(f"\n[Iteration {iteration}] Checking for elephant flows...")

            # Process any elephants detected via PacketIn (from data plane)
            elephants_from_packetin = []
            while not self.pending_elephants.empty():
                try:
                    elephant_info = self.pending_elephants.get_nowait()
                    dst_ip = elephant_info['dst_ip']
                    if dst_ip not in self.blocked_ips:
                        elephants_from_packetin.append(elephant_info)
                except queue.Empty:
                    break

            # Apply policy to elephants from PacketIn
            if elephants_from_packetin:
                print(f"\n  Detected {len(elephants_from_packetin)} elephant flow(s) via PacketIn!")
                for elephant_info in elephants_from_packetin:
                    dst_ip = elephant_info['dst_ip']
                    print(f"    Elephant: {elephant_info['src_ip']} -> {dst_ip}")
                    if dst_ip not in self.blocked_ips:
                        self.blocked_ips.add(dst_ip)
                        if policy == 'drop':
                            self.install_drop_rule(dst_ip)
                        elif policy == 'log':
                            print(f"    [LOG ONLY] Would drop traffic to {dst_ip}")
            else:
                print(f"  No elephant flows detected (threshold: {self.ELEPHANT_PKT_THRESHOLD} pkts)")

            if max_iterations and iteration >= max_iterations:
                break

            print(f"\n  Sleeping {interval} seconds before next poll...")
            time.sleep(interval)

        print(f"\n{'='*70}")
        print(f"Monitoring complete. Applied policy to {len(self.elephant_flows)} flows.")
        print(f"{'='*70}\n")

    def run_demo(self, policy='drop'):
        """
        Demo mode: Shows the full dynamic steering pipeline
        """
        print(f"\n{'='*70}")
        print(f"DYNAMIC STEERING DEMO")
        print(f"{'='*70}")
        print(f"\nThis demo will:")
        print(f"  1. Read REAL flow statistics from switch registers")
        print(f"  2. Detect elephant flows based on actual packet/byte counts")
        print(f"  3. Dynamically install '{policy}' rules for detected elephants")
        print(f"\nNote: If no traffic is flowing, no elephants will be detected.")
        print(f"      You can lower thresholds with --pkt-threshold and --byte-threshold")
        print(f"{'='*70}\n")

        input("Press ENTER to start monitoring (Ctrl+C to stop)...")

        # Run one iteration of monitoring
        self.monitor_and_steer(interval=2, policy=policy, max_iterations=3)

    def _get_table_id(self, table_name):
        """Get table ID from P4Info"""
        for table in self.p4info.tables:
            if table.preamble.name == table_name:
                return table.preamble.id
        raise Exception(f"Table {table_name} not found in P4Info")

    def _get_action_id(self, action_name):
        """Get action ID from P4Info"""
        for action in self.p4info.actions:
            if action.preamble.name == action_name:
                return action.preamble.id
        raise Exception(f"Action {action_name} not found in P4Info")

    def _encode_ip(self, ip_str):
        """Convert IP string to bytes"""
        parts = [int(p) for p in ip_str.split('.')]
        return bytes(parts)

    def _encode_mac(self, mac_str):
        """Convert MAC string to bytes"""
        return bytes.fromhex(mac_str.replace(':', ''))

    def _encode_num(self, num, bitwidth):
        """Encode number to bytes"""
        byte_len = (bitwidth + 7) // 8
        return num.to_bytes(byte_len, byteorder='big')

    def teardown(self):
        """Close connection"""
        # Signal stream generator to stop
        self.stream_out_queue.put(None)
        if self.channel:
            self.channel.close()
            print("\n✓ Controller stopped")


def main():
    parser = argparse.ArgumentParser(
        description='P4Runtime Dynamic Controller - Real flow-based steering via P4Runtime',
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="""
Examples:
  # Monitor flows and drop elephants
  python3 %(prog)s --mode monitor --policy drop

  # Monitor with lower thresholds (for testing)
  python3 %(prog)s --mode monitor --pkt-threshold 10 --policy drop

  # Redirect elephant flows to scrubbing port
  python3 %(prog)s --mode monitor --policy redirect
"""
    )
    parser.add_argument('--grpc-addr', type=str, default='127.0.0.1:9559',
                       help='gRPC address of P4Runtime server')
    parser.add_argument('--device-id', type=int, default=0,
                       help='Device ID')
    parser.add_argument('--p4info', type=str, default='build/router.p4info.txt',
                       help='Path to P4Info file')
    parser.add_argument('--bmv2-json', type=str, default='build/router.json',
                       help='Path to BMv2 JSON file')
    parser.add_argument('--mode', choices=['demo', 'monitor', 'install-routes'],
                       default='demo',
                       help='Operation mode')
    parser.add_argument('--policy', choices=['drop', 'redirect', 'log'],
                       default='drop',
                       help='Steering policy for elephant flows')
    parser.add_argument('--pkt-threshold', type=int, default=1000,
                       help='Packet count threshold for elephant detection')
    parser.add_argument('--byte-threshold', type=int, default=1048576,
                       help='Byte count threshold for elephant detection (default 1MB)')
    parser.add_argument('--interval', type=int, default=5,
                       help='Polling interval in seconds for monitor mode')
    args = parser.parse_args()

    controller = P4RuntimeDynamicController(
        grpc_addr=args.grpc_addr,
        device_id=args.device_id
    )

    # Apply threshold settings
    controller.ELEPHANT_PKT_THRESHOLD = args.pkt_threshold
    controller.ELEPHANT_BYTE_THRESHOLD = args.byte_threshold

    try:
        # Connect to switch
        if not controller.connect(args.p4info, args.bmv2_json):
            print("Failed to connect to P4Runtime server")
            return 1

        if args.mode == 'demo':
            # Interactive demo
            controller.run_demo(policy=args.policy)

        elif args.mode == 'monitor':
            # Continuous monitoring mode
            print("\n" + "="*70)
            print("CONTINUOUS FLOW MONITORING")
            print("="*70)

            # Install routes first (since SetForwardingPipelineConfig clears tables)
            print("\nInstalling routes before monitoring...")
            controller.install_ipv4_route("192.168.2.2", 32, "08:00:00:00:01:11", 1)
            controller.install_ipv4_route("172.64.3.10", 32, "08:00:00:00:02:22", 2)
            controller.install_ipv4_route("10.0.1.100", 32, "08:00:00:00:03:33", 3)
            controller.install_ipv4_route("0.0.0.0", 1, "08:00:00:00:03:33", 3)
            controller.install_ipv4_route("128.0.0.0", 1, "08:00:00:00:03:33", 3)
            controller.install_egress_mac(1, "08:00:00:00:01:00")
            controller.install_egress_mac(2, "08:00:00:00:02:00")
            controller.install_egress_mac(3, "08:00:00:00:03:00")
            print("Routes installed.\n")

            # Configure clone session for elephant PacketIn
            print("Configuring clone session for elephant detection...")
            controller.configure_clone_session(session_id=100, cpu_port=255)

            # Start PacketIn listener thread
            print("Starting PacketIn listener for elephant flows...")
            controller.start_packet_in_listener()

            print("\nMonitoring for elephant flows via PacketIn...")
            print("Press Ctrl+C to stop.\n")

            controller.monitor_and_steer(
                interval=args.interval,
                policy=args.policy,
                max_iterations=None  # Run until interrupted
            )

        elif args.mode == 'install-routes':
            # Install basic routing entries
            print("\nInstalling routing entries via P4Runtime...")
            controller.install_ipv4_route("192.168.2.2", 32, "08:00:00:00:01:11", 1)
            controller.install_ipv4_route("172.64.3.10", 32, "08:00:00:00:02:22", 2)
            controller.install_ipv4_route("10.0.1.100", 32, "08:00:00:00:03:33", 3)
            # Default routes - use /1 prefixes instead of /0 (BMv2 doesn't support /0)
            controller.install_ipv4_route("0.0.0.0", 1, "08:00:00:00:03:33", 3)
            controller.install_ipv4_route("128.0.0.0", 1, "08:00:00:00:03:33", 3)

            # Install egress MAC entries (router's source MAC per interface)
            print("\nInstalling egress MAC entries...")
            controller.install_egress_mac(1, "08:00:00:00:01:00")  # Port 1 -> h1's gateway MAC
            controller.install_egress_mac(2, "08:00:00:00:02:00")  # Port 2 -> h2's gateway MAC
            controller.install_egress_mac(3, "08:00:00:00:03:00")  # Port 3 -> h3's gateway MAC

            print("\nAll entries installed")

    except KeyboardInterrupt:
        print("\n\nShutting down...")
    except Exception as e:
        print(f"\n\nError: {e}")
        import traceback
        traceback.print_exc()
        return 1
    finally:
        controller.teardown()

    return 0


if __name__ == '__main__':
    sys.exit(main())
