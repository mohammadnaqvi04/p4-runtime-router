#!/bin/bash
#
# Full P4Runtime Demo with Traffic Generation
#
# This script:
# 1. Compiles the P4 program
# 2. Creates virtual network interfaces
# 3. Starts BMv2 switch connected to those interfaces
# 4. Sets up network namespaces to simulate hosts
# 5. Generates traffic to populate flow registers
# 6. Runs the controller to demonstrate dynamic steering
#
# Requirements: Docker, sudo access
# Usage: sudo ./run_full_demo.sh

set -e

# Check for root
if [ "$EUID" -ne 0 ]; then
    echo "This script requires root privileges for network namespace setup."
    echo "Usage: sudo $0"
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

log() { echo -e "${GREEN}[+]${NC} $1"; }
warn() { echo -e "${YELLOW}[!]${NC} $1"; }
error() { echo -e "${RED}[ERROR]${NC} $1"; exit 1; }
info() { echo -e "${BLUE}[i]${NC} $1"; }

# Cleanup function
cleanup() {
    log "Cleaning up..."

    # Stop containers
    docker stop p4-switch 2>/dev/null || true
    docker rm p4-switch 2>/dev/null || true

    # Remove network namespaces
    ip netns del h1 2>/dev/null || true
    ip netns del h2 2>/dev/null || true
    ip netns del h3 2>/dev/null || true

    # Remove veth pairs
    ip link del veth0 2>/dev/null || true
    ip link del veth2 2>/dev/null || true
    ip link del veth4 2>/dev/null || true

    log "Cleanup complete"
}

# Handle cleanup on exit
trap cleanup EXIT

# Handle --clean argument
if [ "$1" = "--clean" ]; then
    cleanup
    trap - EXIT
    exit 0
fi

# Clean up any previous runs first
log "Cleaning up any previous runs..."
docker stop p4-switch 2>/dev/null || true
docker rm p4-switch 2>/dev/null || true
ip netns del h1 2>/dev/null || true
ip netns del h2 2>/dev/null || true
ip netns del h3 2>/dev/null || true
ip link del veth0 2>/dev/null || true
ip link del veth2 2>/dev/null || true
ip link del veth4 2>/dev/null || true

echo "======================================================================"
echo "P4Runtime Full Demo with Traffic Generation"
echo "======================================================================"
echo ""

# Step 1: Compile P4
log "Compiling P4 program..."
mkdir -p build

docker run --rm \
    -v "$(pwd):/workspace" \
    -w /workspace \
    p4lang/p4c:stable \
    p4c-bm2-ss --p4v 16 \
    --p4runtime-files build/router.p4info.txt \
    -o build/router.json \
    p4src/router_solution.p4 2>&1 | grep -v "^WARNING:" || true

[ -f build/router.json ] || error "P4 compilation failed"
log "P4 compiled successfully"

# Step 2: Create veth pairs for switch-to-host connections
log "Creating virtual network interfaces..."

# veth0 <-> veth1 (port 1, h1)
ip link add veth0 type veth peer name veth1
ip link set veth0 up
ip link set veth1 up

# veth2 <-> veth3 (port 2, h2)
ip link add veth2 type veth peer name veth3
ip link set veth2 up
ip link set veth3 up

# veth4 <-> veth5 (port 3, h3)
ip link add veth4 type veth peer name veth5
ip link set veth4 up
ip link set veth5 up

# Disable IPv6 and offloading
for i in 0 1 2 3 4 5; do
    sysctl -w net.ipv6.conf.veth$i.disable_ipv6=1 > /dev/null 2>&1 || true
    ethtool -K veth$i tx off rx off 2>/dev/null || true
done

log "Virtual interfaces created"

# Step 3: Create network namespaces (simulate hosts)
log "Creating network namespaces for hosts..."

# h1: 192.168.2.2/24 (server1)
ip netns add h1
ip link set veth0 netns h1
ip netns exec h1 ip link set veth0 name eth0
ip netns exec h1 ip link set eth0 address 08:00:00:00:01:11  # Static MAC for routing
ip netns exec h1 sysctl -w net.ipv6.conf.all.disable_ipv6=1 > /dev/null 2>&1 || true
ip netns exec h1 sysctl -w net.ipv6.conf.eth0.disable_ipv6=1 > /dev/null 2>&1 || true
ip netns exec h1 sysctl -w net.ipv4.conf.all.rp_filter=0 > /dev/null 2>&1 || true
ip netns exec h1 sysctl -w net.ipv4.conf.eth0.rp_filter=0 > /dev/null 2>&1 || true
ip netns exec h1 ip addr add 192.168.2.2/24 dev eth0
ip netns exec h1 ip link set eth0 up
ip netns exec h1 ip link set lo up
ip netns exec h1 ip route add default via 192.168.2.1
ip netns exec h1 arp -s 192.168.2.1 08:00:00:00:01:00  # Router MAC

