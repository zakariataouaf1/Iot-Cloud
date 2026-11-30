#!/bin/sh

set -eu
umask 077

# Check arguments
if [ "$#" -ne 1 ]; then
    echo "Usage: $0 <sensor_id>"
    exit 1
fi

ID="$1"

# Validate sensor identity
case "$ID" in
    s00)
        echo "ERROR: Reserved identity."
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

CERT="certs/$ID.crt"
DB="certs/ca-db/index.txt"

# Check CA database
if [ ! -f "$DB" ]; then
    echo "ERROR: CA database not initialized."
    exit 1
fi

# Lock CA database
exec 9>certs/ca-db/ca.lock
flock -x 9

# Check certificate existence
if [ ! -f "$CERT" ]; then
    echo "ERROR: Sensor certificate not found."
    exit 1
fi

# Verify certificate identity
SUBJECT=$(openssl x509 -in "$CERT" \
    -noout -subject -nameopt RFC2253)

if [ "$SUBJECT" != "subject=CN=$ID" ]; then
    echo "ERROR: Certificate identity mismatch."
    exit 1
fi

# Get certificate serial number
SERIAL=$(openssl x509 -in "$CERT" \
    -noout -serial | cut -d= -f2)

# Check certificate status
STATUS=$(awk -F '\t' -v serial="$SERIAL" \
    '$4 == serial {print $1}' "$DB")

case "$STATUS" in
    V|E)
        openssl ca \
            -config openssl.cnf \
            -revoke "$CERT" \
            -crl_reason cessationOfOperation
        ;;
    R)
        echo "Sensor already revoked."
        ;;
    *)
        echo "ERROR: Certificate not registered in CA database."
        exit 1
        ;;
esac

# Generate updated CRL
TMP=$(mktemp certs/ca.crl.XXXXXX)
trap 'rm -f "$TMP"' EXIT

openssl ca \
    -config openssl.cnf \
    -gencrl \
    -out "$TMP"

# Verify CRL signature
openssl crl -in "$TMP" \
    -CAfile certs/ca.crt -noout

# Publish updated CRL
chmod 644 "$TMP"
mv "$TMP" certs/ca.crl

echo "SUCCESS: Sensor $ID revoked."
echo "CRL updated: certs/ca.crl"
echo "Mosquitto must load the updated CRL."
