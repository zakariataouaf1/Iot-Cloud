#!/usr/bin/env bash
# Start the selected local stack.
set -euo pipefail
case "${1:-}" in insecure|secure-local) ;; *) echo "Usage: $0 insecure|secure-local" >&2; exit 2;; esac
cd "$(dirname "$0")/$1"
docker info >/dev/null
umask 077
mkdir -p secrets
chmod 700 secrets
if [[ $1 == secure-local ]]; then
    sh ./gen-certs.sh
    sh ./init-ca.sh
fi
for name in influx_admin_password influx_admin_token grafana_admin_password; do
  if [[ ! -s secrets/$name ]]; then openssl rand -hex 32 | tr -d '\n' > "secrets/$name"; fi
done
for mode in write read; do touch "secrets/influx_${mode}_token"; done
# Compose binds individual files into containers running under different UIDs.
chmod 644 secrets/*
docker compose up -d influxdb
influx() {
  docker compose exec -T influxdb sh -ec 'export INFLUX_TOKEN="$(cat /run/secrets/influx_admin_token)"; exec influx "$@"' sh "$@"
}
for ((i=0; i<60; i++)); do
  if buckets=$(influx bucket list -o secureiot -n iot --json 2>/dev/null); then break; fi
  sleep 2
done
bucket=$(python3 -c 'import json,sys; print(json.load(sys.stdin)[0]["id"])' <<< "$buckets")
for mode in write read; do
  token_file="secrets/influx_${mode}_token"
  if [[ ! -s $token_file || $(cat "$token_file") == placeholder ]]; then
    token=$(influx auth create -o secureiot "--${mode}-bucket" "$bucket" -d "local-$mode" --json |
      python3 -c 'import sys,json; print(json.load(sys.stdin)["token"])')
    printf '%s' "$token" > "$token_file"
  fi
done
docker compose up -d
if [[ $1 == secure-local ]]; then
    docker compose up -d --no-deps \
        --force-recreate mosquitto
fi
