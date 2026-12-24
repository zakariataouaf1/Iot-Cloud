#!/usr/bin/env bash
# Deploy (or update) the whole SecureIoT platform on AKS. Idempotent: safe to re-run.
#   Prerequisites: infra/aks applied, `az login`, kubectl context aks-siot, helm.
#   Usage: scripts/deploy.sh [image-tag]
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
TAG=${1:-1.4}
ACR=${ACR:-acrsecureiotupf.azurecr.io}
HOST=${HOST:-secureiot-upf.belgiumcentral.cloudapp.azure.com}
MQTT_HOST=${MQTT_HOST:-$HOST}   # same public IP, port 8883 (Traefik TCP passthrough)
PUBLIC_URL="https://$HOST"
S=$ROOT/.secrets
PKI=$S/pki
export PATH=$HOME/.local/bin:$PATH
umask 077
mkdir -p "$S" "$PKI"
step() { printf '\n\033[1;34m== %s\033[0m\n' "$*"; }
rand() { openssl rand -hex "${1:-24}"; }
secret_exists() { kubectl get secret "$2" -n "$1" >/dev/null 2>&1; }
apply_secret() { kubectl create secret generic "$2" -n "$1" "${@:3}" --dry-run=client -o yaml | kubectl apply -f - >/dev/null; }
render() { sed -e "s#ACR/#$ACR/#g" -e "s#:TAG#:$TAG#g" -e "s#__HOST__#$HOST#g" "$@"; }

step "Passwords (generated once, kept in .secrets/, never in Git)"
if [[ ! -s $S/platform.env ]]; then
  cat > "$S/platform.env" <<ENV
INFLUX_ADMIN_PASSWORD=$(rand)
INFLUX_ADMIN_TOKEN=$(rand 32)
GRAFANA_ADMIN_PASSWORD=$(rand 12)
GRAFANA_CLIENT_SECRET=$(rand)
CC_CLIENT_SECRET=$(rand)
SESSION_SECRET=$(rand 32)
KEYCLOAK_DB_PASSWORD=$(rand)
KEYCLOAK_ADMIN_PASSWORD=Kc-$(rand 8)
ADMIN_USER_PASSWORD=Equipe-$(rand 5)
VIEWER_USER_PASSWORD=Prof-$(rand 5)
INTERN_USER_PASSWORD=Intern-$(rand 5)
ENV
fi
set -a; source "$S/platform.env"; [[ -f $S/wazuh.env ]] && source "$S/wazuh.env"; set +a

step "Certificates (SecureIoT CA, broker, Telegraf, sensors s01-s03, rogue CA)"
CERT_DIR=$PKI MQTT_SANS="DNS:mosquitto,DNS:mosquitto.iot-edge.svc.cluster.local,DNS:$MQTT_HOST,DNS:localhost" \
  sh secureiot-data/secure-local/gen-certs.sh >/dev/null
if [[ ! -s $PKI/initial.crl ]]; then   # empty CRL so Mosquitto can start; the Control Center maintains it afterwards
  d=$(mktemp -d); touch "$d/index.txt"; echo 1000 > "$d/crlnumber"
  printf '[ca]\ndefault_ca=c\n[c]\ndatabase=%s/index.txt\ncrlnumber=%s/crlnumber\ndefault_md=sha256\ndefault_crl_days=365\n' "$d" "$d" > "$d/cnf"
  openssl ca -config "$d/cnf" -gencrl -keyfile "$PKI/ca.key" -cert "$PKI/ca.crt" -out "$PKI/initial.crl" 2>/dev/null
  rm -rf "$d"
fi

step "Namespaces, Let's Encrypt issuer, public endpoints"
kubectl apply -f k8s/00-namespaces.yaml -f k8s/platform/cluster-issuer.yaml >/dev/null
INFRA=$(python3 - <<PY
import json
print(json.dumps({
  "Region": "Azure Belgium Central (rg-siot)",
  "Kubernetes": "AKS aks-siot, 2 x Standard_B2s_v2, Azure CNI overlay + Calico",
  "Registry": "$ACR (private, AcrPull managed identity)",
  "Web entry point": "$PUBLIC_URL",
  "MQTT entry point": "mqtts://$MQTT_HOST:8883",
  "SIEM": "Wazuh 4.12 on vm-siot-1 (Standard_D2as_v4), private IP 10.10.1.4",
  "Network": "vnet-siot 10.10.0.0/16: snet-siot (VM), snet-aks (nodes)",
  "Provisioning": "Terraform: infra/terraform (VM, network) + infra/aks (cluster, registry)",
}))
PY
)
for ns in iot-identity iot-apps; do
  kubectl create configmap public-endpoints -n $ns --from-literal=public_url="$PUBLIC_URL" \
    --from-literal=keycloak_url="$PUBLIC_URL/auth" --from-literal=infra_json="$INFRA" \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null
done

