# Repository Guidelines

## Project Structure

- `infra/terraform/`: Azure network, NSG and the Wazuh VM (`vm-siot-1`). Its state file lives outside the repo (`*.tfbackend`).
- `infra/aks/`: AKS cluster, container registry, node subnet. Its local state file is `infra/aks/terraform.tfstate`. Never delete it.
- `k8s/`: Kubernetes manifests, one folder per namespace layer. `scripts/deploy.sh` renders the `ACR/`, `:TAG`, `__HOST__` and `__DEVICE__` placeholders.
- `apps/control-center/`: FastAPI and vanilla JS web UI. Build it from the repo root, because it copies the PKI scripts from `secureiot-data/secure-local/`.
- `apps/sensor/`: the simulated MQTT device image.
- `security/wazuh/`: Wazuh installer for the VM, decoders and rules.
- `secureiot-data/`: the original Docker Compose stack and the teammates' scripts.
- `.secrets/`: generated passwords, PKI and `ACCESS.txt`. Ignored by Git.

## Build, Deploy, Demo

- Build images with a **new tag every time**. Nodes use `IfNotPresent`, so re-pushing the same tag is not picked up.
- `scripts/deploy.sh <tag>` is idempotent. `scripts/demo-up.sh` and `scripts/demo-down.sh` start and stop billing. `scripts/wazuh-tunnel.sh` opens the Wazuh UI.

## Conventions

- Use two-space YAML, pin image versions, and set a security context (non-root, dropped capabilities) on every pod.
- Any new network flow needs a NetworkPolicy in `k8s/security/network-policies.yaml`.
- Never commit secrets, keys or `.tfvars`. Validate changes against the live cluster with the README demo script.
- Commit subjects are short and imperative, for example `Add sensor backoff`.
