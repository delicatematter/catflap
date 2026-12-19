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
cat >/usr/local/bin/catflap-with-docker <<'SCRIPT'
#!/bin/sh
env -u CATFLAP_OFFER -u ACTIONS_RUNNER_INPUT_JITCONFIG dockerd >/var/log/dockerd.log 2>&1 &
i=0
until docker info >/dev/null 2>&1; do
	i=$((i + 1))
	[ $i -le 300 ] || { echo "catflap: dockerd did not start"; tail -20 /var/log/dockerd.log; exit 125; }
	sleep 0.1
done
cd /home/runner
exec runuser -u runner -- "$@"
SCRIPT
chmod 755 /usr/local/bin/catflap-with-docker

# catflap-github-runner: runs GitHub's runner for the one job in CATFLAP_OFFER.
# The config reaches the runner only through its environment input, which the
# runner clears once read: never argv, a log or a file.
cat >/usr/local/bin/catflap-github-runner <<'SCRIPT'
#!/bin/sh
set -eu
[ -n "${CATFLAP_OFFER:-}" ] || { echo "catflap: no CATFLAP_OFFER"; exit 125; }
ACTIONS_RUNNER_INPUT_JITCONFIG=$(printf %s "$CATFLAP_OFFER" | base64 -d)
unset CATFLAP_OFFER
export ACTIONS_RUNNER_INPUT_JITCONFIG
exec /usr/local/bin/catflap-with-docker /home/runner/run.sh
SCRIPT
chmod 755 /usr/local/bin/catflap-github-runner
