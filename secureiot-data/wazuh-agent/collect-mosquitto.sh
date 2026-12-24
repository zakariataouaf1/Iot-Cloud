#!/bin/bash
COMPOSE_FILE="${1:-$HOME/IOT-Cloud/secureiot-data/secure-local/docker-compose.yml}"
LOG_FILE="${HOME}/secureiot-preuves/mosquitto.log"
mkdir -p "$(dirname "$LOG_FILE")"
echo "[$(date)] Starting Mosquitto log capture → $LOG_FILE"
docker compose -f "$COMPOSE_FILE" logs --timestamps -f mosquitto >> "$LOG_FILE" 2>&1
