# 598 Final Project: P4 Dynamic Router with SDN Control

## Overview

This project proposes an extension to the traditional EECS 489 Static Router assignment, transitioning from a C++ implementation to a P4-based SDN architecture with separated control and data planes.

The assignment teaches students:
- **P4 data plane programming** (packet parsing, match-action tables, stateful registers)
- **P4Runtime control plane** (gRPC-based switch management, table installation, flow monitoring)
- **SDN principles** (separation of concerns, centralized control, dynamic policy enforcement)
- **Elephant flow detection** via PacketIn notifications and runtime policy updates

### What Makes This Different from the Original Assignment

| Original C++ Static Router | This P4/SDN Extension |
|---------------------------|----------------------|
| Single monolithic program | Separated control plane (Python) + data plane (P4) |
| Fixed routing behavior | Runtime-modifiable forwarding tables via P4Runtime |
| No flow awareness | Per-flow tracking with hardware registers |
| Manual packet parsing in C | Declarative parser in P4 |
| Software-only (~Gbps) | Portable to hardware switches (~Tbps) |

---

## Prerequisites

### System Requirements
- Linux host (tested on Ubuntu 22.04, RHEL 9)
- Docker installed and running
- Python 3.8+ with pip
- Root/sudo access (for network namespace setup)

### Python Dependencies
```bash
pip3 install grpcio protobuf p4runtime
```

### Docker Images (pulled automatically)
- `p4lang/p4c:stable` - P4 compiler
- `p4lang/behavioral-model:latest` - BMv2 software switch

---

## Running the Demo

### Component 1: P4 Compiler

Compiles `router_solution.p4` into BMv2-executable JSON and P4Info metadata.

```bash
# Create build directory
mkdir -p build

# Compile P4 program
docker run --rm \
    -v "$(pwd):/workspace" \
    -w /workspace \
    p4lang/p4c:stable \
    p4c-bm2-ss --p4v 16 \
    --p4runtime-files build/router.p4info.txt \
    -o build/router.json \
    p4src/router_solution.p4
```

**Outputs:**
- `build/router.json` - Compiled P4 program for BMv2
- `build/router.p4info.txt` - P4Info (table/action IDs for P4Runtime)

---

### Component 2: Virtual Network (Linux Network Namespaces)

Creates three virtual hosts connected via veth pairs to the switch.

```bash
# Must run as root
sudo -i

# Create veth pairs (virtual cables)
ip link add veth0 type veth peer name veth1   # h1 <-> switch port 1
ip link add veth2 type veth peer name veth3   # h2 <-> switch port 2
ip link add veth4 type veth peer name veth5   # h3 <-> switch port 3

# Bring up switch-side interfaces
ip link set veth1 up
ip link set veth3 up
ip link set veth5 up

# Create host namespaces
ip netns add h1
ip netns add h2
ip netns add h3

# Move host-side veths into namespaces and configure
# h1: 192.168.2.2/24
ip link set veth0 netns h1
ip netns exec h1 ip link set veth0 name eth0
ip netns exec h1 ip link set eth0 address 08:00:00:00:01:11
ip netns exec h1 ip addr add 192.168.2.2/24 dev eth0
ip netns exec h1 ip link set eth0 up
ip netns exec h1 ip link set lo up
ip netns exec h1 ip route add default via 192.168.2.1
ip netns exec h1 arp -s 192.168.2.1 08:00:00:00:01:00

# h2: 172.64.3.10/24
ip link set veth2 netns h2
ip netns exec h2 ip link set veth2 name eth0
ip netns exec h2 ip link set eth0 address 08:00:00:00:02:22
ip netns exec h2 ip addr add 172.64.3.10/24 dev eth0
ip netns exec h2 ip link set eth0 up
ip netns exec h2 ip link set lo up
ip netns exec h2 ip route add default via 172.64.3.1
ip netns exec h2 arp -s 172.64.3.1 08:00:00:00:02:00

# h3: 10.0.1.100/24
ip link set veth4 netns h3
ip netns exec h3 ip link set veth4 name eth0
ip netns exec h3 ip link set eth0 address 08:00:00:00:03:33
ip netns exec h3 ip addr add 10.0.1.100/24 dev eth0
ip netns exec h3 ip link set eth0 up
ip netns exec h3 ip link set lo up
ip netns exec h3 ip route add default via 10.0.1.1
ip netns exec h3 arp -s 10.0.1.1 08:00:00:00:03:00
```

---

### Component 3: BMv2 Switch (Data Plane)

Runs the compiled P4 program with P4Runtime gRPC enabled.

```bash
docker run -d \
    --name p4-switch \
    --privileged \
    --network host \
    -v "$(pwd):/workspace" \
    -w /workspace \
    p4lang/behavioral-model:latest \
    simple_switch_grpc \
    --log-console \
    --device-id 0 \
    -i 1@veth1 \
    -i 2@veth3 \
    -i 3@veth5 \
    build/router.json \
    -- \
    --grpc-server-addr 0.0.0.0:9559 \
    --cpu-port 255
```

