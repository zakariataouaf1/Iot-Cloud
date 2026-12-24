#!/usr/bin/env bash
# Install a single-node Wazuh (manager + indexer + dashboard) on the Azure VM vm-siot-1.
# Run from the laptop: security/wazuh/setup-wazuh-vm.sh
# - default passwords are replaced by random ones (saved in ../../.secrets/wazuh.env, not in Git)
# - the manager accepts syslog only from the private VNet (AKS nodes subnet)
# - SecureIoT decoders and rules are installed
set -euo pipefail
cd "$(dirname "$0")"
VM=${VM:-azureuser@$(az vm show -d -g rg-siot -n vm-siot-1 --query publicIps -o tsv)}
VERSION=4.12.0
SECRETS=../../.secrets/wazuh.env
mkdir -p ../../.secrets && chmod 700 ../../.secrets
if [[ ! -s $SECRETS ]]; then
  umask 077
  {
    echo "WAZUH_INDEXER_PASSWORD=Ix$(openssl rand -hex 12)A1"
    echo "WAZUH_DASHBOARD_PASSWORD=Db$(openssl rand -hex 12)B2"
    echo "WAZUH_API_PASSWORD=Api.$(openssl rand -hex 10)Z9"
  } > "$SECRETS"
fi
source "$SECRETS"

scp -q local_rules.xml local_decoder.xml "$VM:/tmp/"
ssh "$VM" VERSION="$VERSION" IX="$WAZUH_INDEXER_PASSWORD" DB="$WAZUH_DASHBOARD_PASSWORD" API="$WAZUH_API_PASSWORD" bash -s <<'REMOTE'
set -euo pipefail
echo "vm.max_map_count=262144" | sudo tee /etc/sysctl.d/99-wazuh.conf >/dev/null
sudo sysctl -q -p /etc/sysctl.d/99-wazuh.conf
cd ~
[ -d wazuh-docker ] || git clone -q --depth 1 -b "v$VERSION" https://github.com/wazuh/wazuh-docker.git
cd wazuh-docker/single-node
mkdir -p config/secureiot
cp /tmp/local_rules.xml /tmp/local_decoder.xml config/secureiot/

# Syslog input restricted to the private network
if ! grep -q "<connection>syslog</connection>" config/wazuh_cluster/wazuh_manager.conf; then
  python3 - <<'PY'
p = "config/wazuh_cluster/wazuh_manager.conf"
s = open(p).read()
block = """  <remote>
    <connection>syslog</connection>
    <port>514</port>
    <protocol>udp</protocol>
    <allowed-ips>10.10.0.0/16</allowed-ips>
    <allowed-ips>172.16.0.0/12</allowed-ips>
  </remote>

"""
s = s.replace("  <remote>", block + "  <remote>", 1)
open(p, "w").write(s)
PY
fi

# Replace the default passwords before the first start
hash() { docker run --rm "wazuh/wazuh-indexer:$VERSION" bash /usr/share/wazuh-indexer/plugins/opensearch-security/tools/hash.sh -p "$1" </dev/null 2>/dev/null | tail -1; }
if [ ! -f config/secureiot/.passwords-set ]; then
  HA=$(hash "$IX"); HD=$(hash "$DB")
  python3 - "$HA" "$HD" <<'PY'
import re, sys
p = "config/wazuh_indexer/internal_users.yml"
s = open(p).read()
for user, h in (("admin", sys.argv[1]), ("kibanaserver", sys.argv[2])):
    s = re.sub(rf'(\n{user}:\n\s+hash: )"[^"]*"', rf'\g<1>"{h}"', s)
open(p, "w").write(s)
PY
  sed -i "s|password: \".*\"|password: \"$API\"|" config/wazuh_dashboard/wazuh.yml
  touch config/secureiot/.passwords-set
fi

cat > docker-compose.override.yml <<YML
services:
  wazuh.manager:
    environment:
      - INDEXER_PASSWORD=$IX
      - API_PASSWORD=$API
    volumes:
      - ./config/secureiot/local_rules.xml:/wazuh-config-mount/etc/rules/local_rules.xml
      - ./config/secureiot/local_decoder.xml:/wazuh-config-mount/etc/decoders/local_decoder.xml
  wazuh.dashboard:
    environment:
      - INDEXER_PASSWORD=$IX
      - DASHBOARD_PASSWORD=$DB
      - API_PASSWORD=$API
YML
chmod 600 docker-compose.override.yml

sudo test -s config/wazuh_indexer_ssl_certs/root-ca.pem || \
  docker compose -f generate-indexer-certs.yml run --rm -T generator </dev/null >/dev/null 2>&1
docker compose up -d </dev/null 2>&1 | tail -4
echo "Wazuh starting. Dashboard: https://<vm>/ (via SSH tunnel), indexer on 10.10.1.4:9200 (VNet only)."
REMOTE
