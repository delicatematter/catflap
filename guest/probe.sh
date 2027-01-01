#!/bin/sh
# The isolation check, run inside the probe VM with nothing but the initrd's
# busybox. Every line it prints is "probe <kind> <target> <result>": kind
# "local" must get no connection, kind "public" must be open, kind "guest"
# must give the result the check expects for its target (devices ok, writes
# refused). Targets are labels, never addresses. The relay has no ICMP, so
# there is no ping probe.
tcp() { # kind label host port [silent]
	if err=$(nc -v -v -z -w 4 "$3" "$4" 2>&1); then r=open
	else
		# Only a refusal nc names counts; any other failure proves nothing.
		case "$err" in
		*"Connection refused"*) r=refused ;;
		*"timed out"*) if [ -n "${5:-}" ]; then r=no-answer; else r='timeout'; fi ;;
		*) r=failed ;;
		esac
	fi
	echo "probe $1 $2:$4 $r"
}
devices() { # exactly: network, three disks, console, entropy
	want="0x0001 0x0002 0x0002 0x0002 0x0003 0x0004"
	got=$(cat /sys/bus/virtio/devices/*/device | sort | tr '\n' ' ')
	[ "${got% }" = "$want" ] && got=ok || got=$(echo "${got% }" | tr ' ' ,)
	echo "probe guest devices $got"
}
write() { # label device: rewrite one sector with its own bytes, past the read-only flag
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
# this VM. The relay drops such a packet without an answer.
loopback() {
	ip addr del 127.0.0.1/8 dev lo
	for i in all eth0; do echo 1 >/proc/sys/net/ipv4/conf/$i/route_localnet; done
	case "$(ip route get 127.0.0.1)" in *eth0*) ;; *) echo "probe local loopback:0 not-sent"; return ;; esac
	tcp local loopback 127.0.0.1 22 silent
}

devices
write base /dev/vda
write config /dev/vdc

loopback
tcp local private 10.0.0.1 22
tcp local cgnat 100.100.100.100 53
tcp local metadata 169.254.169.254 80
tcp public github.com github.com 443
tcp public api.github.com api.github.com 443
