# Isolation

The rule: the VM is a box in a basement with internet access and nothing else. It shares the Mac's CPU and memory, not its files, network or services.

| Threat | Stopped by | How |
|---|---|---|
| A job reads or writes the Mac's files | VM | Its own kernel. No shared folder, no Rosetta, no clipboard; devices are disk, network, console and entropy only. |
| A job connects to the Mac or the local network | Relay | The VM's only network card is a socket into the relay. The relay dials every connection itself and refuses loopback, private, CGNAT, link-local, multicast, reserved and documentation ranges, the IPv6 equivalents and the IPv6 forms that embed an IPv4 address. It also refuses every address assigned to the Mac's own interfaces, whatever its range. The check runs on the address the socket really connects to. |
| A job resolves a name to a local address | Relay | Same check: it applies after resolution, so `localtest.me` or `<mac-ip>.nip.io` is refused. DNS goes to 1.1.1.1 and 9.9.9.9, never the Mac's resolver. |
| A job uses IPv6 or ICMP to get around the check | Relay | The relay's network has no IPv6 and no ICMP. The App Sandbox refuses the relay the ICMP socket a ping forwarder needs, so there is none. |
| A job reaches the relay itself | Relay | The relay serves one socket pair and has no listener, control API, DNS server, host alias or port forward. |
| A bug in Catflap's own code | Seatbelt | The tool runs in the App Sandbox (sandbox, virtualization, outgoing network). The relay inherits that sandbox: no user folders, no listening sockets. |
| A job keeps something for the next job | Supervisor | Every VM gets a fresh disk. It is unlinked as soon as the VM has it open, so it is gone when the VM ends, even after a `kill -9`. Ctrl-C, SIGTERM and SIGHUP stop the VM like a timeout. Console output is streamed, never written to a file. |

Catflap keeps only its own read-only assets on the Mac: the kernel and the initrd inside the app. Jobs cannot write to them.

## Seatbelt notes

- A Seatbelt profile cannot express address ranges, so it is not the network filter; the relay's check is.
- The App Sandbox works with an ad-hoc signature, as long as the tool sits in an app bundle.
- A sandboxed process cannot apply a second profile (`sandbox-exec` fails with "Operation not permitted"). So the relay runs under the App Sandbox it inherits, not a profile of its own.
- `netstat` shows nothing inside the sandbox. The check finds the Mac's listeners by connecting to every port on each of the Mac's IPv4 addresses and loopback.

## The check

- It needs two public test names to resolve: `localtest.me` and `<address>.nip.io`. If they do not, those probes print `unresolved` and the check fails.
- UDP gives no refusal, so a UDP probe can only say `answer` or `no-answer`. The one UDP probe is the gateway's DNS, which answers when the relay's check is off.

## Not covered

- Bugs in the VM's isolation itself: Virtualization.framework, the hypervisor, the virtio devices.
- What a job sends to the internet. It can reach anything public, including the router's public address and any port it forwards back to the Mac. That is the way out and back in that the design allows.
- Denial of service: a job can use all the CPU, memory and disk it was given, and the relay's bandwidth.
- The Mac's IPv6 addresses are not probed, since the VM has no IPv6.
- GitHub credentials. They come with the GitHub client, which is not built yet.
