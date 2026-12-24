#!/usr/bin/env bash
# Open the Wazuh dashboard through SSH (the VM exposes only SSH, from one /32 address).
# If SSH times out, your public IP changed: run ../infra/terraform/update-ssh-ip.sh first.
set -euo pipefail
ip=$(az vm show -d -g rg-siot -n vm-siot-1 --query publicIps -o tsv)
echo "Wazuh dashboard: https://localhost:8443  (user admin, password in .secrets/wazuh.env)"
echo "Press Ctrl+C to close the tunnel."
exec ssh -N -L 8443:localhost:443 "azureuser@$ip"
