#!/usr/bin/env bash
# Restaure une sauvegarde du bucket « iot » dans une instance InfluxDB 2.7 NEUVE (KAN-24).
#
#   tools/restore-influx.sh [-p PROJET_RECUPERATION] REPERTOIRE_SAUVEGARDE
#
# - Démarre le projet Compose de récupération tools/recovery (par défaut : secureiot-recovery)
#   avec un volume neuf, sans port publié. La pile de production n'est ni arrêtée ni modifiée.
# - Refuse : un nom de projet de production, un volume de récupération déjà existant,
#   une cible où le bucket iot existe déjà, une sauvegarde incomplète ou altérée.
# - Les jetons de l'instance de récupération sont générés dans tools/recovery/secrets (hors Git).
# - Pour repartir de zéro : docker compose -p PROJET -f tools/recovery/docker-compose.yml down -v
set -euo pipefail
export MSYS_NO_PATHCONV=1   # Git Bash (Windows) : ne pas réécrire les chemins passés à Docker

usage() {
  sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'
}
fail() { echo "ÉCHEC : $*" >&2; exit 1; }
hostpath() { if command -v cygpath >/dev/null 2>&1; then cygpath -w "$1"; else printf '%s' "$1"; fi; }

project=secureiot-recovery
while getopts "p:h" opt; do
  case $opt in
    p) project=$OPTARG ;;
    h) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
done
shift $((OPTIND - 1))
[[ $# -eq 1 ]] || { usage >&2; exit 2; }

script_dir=$(cd "$(dirname "$0")" && pwd -P)
compose_file="$script_dir/recovery/docker-compose.yml"
secrets_dir="$script_dir/recovery/secrets"
compose() { docker compose -p "$project" -f "$(hostpath "$compose_file")" "$@"; }

# --- 1. Contrôle de la sauvegarde ------------------------------------------------------------
backup=$(cd "$1" 2>/dev/null && pwd -P) || fail "répertoire de sauvegarde introuvable : $1"
compgen -G "$backup/*.manifest" >/dev/null || fail "$backup ne contient pas de manifeste InfluxDB"
[[ -s $backup/SHA256SUMS ]] || fail "SHA256SUMS absent ou vide : restauration refusée"
(cd "$backup" && sha256sum --quiet -c SHA256SUMS) || fail "sommes de contrôle invalides : sauvegarde altérée"
echo "Intégrité de la sauvegarde vérifiée (SHA256SUMS)."
source_project=$(sed -n 's/^projet=//p' "$backup/backup-info.txt" 2>/dev/null || true)

# --- 2. Protection de la production ----------------------------------------------------------
[[ $project =~ ^[a-z0-9][a-z0-9_-]*$ ]] || fail "nom de projet invalide : $project"
case $project in
  securelocal | secureiotazure | insecure | secureiot-insecure)
    fail "« $project » est une pile de production : choisissez un projet de récupération distinct" ;;
esac
[[ $project != "$source_project" ]] || fail "le projet de récupération doit différer de la pile sauvegardée ($source_project)"
[[ $project == *recovery* ]] || fail "par sécurité, le nom du projet de récupération doit contenir « recovery »"

command -v docker >/dev/null 2>&1 || fail "la commande docker est introuvable"
docker info >/dev/null 2>&1 || fail "Docker ne répond pas (le démon est-il démarré ?)"

volume="${project}_influx-data"
if docker volume inspect "$volume" >/dev/null 2>&1; then
  fail "le volume $volume existe déjà (cible déjà utilisée). Pour repartir d'un volume neuf :
  docker compose -p $project -f $compose_file down -v"
fi

# --- 3. Instance de récupération neuve ---------------------------------------------------------
mkdir -p -m 700 "$secrets_dir"
chmod 700 "$secrets_dir"
for name in influx_admin_password influx_admin_token; do
  if [[ ! -s $secrets_dir/$name ]]; then
    (umask 077; openssl rand -hex 32 | tr -d '\r\n' > "$secrets_dir/$name")
  fi
done
chmod 644 "$secrets_dir/influx_admin_password" "$secrets_dir/influx_admin_token"   # lus par le conteneur sous un autre UID

echo "Démarrage de l'instance de récupération « $project » (volume neuf $volume)..."
compose up -d influxdb >/dev/null || fail "démarrage du projet de récupération impossible"
cid=$(compose ps -q influxdb)
[[ -n $cid ]] || fail "conteneur de récupération introuvable"

influx() {
  docker exec -i "$cid" sh -ec 'export INFLUX_TOKEN="$(cat /run/secrets/influx_admin_token)"; exec influx "$@"' sh "$@"
}
ready=""
for ((i = 0; i < 60; i++)); do
  if influx bucket list -o secureiot -n recovery-bootstrap >/dev/null 2>&1; then ready=1; break; fi
  sleep 2
done
[[ -n $ready ]] || fail "l'instance de récupération ne répond pas (docker logs ${cid:0:12})"
sleep 3   # fin de l'initialisation (setup) d'InfluxDB

if influx bucket list -o secureiot -n iot >/dev/null 2>&1; then
  fail "la cible contient déjà un bucket iot : restauration refusée"
fi

# --- 4. Restauration ----------------------------------------------------------------------------
tmp="/tmp/restore-$(basename "$backup")"
cleanup() { docker exec "$cid" rm -rf "$tmp" >/dev/null 2>&1 || true; }
trap cleanup EXIT
docker exec "$cid" rm -rf "$tmp"
docker cp "$(hostpath "$backup")" "$cid:$tmp" >/dev/null || fail "copie de la sauvegarde dans le conteneur impossible"
echo "Restauration du bucket iot..."
influx restore --bucket iot "$tmp" || fail "influx restore a échoué (voir le message ci-dessus)"

# --- 5. Vérification ------------------------------------------------------------------------------
influx bucket list -o secureiot -n iot >/dev/null 2>&1 || fail "le bucket iot est absent après la restauration"
echo
echo "Dernière température restaurée par capteur :"
docker exec -i "$cid" sh -c 'cat > /tmp/last.flux' <<'EOF'
from(bucket: "iot")
  |> range(start: 0)
  |> filter(fn: (r) => r._measurement == "telemetry" and r._field == "temperature")
  |> group(columns: ["device"])
  |> last()
  |> keep(columns: ["device", "_time", "_value"])
EOF
influx query -o secureiot -f /tmp/last.flux || fail "lecture des mesures restaurées impossible"

echo
echo "OK : sauvegarde restaurée dans le projet « $project » (volume $volume)."
echo "Relire un capteur : tools/influx-last.sh -p $project s01"
echo "Supprimer la récupération : docker compose -p $project -f $compose_file down -v"
