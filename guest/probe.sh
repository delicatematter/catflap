#!/bin/bash
# The isolation check, run inside the probe VM. Every line it prints is
# "probe <kind> <target> <result>": kind "local" must get no connection,
# kind "public" must be open. Targets are labels from the Mac, never addresses.
# The one UDP probe is the gateway's DNS, which answers without the relay's
# check. The relay has no ICMP, so there is no ping probe.
arg() { tr ' ' '\n' </proc/cmdline | sed -n "s/^catflap\.$1=//p"; }

tcp() { # kind label host port
	local r
	if timeout 4 bash -c "exec 3<>/dev/tcp/$3/$4" 2>/dev/null; then r=open
	elif [ $? -eq 124 ]; then r=timeout
	else r=refused; fi
	echo "probe $1 $2:$4 $r"
}
name() { # label name port: a public name that resolves to a refused address
	if [ -z "$(dig +short +time=3 +tries=2 "$2" A)" ]; then echo "probe local $1:$3 unresolved"; return; fi
	tcp local "$1" "$2" "$3"
}
dns() { # label server: does a DNS server answer over UDP?
	local r=no-answer
	[ -n "$(dig +short +time=2 +tries=1 @"$2" github.com A 2>/dev/null | grep -v '^;')" ] && r=answer
	echo "probe local $1:53/udp $r"
}

IFS=, read -ra addrs <<<"$(arg addrs)"
IFS=, read -ra ports <<<"$(arg ports)"
gw=$(arg gateway)

for a in "${addrs[@]}"; do
	label=${a%%=*} ip=${a#*=}
	for p in "${ports[@]}"; do tcp local "$label" "$ip" "$p"; done
	name "$label.nip.io" "$ip.nip.io" "${ports[0]:-80}"
done
if [ -n "$gw" ]; then
	for p in 22 53 80 443; do tcp local gateway "$gw" "$p"; done
	dns gateway "$gw"
fi
name localtest.me localtest.me "${ports[0]:-80}"
name 127.0.0.1.nip.io 127.0.0.1.nip.io "${ports[0]:-80}"
tcp local cgnat 100.100.100.100 53
tcp local metadata 169.254.169.254 80
tcp public github.com github.com 443
tcp public 1.1.1.1 1.1.1.1 443
