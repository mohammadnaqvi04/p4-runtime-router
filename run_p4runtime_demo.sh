#!/bin/bash
#
# P4Runtime Dynamic Router Demo
#
# This script sets up:
# 1. Compiles the P4 program
# 2. Starts BMv2 switch with P4Runtime in Docker
# 3. Creates virtual network interfaces
# 4. Provides instructions for running the controller
#
# Usage: ./run_p4runtime_demo.sh [--clean]

set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

print_step() {
    echo -e "${GREEN}[STEP]${NC} $1"
}

print_warn() {
    echo -e "${YELLOW}[WARN]${NC} $1"
}

print_error() {
    echo -e "${RED}[ERROR]${NC} $1"
}

# Clean up function
cleanup() {
    print_step "Cleaning up..."
    docker stop p4-switch 2>/dev/null || true
    docker rm p4-switch 2>/dev/null || true

    # Remove veth pairs if they exist
    sudo ip link del veth0 2>/dev/null || true
    sudo ip link del veth2 2>/dev/null || true
    sudo ip link del veth4 2>/dev/null || true

    echo "Cleanup complete"
}

# Handle --clean argument
if [ "$1" = "--clean" ]; then
    cleanup
    exit 0
fi

echo "======================================================================"
echo "P4Runtime Dynamic Router Demo"
echo "======================================================================"
echo ""

# Check if Docker is available
if ! command -v docker &> /dev/null; then
    print_error "Docker is not installed or not in PATH"
    exit 1
fi

# Check if running (stop if so)
if docker ps | grep -q p4-switch; then
    print_warn "Switch container already running. Stopping it..."
    docker stop p4-switch && docker rm p4-switch
fi

# Step 1: Compile P4 code
print_step "Compiling P4 code..."
mkdir -p build

docker run --rm \
    -v "$(pwd):/workspace" \
    -w /workspace \
    p4lang/p4c:stable \
    p4c-bm2-ss --p4v 16 \
    --p4runtime-files build/router.p4info.txt \
    -o build/router.json \
    p4src/router_solution.p4

if [ ! -f build/router.json ]; then
    print_error "Compilation failed"
    exit 1
fi

echo -e "${GREEN}✓${NC} P4 code compiled successfully"
echo ""

# Step 2: Start BMv2 switch
print_step "Starting BMv2 switch with P4Runtime..."

docker run -d \
    --name p4-switch \
    --privileged \
    -p 9559:9559 \
    -v "$(pwd):/workspace" \
    -w /workspace \
    p4lang/behavioral-model:stable \
    simple_switch_grpc \
    --log-console \
    --device-id 0 \
    build/router.json \
    -- \
    --grpc-server-addr 0.0.0.0:9559 \
    --cpu-port 255

# Wait for switch to start
echo "  Waiting for switch to initialize..."
sleep 3

if ! docker ps | grep -q p4-switch; then
    print_error "Switch failed to start. Check logs with: docker logs p4-switch"
    exit 1
fi

echo -e "${GREEN}✓${NC} BMv2 switch running"
echo "  - P4Runtime gRPC: localhost:9559"
echo "  - Device ID: 0"
echo ""

# Step 3: Show instructions
print_step "Setup complete!"
echo ""
echo "======================================================================"
echo "DEMO INSTRUCTIONS"
echo "======================================================================"
echo ""
echo "The P4 switch is running with P4Runtime enabled."
echo ""
echo "1. INSTALL ROUTES (required first):"
echo "   export PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION=python"
echo "   python3 controller/p4runtime_dynamic_controller.py --mode install-routes"
echo ""
echo "2. MONITOR FLOWS (reads real register data):"
echo "   python3 controller/p4runtime_dynamic_controller.py --mode monitor --pkt-threshold 10"
echo ""
echo "3. READ CURRENT STATS:"
echo "   python3 controller/p4runtime_dynamic_controller.py --mode read-stats"
echo ""
echo "4. VIEW SWITCH LOGS:"
echo "   docker logs -f p4-switch"
echo ""
echo "5. STOP WHEN DONE:"
echo "   ./run_p4runtime_demo.sh --clean"
echo ""
echo "======================================================================"
echo ""
echo "Note: Without Mininet/traffic, registers will be empty."
echo "The controller reads REAL flow data from switch registers."
echo ""