step "Secrets"
apply_secret iot-edge mosquitto-tls --from-file=ca.crt="$PKI/ca.crt" --from-file=tls.crt="$PKI/mosquitto.crt" --from-file=tls.key="$PKI/mosquitto.key"
secret_exists iot-edge mosquitto-crl || apply_secret iot-edge mosquitto-crl --from-file=ca.crl="$PKI/initial.crl"
apply_secret iot-data influx-admin --from-literal=admin-password="$INFLUX_ADMIN_PASSWORD" --from-literal=admin-token="$INFLUX_ADMIN_TOKEN"
apply_secret iot-data telegraf-mqtt --from-file=ca.crt="$PKI/ca.crt" --from-file=tls.crt="$PKI/telegraf.crt" --from-file=tls.key="$PKI/telegraf.key"
apply_secret iot-identity keycloak-db --from-literal=password="$KEYCLOAK_DB_PASSWORD"
apply_secret iot-identity keycloak-admin --from-literal=password="$KEYCLOAK_ADMIN_PASSWORD"
PUBLIC_URL=$PUBLIC_URL envsubst < k8s/identity/secureiot-realm.json.tpl > "$S/secureiot-realm.json"
apply_secret iot-identity keycloak-realm --from-file=secureiot-realm.json="$S/secureiot-realm.json"
apply_secret iot-apps pki-seed --from-file="$PKI/ca.crt" --from-file="$PKI/ca.key" \
  --from-file="$PKI/s01.crt" --from-file="$PKI/s02.crt" --from-file="$PKI/s03.crt"
apply_secret iot-apps attack-certs --from-file="$PKI/ca.crt" --from-file="$PKI/pirate.crt" --from-file="$PKI/pirate.key" \
  --from-file="$PKI/s01.crt" --from-file="$PKI/s01.key"
for d in s01 s02 s03; do
  apply_secret iot-devices "sensor-$d" --from-file=ca.crt="$PKI/ca.crt" --from-file=tls.crt="$PKI/$d.crt" --from-file=tls.key="$PKI/$d.key"
  kubectl label secret "sensor-$d" -n iot-devices app=sensor device=$d --overwrite >/dev/null
done
kubectl create configmap grafana-dashboards -n iot-apps --from-file=secureiot-data/common/grafana/dashboards/ \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null

step "Data layer: InfluxDB"
kubectl apply -f k8s/data/influxdb.yaml >/dev/null
kubectl rollout status statefulset/influxdb -n iot-data --timeout=300s
if ! secret_exists iot-data influx-write-token || ! secret_exists iot-apps grafana || ! secret_exists iot-apps control-center; then
  ix() { kubectl exec -n iot-data influxdb-0 -- influx "$@" -t "$INFLUX_ADMIN_TOKEN"; }
  bucket=$(ix bucket list -o secureiot -n iot --json | python3 -c 'import json,sys; print(json.load(sys.stdin)[0]["id"])')
  write=$(ix auth create -o secureiot --write-bucket "$bucket" -d telegraf-write --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["token"])')
  read=$(ix auth create -o secureiot --read-bucket "$bucket" -d dashboards-read --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["token"])')
  apply_secret iot-data influx-write-token --from-literal=token="$write"
  apply_secret iot-apps grafana --from-literal=admin-password="$GRAFANA_ADMIN_PASSWORD" \
    --from-literal=influx-read-token="$read" --from-literal=oauth-client-secret="$GRAFANA_CLIENT_SECRET"
  apply_secret iot-apps control-center --from-literal=OIDC_CLIENT_SECRET="$CC_CLIENT_SECRET" \
    --from-literal=INFLUX_TOKEN="$read" --from-literal=SESSION_SECRET="$SESSION_SECRET" \
    --from-literal=WAZUH_INDEXER_PASSWORD="${WAZUH_INDEXER_PASSWORD:-}" --from-literal=INTERN_PASSWORD="$INTERN_USER_PASSWORD"
fi

step "Workloads"
for f in k8s/edge/mosquitto.yaml k8s/data/telegraf.yaml k8s/data/backup.yaml \
         k8s/identity/postgres.yaml k8s/identity/keycloak.yaml \
         k8s/apps/grafana.yaml k8s/apps/control-center.yaml k8s/apps/ingress.yaml \
         k8s/security/fluent-bit.yaml k8s/security/network-policies.yaml; do
  render "$f" | kubectl apply -f - >/dev/null && echo "  applied $f"
done
for d in s01 s02 s03; do render k8s/devices/sensor.yaml.tpl | sed "s/__DEVICE__/$d/g" | kubectl apply -f - >/dev/null; done
echo "  applied sensors s01 s02 s03"

step "Waiting for rollouts"
for w in iot-edge/deployment/mosquitto iot-data/deployment/telegraf iot-identity/statefulset/postgres \
         iot-identity/deployment/keycloak iot-apps/deployment/grafana iot-apps/deployment/control-center; do
  kubectl rollout status "${w#*/}" -n "${w%%/*}" --timeout=420s
done

cat > "$S/ACCESS.txt" <<TXT
SecureIoT access (generated $(date -u +%FT%TZ)) - keep private
Control Center : $PUBLIC_URL/
Grafana        : $PUBLIC_URL/grafana/
Keycloak admin : $PUBLIC_URL/auth/admin/   admin / $KEYCLOAK_ADMIN_PASSWORD
MQTT (devices) : mqtts://$MQTT_HOST:8883 (client certificate required)

Keycloak realm "secureiot" users:
  equipe-demo  (admin)   $ADMIN_USER_PASSWORD
  prof-demo    (viewer)  $VIEWER_USER_PASSWORD
  intern-demo  (viewer, brute-force target) $INTERN_USER_PASSWORD
Grafana local admin (break-glass): admin / $GRAFANA_ADMIN_PASSWORD
Wazuh dashboard: scripts/wazuh-tunnel.sh then https://localhost:8443  admin / ${WAZUH_INDEXER_PASSWORD:-?}
TXT
step "Done"
cat "$S/ACCESS.txt"
