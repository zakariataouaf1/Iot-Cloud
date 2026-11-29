#!/usr/bin/env bash
# Affiche la dernière température d'un capteur dans une pile (production ou récupération).
#
#   tools/influx-last.sh -p PROJET_COMPOSE CAPTEUR [ARRET_RFC3339]
#
# Exemples :
#   tools/influx-last.sh -p securelocal s01
#   tools/influx-last.sh -p secureiot-recovery s01
#   tools/influx-last.sh -p securelocal s01 2026-11-29T21:00:00Z   # dernière mesure avant cet instant
set -euo pipefail
export MSYS_NO_PATHCONV=1

fail() { echo "ÉCHEC : $*" >&2; exit 1; }
project=""
while getopts "p:h" opt; do
  case $opt in
    p) project=$OPTARG ;;
    h) sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) exit 2 ;;
  esac
done
shift $((OPTIND - 1))
[[ -n $project && $# -ge 1 && $# -le 2 ]] || fail "usage : $0 -p PROJET CAPTEUR [ARRET_RFC3339]"
device=$1
stop=${2:-now()}
[[ $device =~ ^[A-Za-z0-9_-]+$ ]] || fail "identifiant de capteur invalide : $device"
[[ $stop == "now()" || $stop =~ ^[0-9T:.+Z-]+$ ]] || fail "instant d'arrêt invalide : $stop"

cid=$(docker ps -q --filter "label=com.docker.compose.project=$project" \
  --filter label=com.docker.compose.service=influxdb | head -n 1)
[[ -n $cid ]] || fail "aucun conteneur influxdb en cours d'exécution pour la pile « $project »"

docker exec -i "$cid" sh -c 'cat > /tmp/influx-last.flux' <<EOF
from(bucket: "iot")
  |> range(start: 0, stop: $stop)
  |> filter(fn: (r) => r._measurement == "telemetry" and r.device == "$device" and r._field == "temperature")
  |> last()
  |> keep(columns: ["device", "_time", "_value"])
EOF
docker exec "$cid" sh -ec 'export INFLUX_TOKEN="$(cat /run/secrets/influx_admin_token)"; exec influx query -o secureiot -f /tmp/influx-last.flux'
