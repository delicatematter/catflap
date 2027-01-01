# Relay

How [invariant 2](../../INVARIANTS.md) holds. Code: `relay/`.

### A user-space network is the VM's only card
**Chose:** the VM's one network card is a socket into the relay, a gvisor-based network stack in its own process. The relay opens every outbound connection itself.
**Over:** vmnet, including macOS 26's custom networks; a Seatbelt network filter.
**Because:** vmnet has no destination filter, and the Mac always has an address on the network it makes. A Seatbelt profile cannot express address ranges. Measured before the design.
**Given up:** a job reaches a service on the Mac or the local network only through the router's public address. The router sees that connection come from inside the network ([isolation.md](isolation.md#what-is-not-covered)).
**Revisit if:** vmnet gains a destination filter.

### The deny check runs on the address really dialed
**Chose:** the check is a `Control` hook on the relay's dialer, so it sees the address the socket is about to connect to. The guest looks a name up first and then dials an address.
**Over:** checking the address the VM asked for.
**Because:** a name or an alias that leads to a refused address is then refused too, with nothing to forget in each forwarder.
Refused IPv4: `0/8`, `10/8`, `100.64/10`, `127/8`, `169.254/16`, `172.16/12`, `192.0.0/24`, `192.0.2/24`, `192.31.196/24` and `192.175.48/24` (AS112), `192.52.193/24` (AMT), `192.168/16`, `198.18/15`, `198.51.100/24`, `203.0.113/24`, `224/4`, `240/4`, `192.88.99/24` (6to4 relay), Azure `168.63.129.16`. That is every entry of IANA's special-purpose registry, including the few it calls globally reachable; a test holds the registry as a table.
**Revisit if:** a dial path appears that the hook cannot cover.

### The relay tests its deny check at start
**Chose:** before it takes the VM's first frame, the relay dials each of the Mac's addresses and a few fixed refused ones, over TCP and UDP, through the dial its forwarders use. If one is not refused, it exits and the VM has no network.
**Over:** probes from inside a VM alone.
**Because:** from inside a VM a refused TCP dial looks like a closed port, and a refused UDP dial looks like silence. Only the relay can tell. A refused dial sends nothing, so the test costs no traffic.
**Revisit if:** the forwarders get more than one dial.

### The Mac's networks are refused whatever their range
**Chose:** besides the ranges, the whole prefix of each of the Mac's interfaces, read at each dial. If the list cannot be read, every address counts as on the Mac's networks.
**Over:** the Mac's own addresses only.
**Because:** a public IPv4 address of the Mac, or of a device beside it on the same network, is in no refused range. Dialing the Mac's reaches its own listeners; dialing a neighbor reaches the local network directly, not through the internet. Interfaces change, so the list is not cached.

### One way out
**Chose:** a relay connection leaves only through the way out: the interface and gateway of the Mac's default route. Before each dial the relay asks the kernel's routing table where the destination's route leads, and refuses any other interface or gateway. Then it binds the socket to the way out's interface with `IP_BOUND_IF`. If no way out is found, every dial is refused.
**Over:** a route lookup alone; a binding alone.
**Because:** a destination the Mac routes through a VPN tunnel, a bridge or another gateway reaches what only that network reaches. The lookup gives the refusal. The binding holds if the routes change between the lookup and the connect: the kernel then sends nothing rather than take another interface. Measured with loopback as the second interface: the lookup names it for `127.0.0.1`; a socket bound to the way out gets "can't assign requested address" connecting to a loopback listener; a socket bound to loopback gets "network is unreachable" for a public address. Both use a routing socket, which `route -n get` in the check already uses inside the App Sandbox.
**Given up:** a VPN that takes the whole internet, as `0/1` and `128/1` beside the default route, is the way out when both halves go through it. Then every public address leaves through it, and a job reaches what the VPN reaches. Without this a Mac on such a VPN would refuse every address.
**Revisit if:** a job needs a second way out.

### All IPv6 is refused
**Chose:** after unmapping an IPv4-mapped address, every IPv6 address is refused.
**Over:** refusing IPv6 range by range.
**Because:** the guest's network has no IPv6, so no legitimate dial is IPv6. The IPv6 ranges stay in the deny list for the day IPv6 is added: `::`, `::1`, IPv4-mapped, NAT64 (`64:ff9b::/96`, `64:ff9b:1::/48`), `100::/63` (discard and dummy), `2001::/23` (protocol assignments, Teredo among them), `2001:db8::/32` and `3fff::/20` (documentation), 6to4, `2620:4f:8000::/48` (AS112), `5f00::/16` (SRv6), `fc00::/7`, `fe80::/10`, `ff00::/8`.
**Revisit if:** the guest gets IPv6.

