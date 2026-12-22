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

# With the Xcode checkbox on, the app's tar archive of the Mac's Xcode is the
# one whole disk that starts as a tar archive does.
for d in /dev/disk[0-9] /dev/disk[0-9][0-9]; do
	[ "$(dd if="$d" bs=512 count=1 2>/dev/null | tail -c +258 | head -c 5)" = ustar ] || continue
	echo "catflap: copying Xcode"
	tar -x -f "$d" -C /Applications
	xcode-select -s /Applications/Xcode.app
	xcodebuild -license accept
	xcodebuild -runFirstLaunch
	xcodebuild -version
	break
done

# The newest GitHub runner for macOS arm64. Not pinned: GitHub stops sending
# jobs to a runner 63 days after a newer release. Its release notes list each
# package's SHA-256.
release=$(curl -fsSL https://api.github.com/repos/actions/runner/releases/latest)
tag=$(printf %s "$release" | jq -r '.tag_name | ltrimstr("v")')
sha=$(printf %s "$release" | jq -r '.body' | sed -n 's/.*<!-- BEGIN SHA osx-arm64 -->\([0-9a-f]\{64\}\)<!-- END SHA osx-arm64 -->.*/\1/p')
if [ -z "$tag" ] || [ -z "$sha" ]; then echo "catflap: no runner release found"; exit 1; fi
tarball=/tmp/actions-runner.tar.gz
curl -fsSL -o "$tarball" "https://github.com/actions/runner/releases/download/v$tag/actions-runner-osx-arm64-$tag.tar.gz"
echo "$sha  $tarball" | shasum -a 256 -c - >/dev/null || { echo "catflap: the runner $tag does not match the SHA-256 in its release notes"; exit 1; }
mkdir -p "$home/actions-runner"
tar -xz -f "$tarball" -C "$home/actions-runner"
rm -f "$tarball"
chown -R "$user:staff" "$home/actions-runner"

# catflap-runner: the job a macOS runner's guest runs. As catflap-with-docker
# does on Linux, it hands the one-job config in CATFLAP_OFFER to the runner
# only as its environment input, which the runner clears once read.
mkdir -p /usr/local/libexec
cat >/usr/local/libexec/catflap-runner <<'SCRIPT'
#!/bin/sh
[ -n "${CATFLAP_OFFER:-}" ] || { echo "catflap: no CATFLAP_OFFER"; exit 125; }
ACTIONS_RUNNER_INPUT_JITCONFIG=$(printf %s "$CATFLAP_OFFER" | base64 -d 2>/dev/null) && [ -n "$ACTIONS_RUNNER_INPUT_JITCONFIG" ] ||
	{ echo "catflap: CATFLAP_OFFER is not base64"; exit 125; }
export ACTIONS_RUNNER_INPUT_JITCONFIG
unset CATFLAP_OFFER
cd "$HOME/actions-runner" && exec ./run.sh
SCRIPT
chmod 755 /usr/local/libexec/catflap-runner

# catflap-job, from guest/macos-job.sh, which the app passes as CATFLAP_JOB.
# Its line 1 is replaced, so it must be the shebang.
[ "$(printf %s "$CATFLAP_JOB" | head -n 1)" = '#!/bin/sh' ] || { echo "catflap: the job script does not start with #!/bin/sh"; exit 1; }
{
	printf '#!/bin/sh\nuser=%s\nconsole=%s\n' "$user" "$console"
	printf %s "$CATFLAP_JOB" | sed 1d
} >/usr/local/libexec/catflap-job
chmod 755 /usr/local/libexec/catflap-job
cat >/usr/local/libexec/catflap-session <<'SCRIPT'
#!/bin/sh
# In the guest user's desktop session: the job catflap-job left, if any.
run=/private/var/catflap
[ -f "$run/job" ] || exit 0
cd "$HOME" && /bin/sh "$run/job" >"$run/out" 2>&1
echo $? >"$run/code.new" && mv "$run/code.new" "$run/code"
SCRIPT
chmod 755 /usr/local/libexec/catflap-session
cat >/Library/LaunchDaemons/com.delicatematter.catflap.job.plist <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>com.delicatematter.catflap.job</string>
<key>ProgramArguments</key><array><string>/usr/local/libexec/catflap-job</string></array>
<key>RunAtLoad</key><true/>
</dict></plist>
PLIST
cat >/Library/LaunchAgents/com.delicatematter.catflap.session.plist <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>com.delicatematter.catflap.session</string>
<key>ProgramArguments</key><array><string>/usr/local/libexec/catflap-session</string></array>
<key>LimitLoadToSessionType</key><string>Aqua</string>
<key>RunAtLoad</key><true/>
</dict></plist>
PLIST
for f in /Library/LaunchDaemons/com.delicatematter.catflap.job.plist /Library/LaunchAgents/com.delicatematter.catflap.session.plist; do
	chown root:wheel "$f"
	chmod 644 "$f"
done

# Apple's guest setup logged the user in and stored the password for that
# in /etc/kcpassword. Only a GPU runner's clone logs in again; its desktop
# never sleeps, locks or starts the screen saver.
defaults delete /Library/Preferences/com.apple.loginwindow autoLoginUser 2>/dev/null || true
pmset -a sleep 0 displaysleep 0 disksleep 0
sudo -u "$user" defaults write com.apple.screensaver idleTime -int 0
sudo -u "$user" defaults write com.apple.screensaver askForPassword -int 0
defaults write /Library/Preferences/com.apple.screensaver loginWindowIdleTime -int 0
[ -f /etc/kcpassword ] || { echo "catflap: no automatic login was stored"; exit 1; }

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
