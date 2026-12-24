# Local sensor pipeline (Docker Compose)

> The production platform now runs on AKS: see the [main README](../README.md).
> This folder is the local development stack. It also holds the original scripts the
> Kubernetes version reuses: `secure-local/gen-certs.sh`, `enroll-sensor.sh`, `revoke-sensor.sh`
> and `init-ca.sh` (Zakariyae), and `tools/*influx*` (Ilyas, ported to `k8s/data/backup.yaml`).

From this directory on Linux, run `./start-local.sh secure-local` (Docker Compose, OpenSSL, Bash, Python 3). Grafana is at http://localhost:3001; sign in as `admin` with the password from `secure-local/secrets/grafana_admin_password`.

For the secure stack, create a local Python environment and install the simulator dependency before publishing readings with the device certificate.

```sh
python3 -m venv .venv
.venv/bin/python -m pip install -r requirements.txt
.venv/bin/python tools/publish-test.py --host localhost --port 8883 --devices s01 --count 5 \
  --ca secure-local/certs/ca.crt --cert secure-local/certs/s01.crt --key secure-local/certs/s01.key
```

The stack stores the device ID from the topic as the InfluxDB tag `device` in the `iot` bucket. Grafana reads the bucket using its own token. Generated certificates and secrets are for local use.

## Sauvegarde et restauration des mesures (KAN-24)

Trois scripts, à lancer depuis ce dossier, permettent de récupérer les mesures même si le
volume InfluxDB devient inutilisable. Ils utilisent `influx backup` / `influx restore`
d'InfluxDB 2.7 et le jeton administrateur déjà fourni par le secret Compose
`influx_admin_token`. La pile d'origine continue de recevoir des mesures pendant toute
l'opération.

| Script | Rôle |
|---|---|
| `tools/backup-influx.sh [-p PILE] DESTINATION` | Sauvegarde à chaud le bucket `iot` dans `DESTINATION/iot-<pile>-<horodatage UTC>`, hors du volume InfluxDB, avec `backup-info.txt` et `SHA256SUMS`. Tout échec s'affiche en `ÉCHEC : …` avec un code de sortie non nul. |
| `tools/restore-influx.sh [-p PROJET] SAUVEGARDE` | Vérifie la sauvegarde, démarre le projet Compose de récupération `tools/recovery` (par défaut `secureiot-recovery`) sur un volume neuf, sans port publié, puis y restaure le bucket `iot`. Refuse un nom de pile de production, un volume déjà existant ou une cible où `iot` existe déjà. |
| `tools/influx-last.sh -p PILE CAPTEUR [ARRÊT]` | Affiche la dernière température d'un capteur (identifiant, horodatage complet, valeur), éventuellement avant un instant donné. |

Les sauvegardes (`backups/`) et les jetons de l'instance de récupération
(`tools/recovery/secrets/`) sont exclus de Git.

### Essai complet en local (pile `securelocal`)

```sh
# 1. Une mesure de référence, puis sa lecture
.venv/bin/python tools/publish-test.py --host localhost --port 8883 --devices s01 --count 1 \
  --ca secure-local/certs/ca.crt --cert secure-local/certs/s01.crt --key secure-local/certs/s01.key
tools/influx-last.sh -p securelocal s01            # noter _time et _value

# 2. Sauvegarde (la pile continue de tourner)
tools/backup-influx.sh -p securelocal backups/

# 3. De nouvelles mesures arrivent pendant la récupération
.venv/bin/python tools/publish-test.py --host localhost --port 8883 --devices s01 --count 5 \
  --ca secure-local/certs/ca.crt --cert secure-local/certs/s01.crt --key secure-local/certs/s01.key

# 4. Restauration sur un volume neuf, puis relecture
tools/restore-influx.sh backups/iot-securelocal-AAAAMMJJTHHMMSSZ
tools/influx-last.sh -p secureiot-recovery s01     # même capteur, même horodatage, même valeur qu'à l'étape 1

# 5. Nettoyage de la récupération (la production n'est pas touchée)
docker compose -p secureiot-recovery -f tools/recovery/docker-compose.yml down -v
```

À l'étape 4, la production affiche déjà des mesures plus récentes, tandis que l'instance
de récupération s'arrête à la dernière mesure sauvegardée.

## Gestion dynamique des capteurs MQTT

Cette fonctionnalité permet d'inscrire et de révoquer dynamiquement des capteurs MQTT en utilisant l'autorité de certification (CA) existante.

### 1. Initialisation de la CA

```bash
./secure-local/init-ca.sh
```

Cette commande initialise la base de données OpenSSL, importe les certificats existants et génère la liste de révocation (CRL).

### 2. Inscription d'un nouveau capteur

Sur le poste du capteur, générer une clé privée et une demande de signature CSR :

```bash
umask 077
openssl genrsa -out s04.key 2048
openssl req -new -key s04.key -out s04.csr -subj "/CN=s04"
```

Transmettre uniquement le CSR à l'administrateur.

Depuis le répertoire `secureiot-data`, l'administrateur exécute :

```bash
./secure-local/enroll-sensor.sh s04 /chemin/vers/s04.csr
```

Le certificat signé est disponible dans `secure-local/certs/s04.crt`.

Retourner le certificat signé et le certificat public de la CA au capteur. La clé privée reste sur le poste du capteur.

### 3. Publication MQTT sécurisée

Depuis le poste du capteur :

```bash
mosquitto_pub -h localhost -p 8883 \
  --cafile ca.crt \
  --cert s04.crt \
  --key s04.key \
  -t sensors/s04/telemetry \
  -m '{"temperature":25.5,"humidity":60,"battery":99}' \
  -q 1
```

Les mesures peuvent être consultées dans Grafana.

Adresse locale : http://localhost:3001

### 4. Révocation d'un capteur

```bash
./secure-local/revoke-sensor.sh s04
```

Appliquer la CRL mise à jour au courtier MQTT :

```bash
sudo docker compose \
  -f secure-local/docker-compose.yml \
  up -d --no-deps --force-recreate mosquitto
```

Les nouvelles connexions utilisant le certificat révoqué sont refusées. Les autres capteurs conservent leur accès.

### 5. Renouvellement de la CRL

```bash
sudo ./secure-local/renew-crl.sh
```

La CRL possède une durée de validité de 30 jours. Son renouvellement conserve les révocations existantes.

### 7. Sécurité

- Authentification mutuelle mTLS sur le port 8883.
- Contrôle d'accès MQTT par identité.
- Refus des inscriptions en double.
- Vérification de l'identité contenue dans le CSR.
- Protection des identités réservées.
- Persistance des révocations après redémarrage.
- Conservation de la CA, des certificats et des volumes existants.
- Exclusion des clés privées, secrets et données de la CA du dépôt Git.

### 8. Tests réalisés en local

| Test | Résultat |
|---|---|
| Inscription du capteur s04 | Réussi |
| Publication MQTT sécurisée | Réussi |
| Visualisation dans Grafana | Réussi |
| Refus des doublons | Réussi |
| Révocation du capteur s04 | Réussi |
| Refus du certificat révoqué | Réussi |
| Publication du capteur s01 après révocation | Réussi |
| Persistance après redémarrage | Réussi |
| Renouvellement de la CRL | Réussi |

Le déploiement et l'activation du renouvellement automatique sur Azure restent à valider sur la VM de l'équipe.
