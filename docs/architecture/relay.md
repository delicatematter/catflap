# Relay

How [invariant 2](../../INVARIANTS.md) holds. Code: `relay/`.

### A user-space network is the VM's only card
**Chose:** the VM's one network card is a socket into the relay, a gvisor-based network stack in its own process. The relay opens every outbound connection itself.
**Over:** vmnet, including macOS 26's custom networks; a Seatbelt network filter.
**Because:** vmnet has no destination filter, and the Mac always has an address on the network it makes. A Seatbelt profile cannot express address ranges. Measured before the design (issue 1).
**Revisit if:** vmnet gains a destination filter.

### The deny check runs on the address really dialed
**Chose:** the check is a `Control` hook on the relay's dialer, so it sees the address the socket is about to connect to. The relay resolves no names; the guest does.
**Over:** checking the address the VM asked for.
**Because:** a name or an alias that leads to a refused address is then refused too, with nothing to forget in each forwarder.
**Revisit if:** a dial path appears that the hook cannot cover.

### The Mac's own addresses are refused whatever their range
**Chose:** besides the ranges, every address on one of the Mac's interfaces, read at each dial. If the list cannot be read, every address counts as the Mac's.
**Over:** ranges only.
**Because:** a public IPv4 or a global IPv6 address of the Mac is in no refused range, and dialing it reaches the Mac's own listeners. Interfaces change, so the list is not cached.

### The relay is a gateway and forwarders, nothing else
**Chose:** TCP and UDP forwarders. No DNS server, no DHCP server, no NAT table, no port forward, no control API, no host alias, no listener. The guest sets its own address and uses the public resolvers 1.1.1.1 and 9.9.9.9.
**Over:** upstream's full network.
**Because:** each service is a way for a job to reach the relay itself, and DNS is a way to the Mac's resolver. Decided while building.
**Revisit if:** a job needs something the guest cannot set itself.

### No ICMP, no IPv6
**Chose:** the relay's network has IPv4 and ARP only, and TCP and UDP. A ping fails.
**Over:** an ICMP forwarder.
**Because:** the App Sandbox refuses the unprivileged ICMP socket a forwarder needs (`bind: operation not permitted`), so it could never send. The path was removed. Decided while building. There is no IPv6 route; the deny list still names the IPv6 ranges.
**Revisit if:** the sandbox allows the socket, or a job needs ping.

### One relay per VM
**Chose:** a relay process per VM, given one socket pair as descriptor 3. It exits when its stdin closes, so it dies with the process that started it.
**Over:** one relay serving many VMs.
**Because:** one VM's traffic and the relay's state never meet another's. Decided while building.
**Revisit if:** starting a process per VM becomes the cost that matters.

### The forwarders are vendored and changed
**Chose:** the packages from gvisor-tap-vsock live in `relay/third_party/` with upstream's license and a NOTICE that lists each change.
**Over:** the upstream module unchanged.
**Because:** every dial must go through the deny check, and the ICMP forwarder, NAT table, EC2 metadata switch and port forwarder had to go. Decided while building.
**Revisit if:** upstream offers a dial hook and a way to leave those parts out.
