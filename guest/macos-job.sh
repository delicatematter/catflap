#!/bin/sh
# shellcheck disable=SC2015,SC2154 # C runs on any failure; the bake sets user and console
# catflap-job: the macOS base's LaunchDaemon. The bake replaces line 1 with
# the shebang and the values of user and console.

run=/private/var/catflap

# Nothing may follow the exit line on the console, or it does not count.
finish() { printf '\ncatflap-exit %s\n' "$1"; exec >/dev/null 2>&1; shutdown -h now; exit 0; }

# Runs the rest of its arguments once a second until they succeed, for up to $1 s.
wait_for() {
	n=$1
	shift
	until "$@"; do
		[ "$n" -gt 0 ] || return 1
		n=$((n - 1))
		sleep 1
	done
}
# shellcheck disable=SC2329 # wait_for runs it
logged_in() { [ "$(stat -f %Su /dev/console 2>/dev/null)" = "$user" ]; }
# shellcheck disable=SC2329
window_or_user() { logged_in || pgrep -x loginwindow >/dev/null; }

# A kill before the login window starts misses. A session from before the job
# existed never runs it, so the first kill comes even if the user is logged in.
log_in() {
	echo "catflap: logging $user in"
	wait_for 60 window_or_user
	for _ in 1 2 3; do
		killall loginwindow 2>/dev/null
		wait_for 30 logged_in && { echo "catflap: $user is logged in"; return 0; }
	done
	echo "catflap: $user was not logged in"
	return 1
}

# The job in the desktop session. Its output comes back through a pipe.
gpu() {
	mkfifo "$run/out" && chown "$user" "$run/out" || return 125
	cat "$run/out" &
	relay=$!
	if ! defaults write /Library/Preferences/com.apple.loginwindow autoLoginUser "$user" || ! log_in; then
		# Reaped here, the shell's "Terminated" line cannot reach the console.
		{ kill "$relay" && wait "$relay"; } 2>/dev/null
		return 125
	fi
	until [ -f "$run/code" ]; do sleep 1; done
	wait "$relay"
	# The guest user writes the code, so it must be a status.
	code=$(cat "$run/code")
	case $code in '' | *[!0-9]* | ????*) code=256 ;; esac
	[ "$code" -le 255 ] || { echo "catflap: the session gave no exit status"; return 125; }
	return "$code"
}

exec >"$console" 2>&1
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
rm -rf "$run" && mkdir -m 700 "$run" && chown "$user" "$run" || finish 125
job=$run/job
# The config may hold a secret: the script removes itself first.
{
	echo "rm -f '$job'"
	dd if="$disk" bs=512 2>/dev/null | { read -r _ && read -r n && head -c "$n"; }
} >"$job" && chown "$user" "$job" || finish 125
if [ "$(sed -n 2p "$job")" != "#catflap-gpu" ]; then
	cd "/Users/$user" && sudo -u "$user" -H /bin/sh "$job"
	finish $?
fi
gpu
finish $?