### macOS has no second layer for the relay
**Chose:** no operating system rule behind the relay's own check.
**Over:** Local Network privacy, or a sandbox rule.
**Because:** read in Apple's TN3179, and tried nothing that could show a prompt. Local Network privacy covers only networks on broadcast-capable interfaces like Wi-Fi and Ethernet, not a VPN or the Mac's own addresses. It starts undetermined, and the first local connection shows the owner an alert; there is no entitlement, key or API to deny it without one, and MDM cannot set it. A command-line tool run from Terminal is always allowed, so `catflap serve` would not get it at all. The App Sandbox's `network.client` is all or nothing, a Seatbelt profile cannot express address ranges, and a sandboxed process cannot apply a second profile ([isolation.md](isolation.md)). A content filter needs a system extension and pf needs root, which [invariant 7](../../INVARIANTS.md) rules out.
**Revisit if:** macOS gives a sandboxed process a way to refuse itself the local network without a prompt.

### The relay is a gateway, forwarders and name lookups
**Chose:** TCP and UDP forwarders, and answers to name lookups at the gateway's port 53. No DHCP server, no NAT table, no port forward, no control API, no host alias, no listener on the Mac. The guest sets its own address, `192.168.127.2/24`, with the relay's gateway at `192.168.127.1` as its gateway and resolver, and a random locally administered MAC.
**Over:** upstream's full network.
**Because:** each service is a way for a job to reach the relay itself.
**Revisit if:** a job needs something the guest cannot set itself.

### The Mac's resolver answers the guest's lookups
**Chose:** the relay gives each question to macOS through `DNSServiceQueryRecord`, as any app's lookup goes, and sends the answer back (`relay/names`). It opens no connection for it.

- An address the relay would refuse is left out of the answer.
- `.local` names do not exist for the guest, since macOS would ask the devices on the local network.
- An IPv6 question gets an empty answer, since the guest has no IPv6.
- A name that does not exist gets an empty answer too: macOS reports both the same way.

**Over:** public resolvers set in the guest, 1.1.1.1 and 9.9.9.9 before; the addresses in the Mac's `/etc/resolv.conf`.
**Because:** a company's VPN can block public resolvers, and then no job ran. The Mac's own setup already works where the Mac is, and no third party sees a job's lookups unless the owner chose it. A resolver in `/etc/resolv.conf` often has a private address, which the relay must not dial, and the file leaves out a VPN's rules for single domains.
**Given up:** a job can learn whether a name exists on the Mac's network, and read its records other than local addresses. It still cannot connect there.
**Revisit if:** a job needs lookups the Mac's resolver does not give.

### The macOS base's first start gets DHCP and a way in
**Chose:** only a relay started with `-bake` reads descriptor 4, a stream. It answers DHCP, always with `192.168.127.2`, with the gateway as router and resolver, and joins the stream to the guest's port 22 once that accepts ([macos.md](macos.md)). Its dial is inside the relay's own network, so it never reaches the deny check.
**Over:** a DHCP server for every VM.
**Because:** a fresh macOS install asks DHCP for its address and has no way to run a command before it. A job's relay never gets the flag. Without it, descriptor 4 may be the Go runtime's own, which the relay must not touch.

### No ICMP
**Chose:** the relay's network has IPv4 and ARP only, and TCP and UDP. A ping to any address but the relay's own gets no answer.
**Over:** an ICMP forwarder.
**Because:** the App Sandbox refuses the unprivileged ICMP socket a forwarder needs (`bind: operation not permitted`), so it could never send. The path was removed.
**Revisit if:** the sandbox allows the socket, or a job needs ping.

### One relay per VM
**Chose:** a relay process per VM, given one socket pair as descriptor 3. Its descriptors are 0 a lifeline pipe, 1 `/dev/null`, 2 stderr, 3 the VM socket, and its environment is empty; the app starts it with `posix_spawn` and `POSIX_SPAWN_CLOEXEC_DEFAULT`, and kills it with SIGKILL when the VM ends. It exits when its stdin closes, so it dies with the process that started it.
**Over:** one relay serving many VMs.
**Because:** one VM's traffic and the relay's state never meet another's.
**Revisit if:** starting a process per VM becomes the cost that matters.

### The forwarders are vendored and changed
**Chose:** the packages from gvisor-tap-vsock live in `relay/third_party/` with upstream's license and a NOTICE that lists each change.
**Over:** the upstream module unchanged.
**Because:** every dial must go through the deny check, and the ICMP forwarder, NAT table, EC2 metadata switch and port forwarder had to go. The changes also cap flows and their buffers ([limits.md](limits.md#the-relay-caps-a-vms-flows)).
**Revisit if:** upstream offers a dial hook and a way to leave those parts out.
