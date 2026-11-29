# Local sensor pipeline

From this directory on Linux, run `./start-local.sh insecure` for the isolated baseline or `./start-local.sh secure-local` for the certificate-based stack. Both require Docker Compose, OpenSSL, Bash and Python 3. Both stacks can run together with Docker Compose 2.24.4 or newer. The secured dashboard uses http://localhost:3001 and the baseline uses http://localhost:3000. Each keeps its own database volume and generated credentials.

For a baseline smoke check, wait for Telegraf to connect, then send one reading from inside the Compose network:

```sh
docker compose -f insecure/docker-compose.yml exec mosquitto mosquitto_pub \
  -t sensors/s01/telemetry -m '{"temperature":22.5,"humidity":41,"battery":88}' -q 1
```

Open http://localhost:3000, sign in as `admin` with the password from `<mode>/secrets/grafana_admin_password`, and open **SecureIoT → Sensor telemetry**. Check that s01 appears with the three values above. The plaintext broker is only reachable inside the baseline network.

For the secure stack, create a local Python environment and install the simulator dependency before publishing readings with the device certificate.

```sh
python3 -m venv .venv
.venv/bin/python -m pip install -r requirements.txt
.venv/bin/python tools/publish-test.py --host localhost --port 8883 --devices s01 --count 5 \
  --ca secure-local/certs/ca.crt --cert secure-local/certs/s01.crt --key secure-local/certs/s01.key
```

Both stacks store the device ID from the topic as the InfluxDB tag `device` in the `iot` bucket. Grafana reads the bucket using its own token. Generated certificates and secrets are for local use.

## Démonstration pour la revue de projet

Depuis ce dossier, avec la pile sécurisée démarrée, lancer
`.venv/bin/python tools/demo-secure.py`. Le script compare deux connexions TLS au même
courtier, puis envoie trois mesures par capteur avec les identités s01, s02 et s03.
Il interroge la source InfluxDB de Grafana pour vérifier les nouvelles mesures et
le compteur de capteurs actifs. Une panne réseau ou une erreur de validation du
certificat serveur interrompt le test.

Afficher les résultats horodatés et le tableau **Sensor telemetry** sur le port 3001.
Le compteur inclut tout capteur ayant transmis une température dans les cinq dernières
minutes. Pour le volet cloud, présenter séparément les ressources du groupe Azure
`rg-siot`. La démonstration des capteurs s'exécute actuellement sur Docker local.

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

### Sur la VM Azure (pile `secureiotazure`)

```sh
# Sur la VM, dans le dossier secureiot-data déployé
tools/backup-influx.sh -p secureiotazure ~/backups

# Depuis le poste de l'administrateur : récupérer la sauvegarde hors de la VM
scp -r azureuser@<IP_VM>:backups/iot-secureiotazure-AAAAMMJJTHHMMSSZ ./backups/

# Restaurer (sur la VM ou sur un poste avec Docker), dans un projet de récupération distinct
tools/restore-influx.sh -p secureiot-recovery backups/iot-secureiotazure-AAAAMMJJTHHMMSSZ
tools/influx-last.sh -p secureiot-recovery s01
```

Sous Windows, lancer les scripts depuis Git Bash ; ils désactivent eux-mêmes la conversion
des chemins (`MSYS_NO_PATHCONV=1`).
