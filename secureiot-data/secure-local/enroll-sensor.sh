#!/bin/sh

set -eu
umask 077

# Check arguments
if [ "$#" -ne 2 ]; then
    echo "Usage: $0 <sensor_id> <csr_file>"
    exit 1
fi

ID="$1"
CSR="$(realpath "$2")"

# Validate sensor identity
case "$ID" in
    s00|s01|s02|s03)
        echo "ERROR: Reserved sensor identity."
        exit 1
        ;;
    s[0-9][0-9])
        ;;
    *)
        echo "ERROR: Invalid sensor ID."
        exit 1
        ;;
esac

cd "$(dirname "$0")"

# Check CSR
if [ ! -f "$CSR" ]; then
    echo "ERROR: CSR file not found."
    exit 1
fi

# Check CA database
if [ ! -f certs/ca-db/index.txt ]; then
    echo "ERROR: CA database not initialized."
    exit 1
fi

# Lock CA database during enrollment
exec 9>certs/ca-db/ca.lock
flock -x 9

# Reject duplicate identities
if [ -e "certs/$ID.crt" ] || [ -e "certs/$ID.key" ]; then
    echo "ERROR: Sensor already exists."
    exit 1
fi

if awk -F '\t' -v cn="/CN=$ID" '
    $6 == cn { found=1 }
    END { exit !found }
' certs/ca-db/index.txt; then
    echo "ERROR: Identity already registered."
    exit 1
fi

# Verify CSR signature
if ! openssl req -in "$CSR" -noout -verify; then
    echo "ERROR: Invalid CSR signature."
    exit 1
fi

# Verify CSR identity
SUBJECT=$(openssl req -in "$CSR" \
    -noout -subject -nameopt RFC2253)

if [ "$SUBJECT" != "subject=CN=$ID" ]; then
    echo "ERROR: CSR identity does not match."
    exit 1
fi

# Sign certificate using existing CA
TMP=$(mktemp "certs/$ID.XXXXXX")
trap 'rm -f "$TMP"' EXIT

openssl ca \
    -config openssl.cnf \
    -batch \
    -rand_serial \
    -notext \
    -in "$CSR" \
    -out "$TMP"

# Verify the signed certificate
openssl verify -purpose sslclient \
    -CAfile certs/ca.crt "$TMP"

chmod 644 "$TMP"
mv "$TMP" "certs/$ID.crt"

echo "SUCCESS: Sensor $ID enrolled."
echo "Certificate: certs/$ID.crt"
