#!/usr/bin/env bash
# Run on Zakaria's laptop. SSH forwards terminate at loopback on the Azure VM.
set -euo pipefail
cd "$(dirname "$0")"
.venv/bin/python -c 'import paho.mqtt.client'
vm_ip=$(az network public-ip show -g rg-siot -n pip-siot-vm1 --query ipAddress -o tsv)
[[ -n "$vm_ip" ]] || { echo "Azure returned no VM address." >&2; exit 1; }
host="azureuser@$vm_ip"
umask 077
work=$(mktemp -d)
ctl="$work/ssh"
cleanup() {
  if [[ -S "$ctl" ]]; then ssh -S "$ctl" -O exit "$host" >/dev/null 2>&1 || true; fi
  rm -rf "$work"
}
trap cleanup EXIT
if ! LC_ALL=C ssh -M -S "$ctl" -o ConnectionAttempts=3 -o StrictHostKeyChecking=yes -o ConnectTimeout=10 -o ExitOnForwardFailure=yes \
  -L 127.0.0.1:18883:127.0.0.1:8883 -L 127.0.0.1:13001:127.0.0.1:3001 -fN "$host" 2>"$work/ssh-error"; then
  cat "$work/ssh-error" >&2
  if grep -qi 'connection timed out' "$work/ssh-error"; then
    echo "Checking the laptop IP and Azure SSH rule..." >&2
    ../infra/terraform/check-ssh.sh
    echo "If the IP check is False and access is Deny, run ../infra/terraform/update-ssh-ip.sh." >&2
  fi
  exit 1
fi
remote() { ssh -S "$ctl" "$host" "$@"; }
remote 'test "$(hostname -s)" = vm-siot-1 && docker info --format "Azure host vm-siot-1, Docker {{.ServerVersion}}" && mkdir -p -m 700 ~/secureiot-demo'
# Only these source files cross the tunnel. The VM generates its own credentials.
tar -cf - start-local.sh tools/setup-viewer.py tools/{backup-influx,restore-influx,influx-last}.sh tools/recovery/docker-compose.yml \
  secure-local/{docker-compose.yml,gen-certs.sh,mosquitto} secure/telegraf secure/grafana common/grafana |
  remote 'cd ~/secureiot-demo && tar -xf - && COMPOSE_PROJECT_NAME=secureiotazure ./start-local.sh secure-local'
remote 'cd ~/secureiot-demo/secure-local && export COMPOSE_PROJECT_NAME=secureiotazure
  for i in $(seq 1 60); do
    if curl -fsS http://127.0.0.1:3001/api/health >/dev/null 2>&1 && docker compose logs --tail=80 telegraf | grep -Fq "Connected ["; then exit 0; fi
    sleep 2
  done
  echo "Dashboard or MQTT collector did not become ready." >&2
  docker compose ps
  exit 1'
remote 'cd ~/secureiot-demo && python3 tools/setup-viewer.py'
# Fetch just the credentials consumed by the existing end-to-end test.
remote 'cd ~/secureiot-demo/secure-local && tar -cf - certs/ca.crt certs/s0[123].crt certs/s0[123].key secrets/grafana_viewer_password' |
  tar -xf - -C "$work"
.venv/bin/python tools/demo-secure.py --runtime "$work" --mqtt-port 18883 --grafana-port 13001 --viewer
echo "PASS: laptop sensors verified through the Azure VM's Grafana data source."
if [[ -t 0 ]]; then
  echo "Dashboard: http://127.0.0.1:13001/d/secureiot-telemetry (login: secureiot-viewer)."
  printf 'In a second laptop terminal, read the viewer password with: cat %q\n' "$work/secrets/grafana_viewer_password"
  read -r -p 'Press Enter after taking the screenshot to close the tunnel. '
fi
