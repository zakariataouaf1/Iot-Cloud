#!/bin/sh
# Génère une CA locale + certificats pour le test sécurisé (exécuté dans un conteneur alpine).
#   - ca.crt / ca.key          : notre autorité de certification
#   - mosquitto.crt/.key       : certificat serveur (noms : mosquitto, localhost, 127.0.0.1)
#   - telegraf, s01, s02, s03  : certificats clients signés par NOTRE CA
#   - pirate.crt/.key          : certificat signé par une AUTRE CA (doit être refusé)
set -e
cd "$(dirname "$0")"
umask 077
# CERT_DIR and MQTT_SANS let scripts/deploy.sh reuse this script for Kubernetes.
mkdir -p "${CERT_DIR:-certs}" && cd "${CERT_DIR:-certs}"

new_ca() {  # new_ca <fichier> <nom>
  if [ -s "$1.crt" ] && [ -s "$1.key" ]; then return 0; fi
  if [ -e "$1.crt" ] || [ -e "$1.key" ]; then
    echo "Incomplete CA pair: $1. Restore the missing file before continuing." >&2
    exit 1
  fi
  openssl req -x509 -new -nodes -newkey rsa:2048 -sha256 -days 365 \
    -keyout "$1.key" -out "$1.crt" -subj "/CN=$2" \
    -addext "basicConstraints=critical,CA:TRUE" \
    -addext "keyUsage=critical,keyCertSign,cRLSign" 2>/dev/null
}

sign() {  # sign <nom> <ca> <usage> [subjectAltName]
  if [ -s "$1.crt" ]; then
    if [ -s "$1.key" ]; then return 0; fi
    echo "Missing $1.key for existing $1.crt. Restore the key or move the certificate aside before reissuing." >&2
    exit 1
  fi
  if [ ! -s "$1.key" ]; then openssl genrsa -out "$1.key" 2048; fi
  openssl req -new -key "$1.key" -out "$1.csr" -subj "/CN=$1"
  {
    echo "basicConstraints=CA:FALSE"
    echo "keyUsage=critical,digitalSignature,keyEncipherment"
    echo "extendedKeyUsage=$3"
    echo "subjectKeyIdentifier=hash"
    echo "authorityKeyIdentifier=keyid"
    if [ -n "${4:-}" ]; then echo "subjectAltName=$4"; fi
  } > "$1.ext"
  openssl x509 -req -sha256 -days 365 -in "$1.csr" -CA "$2.crt" -CAkey "$2.key" -CAcreateserial \
    -out "$1.crt" -extfile "$1.ext" 2>/dev/null
  rm -f "$1.csr" "$1.ext"
  echo "  + $1 (signé par $2)"
}

echo "CA SecureIoT :"
new_ca ca "SecureIoT Local CA"
sign mosquitto ca serverAuth "${MQTT_SANS:-DNS:mosquitto,DNS:localhost,IP:127.0.0.1}"
sign telegraf ca clientAuth
for s in s01 s02 s03; do sign "$s" ca clientAuth; done

echo "CA pirate (non reconnue) :"
new_ca rogue-ca "Rogue CA"
sign pirate rogue-ca clientAuth

rm -f ./*.srl
chmod 644 mosquitto.key telegraf.key ./*.crt     # lisibles par les conteneurs (test local uniquement)
echo "OK : certificats générés dans certs/"
