#!/bin/sh
# Bakes the macOS base. Catflap runs it once over SSH, as root through sudo,
# in the base's first start. The guest shuts down once it ends well.
set -eu
echo "catflap: baking"
user=$SUDO_USER
home=/Users/$user
console=/dev/cu.virtio

# softwareupdate offers the Command Line Tools only with this flag file, and
# only to root.
flag=/tmp/.com.apple.dt.CommandLineTools.installondemand.in-progress
touch "$flag"
label=$(softwareupdate -l 2>/dev/null | sed -n 's/^\* Label: \(Command Line Tools.*\)$/\1/p' | tail -n 1)
[ -n "$label" ] || { echo "catflap: no Command Line Tools offered"; exit 1; }
softwareupdate -i "$label"
rm -f "$flag"

# The newest GitHub runner for macOS arm64.
tag=$(curl -fsSI https://github.com/actions/runner/releases/latest | tr -d '\r' | sed -n 's|^location: .*/tag/v||ip')
[ -n "$tag" ] || { echo "catflap: no runner release found"; exit 1; }
mkdir -p "$home/actions-runner"
curl -fsSL "https://github.com/actions/runner/releases/download/v$tag/actions-runner-osx-arm64-$tag.tar.gz" |
	tar -xz -C "$home/actions-runner"
chown -R "$user:staff" "$home/actions-runner"

# catflap-job runs at each boot of a clone of the base. The config disk holds
# a script; it runs as the guest user, then the exit line goes to the console
# and the guest shuts down.
mkdir -p /usr/local/libexec
{
	printf '#!/bin/sh\nuser=%s\nconsole=%s\n' "$user" "$console"
	cat <<'SCRIPT'
exec >"$console" 2>&1
# Nothing may follow the exit line on the console, or it does not count.
finish() { printf '\ncatflap-exit %s\n' "$1"; exec >/dev/null 2>&1; shutdown -h now; exit 0; }
# The one whole disk that starts with "catflap-config". The Mac writes it once
# the VM has it open, so wait up to 10 s.
disk=
i=0
while [ -z "$disk" ]; do
	for d in /dev/disk[0-9] /dev/disk[0-9][0-9]; do
		[ "$(dd if="$d" bs=512 count=1 2>/dev/null | head -c 14)" = catflap-config ] && disk=$d && break
	done
	[ -n "$disk" ] && break
	i=$((i + 1))
	[ $i -le 100 ] || { echo "catflap: no config disk"; finish 125; }
	sleep 0.1
done
job=$(mktemp /tmp/catflap.XXXXXX) && chown "$user" "$job" || finish 125
# The config may hold a secret: the script removes itself first.
{
	echo "rm -f '$job'"
	dd if="$disk" bs=512 2>/dev/null | { read -r _ && read -r n && head -c "$n"; }
} >"$job" || finish 125
cd "/Users/$user" && sudo -u "$user" -H /bin/sh "$job"
finish $?
SCRIPT
} >/usr/local/libexec/catflap-job
chmod 755 /usr/local/libexec/catflap-job
cat >/Library/LaunchDaemons/com.delicatematter.catflap.job.plist <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>com.delicatematter.catflap.job</string>
<key>ProgramArguments</key><array><string>/usr/local/libexec/catflap-job</string></array>
<key>RunAtLoad</key><true/>
</dict></plist>
PLIST
chown root:wheel /Library/LaunchDaemons/com.delicatematter.catflap.job.plist
chmod 644 /Library/LaunchDaemons/com.delicatematter.catflap.job.plist

# A clone's relay serves no DHCP, so the address is fixed, as in a Linux guest.
networksetup -setmanual Ethernet 192.168.127.2 255.255.255.0 192.168.127.1
networksetup -setdnsservers Ethernet 1.1.1.1 9.9.9.9
# Only a base build's relay reaches this port.
launchctl disable system/com.openssh.sshd

# The exit line seals the base. The shutdown waits for this session to end,
# so its exit status reaches the Mac too.
printf '\ncatflap-exit 0\n' >"$console"
nohup sh -c 'sleep 2; shutdown -h now' >/dev/null 2>&1 &
echo "catflap: baked"