**Key flags:**
- `-i 1@veth1` - Bind switch port 1 to veth1 interface
- `--grpc-server-addr 0.0.0.0:9559` - P4Runtime listens on port 9559
- `--cpu-port 255` - CPU port for PacketIn/PacketOut

**Verify switch is running:**
```bash
docker ps | grep p4-switch
docker logs p4-switch
```

---

### Component 4: Python Controller (Control Plane)

The controller connects to the switch via P4Runtime gRPC.

```bash
# Required for protobuf compatibility
export PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION=python

# Install routing table entries
python3 controller/p4runtime_dynamic_controller.py --mode install-routes

# Start monitoring for elephant flows
python3 controller/p4runtime_dynamic_controller.py \
    --mode monitor \
    --pkt-threshold 50 \
    --policy drop \
    --interval 5
```

**Controller modes:**
| Mode | Description |
|------|-------------|
| `install-routes` | Populate ipv4_lpm and egress_interface_mac tables |
| `monitor` | Listen for PacketIn, install drop rules for elephants |
| `demo` | Interactive demo (3 iterations then exit) |

**Controller options:**
| Option | Default | Description |
|--------|---------|-------------|
| `--grpc-addr` | 127.0.0.1:9559 | P4Runtime server address |
| `--pkt-threshold` | 1000 | Packets to trigger elephant detection |
| `--byte-threshold` | 1048576 | Bytes to trigger elephant detection |
| `--policy` | drop | Action for elephants: drop, redirect, log |
| `--interval` | 5 | Seconds between monitoring iterations |

---

### Component 5: Traffic Generation (Testing)

Generate traffic to trigger elephant flow detection.

```bash
# Terminal 2: Generate traffic from h3 to h1
sudo ip netns exec h3 ping 192.168.2.2 -c 100

# Flood ping to quickly exceed threshold
sudo ip netns exec h3 ping -f 192.168.2.2 -c 500

# Test connectivity between hosts
sudo ip netns exec h1 ping 10.0.1.100 -c 5
sudo ip netns exec h2 ping 192.168.2.2 -c 5
```

---

## Quick Start (Automated)

For convenience, two scripts automate the setup:

### Full Demo (with traffic capability)
```bash
# Start everything (requires root)
sudo ./run_full_demo.sh

# In another terminal, generate traffic
sudo ip netns exec h3 ping 192.168.2.2 -c 100

# In another terminal, run controller
export PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION=python
python3 controller/p4runtime_dynamic_controller.py --mode monitor --pkt-threshold 50

# Cleanup
sudo ./run_full_demo.sh --clean
```

### Basic Demo (Docker only, no traffic)
```bash
# Start switch only
./run_p4runtime_demo.sh

# Install routes
export PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION=python
python3 controller/p4runtime_dynamic_controller.py --mode install-routes

# Cleanup
./run_p4runtime_demo.sh --clean
```

---

## Cleanup

```bash
# Stop switch
docker stop p4-switch && docker rm p4-switch

# Remove namespaces (as root)
sudo ip netns del h1
sudo ip netns del h2
sudo ip netns del h3

# Remove veth pairs
sudo ip link del veth1 2>/dev/null || true
sudo ip link del veth3 2>/dev/null || true
sudo ip link del veth5 2>/dev/null || true
```

---

## Proposed Student Exercises

### Data Plane (P4)

| Exercise | Topic | Learning Objectives |
|----------|-------|---------------------|
| A | IPv4 Forwarding | LPM tables, action parameters, TTL decrement |
| B | ICMP Handling | Header manipulation, checksum updates, error messages |
| C | Flow Tracking | Registers, hash functions, threshold detection |

### Control Plane (Python)

| Exercise | Topic | Learning Objectives |
|----------|-------|---------------------|
| D | P4Runtime Basics | gRPC channels, protobuf, master arbitration |
| E | Table Installation | WriteRequest, P4Info lookup, encoding |
| F | PacketIn Handling | StreamChannel, packet parsing, event-driven control |
| G | Policy Enforcement | Dynamic table updates, SDN control loop |

---

## File Structure

```
.
├── p4src/
│   └── router_solution.p4               # P4 data plane program
├── controller/
│   └── p4runtime_dynamic_controller.py  # Python control plane
├── build/                               # Compiled P4 artifacts (generated)
│   ├── router.json
│   └── router.p4info.txt
├── run_full_demo.sh                     # Automated full demo script
├── run_p4runtime_demo.sh                # Automated basic demo script
└── README.md                            # This file
```

---

## References

- [P4 Language Specification](https://p4.org/p4-spec/docs/P4-16-v1.2.4.html)
- [P4Runtime Specification](https://p4.org/p4-spec/p4runtime/main/P4Runtime-Spec.html)
- [BMv2 simple_switch_grpc](https://github.com/p4lang/behavioral-model)
- [P4 Tutorials](https://github.com/p4lang/tutorials)
