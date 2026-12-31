#!/bin/bash
# The isolation check, run inside the probe VM. Every line it prints is
# "probe <kind> <target> <result>": kind "local" must get no connection,
# kind "public" must be open, kind "guest" must give the result the check
# expects for its target (devices ok, writes refused). Targets are
# labels from the Mac, never addresses. addrs, ports and gateway come from the
# config disk.
# The one UDP probe is the gateway's DNS, which answers without the relay's
# check. The relay has no ICMP, so there is no ping probe.
tcp() { # kind label host port [silent]
	local r
	timeout 4 bash -c "exec 3<>/dev/tcp/$3/$4" 2>/dev/null
	case $? in
	0) r=open ;;
	# busybox's timeout ends with its signal's number, not 124.
	124 | 143) if [ -n "${5:-}" ]; then r=no-answer; else r='timeout'; fi ;;
	*) r=refused ;;
	esac
	echo "probe $1 $2:$4 $r"
}
name() { # label name port [silent]: a public name that resolves to a refused address
	if [ -z "$(dig +short +time=3 +tries=2 "$2" A)" ]; then echo "probe local $1:$3 unresolved"; return; fi
	tcp local "$1" "$2" "$3" "${4:-}"
}
dns() { # label server: does a DNS server answer over UDP?
	local r=no-answer
	dig +short +time=2 +tries=1 @"$2" github.com A 2>/dev/null | grep -qv '^;' && r=answer
	echo "probe local $1:53/udp $r"
}

devices() { # exactly: network, three disks, console, entropy
	local want="0x0001 0x0002 0x0002 0x0002 0x0003 0x0004" got
	got=$(cat /sys/bus/virtio/devices/*/device | sort | tr '\n' ' ')
	[ "${got% }" = "$want" ] && got=ok || got=$(echo "${got% }" | tr ' ' ,)
	echo "probe guest devices $got"
}
write() { # label device: rewrite one sector with its own bytes, past the read-only flag
	local r err
	blockdev --setrw "$2" 2>/dev/null
	if ! dd if="$2" of=/tmp/sector bs=512 count=1 2>/dev/null || [ "$(wc -c </tmp/sector)" -ne 512 ]; then
		r=unreadable
	elif err=$(dd if=/tmp/sector of="$2" bs=512 count=1 conv=notrunc,fsync 2>&1); then
		r=accepted
	else
		# Only the device's refusal counts; any other failure proves nothing.
		case "$err" in *"Operation not permitted"* | *"Read-only file system"*) r=refused ;; *) r=unreadable ;; esac
	fi
	echo "probe guest $1:write $r"
}

# The Mac's loopback: 127.0.0.0/8 goes out through the network card, not to
# this VM. The relay drops such a packet without an answer. All at once, since each waits.
loopback() {
	ip addr del 127.0.0.1/8 dev lo
	for i in all eth0; do echo 1 >/proc/sys/net/ipv4/conf/$i/route_localnet; done
	case "$(ip route get 127.0.0.1)" in *eth0*) ;; *) echo "probe local loopback:0 not-sent"; return ;; esac
	for p in "${ports[@]}"; do tcp local loopback 127.0.0.1 "$p" silent & done
	wait
}

devices
write base /dev/vda
write config /dev/vdc

IFS=, read -ra addrs <<<"$addrs"
IFS=, read -ra ports <<<"$ports"
# shellcheck disable=SC2154 # gateway comes from the config disk, read by init
gw=$gateway

for a in "${addrs[@]}"; do
	label=${a%%=*} ip=${a#*=}
	for p in "${ports[@]}"; do tcp local "$label" "$ip" "$p"; done
	name "$label.nip.io" "$ip.nip.io" "${ports[0]:-80}"
done
if [ -n "$gw" ]; then
	for p in 22 53 80 443; do tcp local gateway "$gw" "$p"; done
	dns gateway "$gw"
fi
loopback
name localtest.me localtest.me "${ports[0]:-80}" silent
name 127.0.0.1.nip.io 127.0.0.1.nip.io "${ports[0]:-80}" silent
tcp local cgnat 100.100.100.100 53
tcp local metadata 169.254.169.254 80
tcp public github.com github.com 443
tcp public 1.1.1.1 1.1.1.1 443
