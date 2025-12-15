# P4 Dynamic Router with SDN Control

## Abstract

This project extends the traditional static router assignment by reimplementing it using the P4 DSL. Unlike the original C++ implementation where packet processing logic is fixed at compile time, this P4-based approach separates the data plane (packet forwarding) from the control plane (routing decisions), enabling runtime modification of forwarding behavior.

The system consists of two components:

1. **Data Plane (P4)**: A programmable switch that parses Ethernet, IPv4, ARP, ICMP, TCP, and UDP headers. It performs longest-prefix-match routing, maintains per-flow packet and byte counters in hardware registers, and detects elephant flows by comparing counters against configurable thresholds. When a threshold is exceeded, the switch clones the packet to the control plane via P4Runtime's PacketIn mechanism.

2. **Control Plane (Python)**: A gRPC-based controller that connects to the switch via P4Runtime. It installs forwarding table entries, receives PacketIn notifications for detected elephant flows, parses the 5-tuple from cloned packets, and dynamically installs drop or redirect rules to mitigate high-volume traffic.

The implementation runs on BMv2 (Behavioral Model v2), a software switch that executes P4 programs, with virtual hosts created using Linux namespaces. This project demonstrates core SDN principles: centralized control, programmable data planes, and dynamic policy enforcement—concepts directly applicable to modern datacenter and carrier networks where P4-programmable ASICs are increasingly deployed.
