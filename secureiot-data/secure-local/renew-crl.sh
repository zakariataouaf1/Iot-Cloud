#!/bin/sh

set -eu

cd "$(dirname "$0")"

# Regenerate the CRL without losing revocations
sh ./init-ca.sh

# Recreate only the MQTT broker
docker compose -f docker-compose.yml \
    up -d --no-deps --force-recreate mosquitto

echo "SUCCESS: CRL renewed and loaded by Mosquitto."
