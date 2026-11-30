#!/usr/bin/env bash
# Sauvegarde à chaud du bucket « iot » d'une pile SecureIoT en cours d'exécution (KAN-24).
#
#   tools/backup-influx.sh [-p PROJET_COMPOSE] REPERTOIRE_DESTINATION
#
# - Utilise « influx backup » d'InfluxDB 2.7, exécuté dans le conteneur influxdb de la pile,
#   avec le jeton administrateur déjà fourni par le secret Compose influx_admin_token.
# - La pile continue de recevoir des mesures pendant la sauvegarde.
# - La copie est écrite hors du volume InfluxDB, dans REPERTOIRE_DESTINATION/iot-<projet>-<horodatage UTC>.
# - Ajoute backup-info.txt (contexte) et SHA256SUMS (contrôle d'intégrité utilisé par restore-influx.sh).
# - Sans -p, la pile est détectée automatiquement si une seule pile SecureIoT tourne.
set -euo pipefail
export MSYS_NO_PATHCONV=1   # Git Bash (Windows) : ne pas réécrire les chemins passés à Docker
umask 077

usage() {
  sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'
}
fail() { echo "ÉCHEC : $*" >&2; exit 1; }
hostpath() { if command -v cygpath >/dev/null 2>&1; then cygpath -w "$1"; else printf '%s' "$1"; fi; }

project=""
while getopts "p:h" opt; do
  case $opt in
    p) project=$OPTARG ;;
    h) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
done
shift $((OPTIND - 1))
[[ $# -eq 1 ]] || { usage >&2; exit 2; }
dest=$1

command -v docker >/dev/null 2>&1 || fail "la commande docker est introuvable"
docker info >/dev/null 2>&1 || fail "Docker ne répond pas (le démon est-il démarré ?)"

if [[ -z $project ]]; then
  mapfile -t projects < <(docker ps --filter label=com.docker.compose.service=influxdb \
    --format '{{.Label "com.docker.compose.project"}}' | grep -v -- '-recovery$' | sort -u || true)
  [[ ${#projects[@]} -eq 1 ]] ||
    fail "précisez la pile avec -p (piles InfluxDB en cours : ${projects[*]:-aucune})"
  project=${projects[0]}
fi

cid=$(docker ps -q --filter "label=com.docker.compose.project=$project" \
  --filter label=com.docker.compose.service=influxdb | head -n 1)
[[ -n $cid ]] || fail "aucun conteneur influxdb en cours d'exécution pour la pile « $project »"

mkdir -p "$dest" || fail "impossible de créer le répertoire $dest"
dest_abs=$(cd "$dest" && pwd -P)
case $dest_abs in
  /var/lib/docker/*) fail "la destination doit être hors des volumes Docker (reçu : $dest_abs)" ;;
esac

name="iot-${project}-$(date -u +%Y%m%dT%H%M%SZ)"
stage=$(mktemp -d "$dest_abs/.partial-$name.XXXXXXXX")
target="$dest_abs/$name-${stage##*.}"
tmp=""
cleanup() {
  if [[ -n $tmp ]]; then docker exec "$cid" rm -rf "$tmp" >/dev/null 2>&1 || true; fi
  rm -rf "$stage"
}
trap cleanup EXIT
tmp=$(docker exec "$cid" mktemp -d /tmp/secureiot-backup.XXXXXXXX)

echo "Sauvegarde du bucket iot de la pile « $project » (conteneur ${cid:0:12})..."
docker exec "$cid" sh -ec \
  'INFLUX_TOKEN="$(cat /run/secrets/influx_admin_token)" influx backup --org secureiot --bucket iot "$1"' \
  sh "$tmp" || fail "influx backup a échoué (voir le message ci-dessus)"

docker exec "$cid" sh -c 'ls "$1"/*.manifest >/dev/null 2>&1' sh "$tmp" ||
  fail "la sauvegarde ne contient pas de manifeste ; elle est inutilisable"

docker cp "$cid:$tmp/." "$(hostpath "$stage")" >/dev/null ||
  fail "copie de la sauvegarde hors du conteneur impossible vers $stage"

{
  echo "projet=$project"
  echo "org=secureiot"
  echo "bucket=iot"
  echo "date_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "influxdb=$(docker exec "$cid" influxd version 2>/dev/null | head -n 1)"
} > "$stage/backup-info.txt"

(cd "$stage" && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS) ||
  fail "calcul des sommes de contrôle impossible"
chmod -R go-rwx "$stage" 2>/dev/null || true

files=$(find "$stage" -type f | wc -l)
[[ $files -ge 3 ]] || fail "sauvegarde incomplète dans $stage"

mv -T "$stage" "$target" || fail "publication de la sauvegarde impossible"
trap - EXIT
cleanup
echo "OK : sauvegarde créée dans $target ($files fichiers, $(du -sh "$target" | cut -f1))"
