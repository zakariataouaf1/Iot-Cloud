#!/usr/bin/env bash
# Start everything before a demo (~5 minutes): Wazuh VM + AKS cluster.
set -euo pipefail
echo "Starting vm-siot-1 (Wazuh) and aks-siot..."
az vm start -g rg-siot -n vm-siot-1 --no-wait
state=$(az aks show -g rg-siot -n aks-siot --query powerState.code -o tsv)
[[ $state == Running ]] || az aks start -g rg-siot -n aks-siot
az aks get-credentials -g rg-siot -n aks-siot --overwrite-existing >/dev/null
az vm wait -g rg-siot -n vm-siot-1 --custom "instanceView.statuses[?code=='PowerState/running']" >/dev/null
echo "Waiting for the platform pods..."
for ns in iot-edge iot-data iot-identity iot-apps iot-devices; do
  kubectl wait --for=condition=Ready pods --all -n "$ns" --timeout=600s >/dev/null
done
kubectl get pods -A -l 'app in (mosquitto,telegraf,influxdb,keycloak,grafana,control-center,sensor)'
echo
echo "Ready: https://secureiot-upf.belgiumcentral.cloudapp.azure.com/"
echo "Wazuh needs ~2 more minutes to accept logs after the VM boots."
