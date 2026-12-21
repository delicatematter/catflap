#!/bin/sh
# For ghcr.io/actions/actions-runner. Run once by the prep VM, as root in the
# image's root, when the base disk is built.
set -eu
export DEBIAN_FRONTEND=noninteractive

# dockerd needs iptables for its bridge network; the image lacks it.
apt-get update -qq
apt-get install -y -qq --no-install-recommends iptables >/dev/null
rm -rf /var/lib/apt/lists/*

# Docker's overlays cannot sit on the job VM's overlay root, so its data goes on
# the scratch disk's ext4.
mkdir -p /etc/catflap
echo /var/lib/docker >/etc/catflap/scratch-paths

# catflap-with-docker COMMAND...: starts dockerd, then runs COMMAND as runner.
# Without a decodable CATFLAP_OFFER it exits 125 before either.
# A one-job config in CATFLAP_OFFER reaches the runner only as its environment
# input, which the runner clears once read: never argv, a log or a file.
# dockerd gets neither.
# The runner keeps the job's pid, so the TERM the init sends on a stop reaches
# run.sh, which passes it to the runner: the runner then ends its job on GitHub.
# runuser would SIGKILL it 2 s after passing a signal on.
cat >/usr/local/bin/catflap-with-docker <<'SCRIPT'
#!/bin/sh
[ -n "${CATFLAP_OFFER:-}" ] || { echo "catflap: no CATFLAP_OFFER"; exit 125; }
ACTIONS_RUNNER_INPUT_JITCONFIG=$(printf %s "$CATFLAP_OFFER" | base64 -d 2>/dev/null) && [ -n "$ACTIONS_RUNNER_INPUT_JITCONFIG" ] ||
	{ echo "catflap: CATFLAP_OFFER is not base64"; exit 125; }
export ACTIONS_RUNNER_INPUT_JITCONFIG
unset CATFLAP_OFFER
env -u ACTIONS_RUNNER_INPUT_JITCONFIG dockerd >/var/log/dockerd.log 2>&1 &
i=0
until docker info >/dev/null 2>&1; do
	i=$((i + 1))
	[ $i -le 300 ] || { echo "catflap: dockerd did not start"; tail -20 /var/log/dockerd.log; exit 125; }
	sleep 0.1
done
cd /home/runner
export RUNNER_MANUALLY_TRAP_SIG=1 HOME=/home/runner USER=runner LOGNAME=runner
exec setpriv --reuid=runner --regid=runner --init-groups -- "$@"
SCRIPT
chmod 755 /usr/local/bin/catflap-with-docker
