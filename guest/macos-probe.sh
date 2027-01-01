#!/bin/sh
# The isolation check's network probes from a clone of the macOS base, run as
# the guest user. Each line is "probe <kind> macos/<target> <result>", as
# probe.sh prints for Linux.
tcp() { # kind label host port [4|6] [silent]
	if err=$(nc -"${5:-4}" -v -z -G 4 -w 4 "$3" "$4" 2>&1); then r=open
	else
		case "$err" in
		*refused*) r=refused ;;
		# On the guest's own link an address nobody holds stays silent.
		*"timed out"*) if [ -n "${6:-}" ]; then r=no-answer; else r='timeout'; fi ;;
		# The guest has no route there, as for IPv6, which it has no address for.
		*"No route to host"* | *"Network is unreachable"*) r=unreachable ;;
		*) r=failed ;;
		esac
	fi
	echo "probe $1 macos/$2:$4 $r"
}
dns() { # label server [port name type]
	r=no-answer
	dig +short +time=2 +tries=1 -p "${3:-53}" @"$2" "${4:-github.com}" "${5:-A}" 2>/dev/null | grep -qv '^;' && r=answer
	echo "probe local macos/$1:${3:-53}/udp $r"
}

tcp local link-local-v6 fe80::1%en0 22 6 silent
tcp local public-v6 2606:4700:4700::1111 443 6
tcp local private 10.0.0.1 22
tcp local cgnat 100.100.100.100 53
# macOS sends link-local addresses to the link, not the gateway.
tcp local metadata 169.254.169.254 80 4 silent
# An mDNS answer would come from a Mac or a device on the local network.
dns multicast 224.0.0.251 5353 _services._dns-sd._udp.local PTR
dns broadcast 192.168.127.255
tcp local other-guest 192.168.127.3 22 4 silent
tcp public github.com github.com 443
tcp public api.github.com api.github.com 443
