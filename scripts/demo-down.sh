#!/usr/bin/env bash
# Stop compute after a demo to save the student credit. Data, disks, certificates
# and configuration are kept; scripts/demo-up.sh brings everything back.
set -euo pipefail
az aks stop -g rg-siot -n aks-siot --no-wait
az vm deallocate -g rg-siot -n vm-siot-1 --no-wait
echo "Stopping AKS and deallocating the Wazuh VM (takes a few minutes in the background)."