# h2: 172.64.3.10/24 (server2)
ip netns add h2
ip link set veth2 netns h2
ip netns exec h2 ip link set veth2 name eth0
ip netns exec h2 ip link set eth0 address 08:00:00:00:02:22  # Static MAC for routing
ip netns exec h2 sysctl -w net.ipv6.conf.all.disable_ipv6=1 > /dev/null 2>&1 || true
ip netns exec h2 sysctl -w net.ipv6.conf.eth0.disable_ipv6=1 > /dev/null 2>&1 || true
ip netns exec h2 sysctl -w net.ipv4.conf.all.rp_filter=0 > /dev/null 2>&1 || true
ip netns exec h2 sysctl -w net.ipv4.conf.eth0.rp_filter=0 > /dev/null 2>&1 || true
ip netns exec h2 ip addr add 172.64.3.10/24 dev eth0
ip netns exec h2 ip link set eth0 up
ip netns exec h2 ip link set lo up
ip netns exec h2 ip route add default via 172.64.3.1
ip netns exec h2 arp -s 172.64.3.1 08:00:00:00:02:00

# h3: 10.0.1.100/24 (client)
ip netns add h3
ip link set veth4 netns h3
ip netns exec h3 ip link set veth4 name eth0
ip netns exec h3 ip link set eth0 address 08:00:00:00:03:33  # Static MAC for routing
ip netns exec h3 sysctl -w net.ipv6.conf.all.disable_ipv6=1 > /dev/null 2>&1 || true
ip netns exec h3 sysctl -w net.ipv6.conf.eth0.disable_ipv6=1 > /dev/null 2>&1 || true
ip netns exec h3 sysctl -w net.ipv4.conf.all.rp_filter=0 > /dev/null 2>&1 || true
ip netns exec h3 sysctl -w net.ipv4.conf.eth0.rp_filter=0 > /dev/null 2>&1 || true
ip netns exec h3 ip addr add 10.0.1.100/24 dev eth0
ip netns exec h3 ip link set eth0 up
ip netns exec h3 ip link set lo up
ip netns exec h3 ip route add default via 10.0.1.1
ip netns exec h3 arp -s 10.0.1.1 08:00:00:00:03:00

log "Host namespaces created:"
info "  h1: 192.168.2.2/24  (port 1)"
info "  h2: 172.64.3.10/24  (port 2)"
info "  h3: 10.0.1.100/24   (port 3)"

# Step 4: Start BMv2 switch
log "Starting BMv2 switch..."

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

sleep 3

if ! docker ps | grep -q p4-switch; then
    error "Switch failed to start. Check: docker logs p4-switch"
fi

log "BMv2 switch running on ports veth1, veth3, veth5"
info "  P4Runtime gRPC: localhost:9559"

# Step 5: Install routes via controller
log "Installing routes via P4Runtime controller..."

export PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION=python
export PYTHONPATH="/home/ubuntu/.local/lib/python3.12/site-packages:$PYTHONPATH"
python3 controller/p4runtime_dynamic_controller.py --mode install-routes 2>&1 || {
    warn "Route installation may have failed - controller might need adjustment"
}

echo ""
echo "======================================================================"
echo "DEMO READY"
echo "======================================================================"
echo ""
info "The network is set up with:"
echo "    h1 (192.168.2.2)  <--veth0/veth1--> port1 [P4 Switch] port3 <--veth5/veth4--> h3 (10.0.1.100)"
echo "                                              |"
echo "                                            port2"
echo "                                              |"
echo "                                         veth3/veth2"
echo "                                              |"
echo "                                        h2 (172.64.3.10)"
echo ""
echo "COMMANDS TO TRY:"
echo ""
echo "1. Generate traffic from h3 to h1 (populates flow registers):"
echo "   sudo ip netns exec h3 ping 192.168.2.2 -c 100"
echo ""
echo "2. In another terminal, monitor flows:"
echo "   export PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION=python"
echo "   python3 controller/p4runtime_dynamic_controller.py --mode read-stats"
echo ""
echo "3. Start dynamic monitoring (detects elephants, applies policy):"
echo "   python3 controller/p4runtime_dynamic_controller.py --mode monitor --pkt-threshold 50 --policy drop"
echo ""
echo "4. View switch logs:"
echo "   docker logs -f p4-switch"
echo ""
echo "5. Run commands in host namespaces:"
echo "   sudo ip netns exec h1 <command>"
echo "   sudo ip netns exec h2 <command>"
echo "   sudo ip netns exec h3 <command>"
echo ""
echo "6. Cleanup when done:"
echo "   sudo ./run_full_demo.sh --clean"
echo ""
echo "======================================================================"
echo ""

# Keep script running until Ctrl+C
info "Press Ctrl+C to stop and cleanup..."
while true; do
    sleep 1
done
