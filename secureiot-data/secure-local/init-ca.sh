#!/bin/sh

set -eu
umask 077

cd "$(dirname "$0")"

# Verify existing CA
if [ ! -s certs/ca.crt ] || [ ! -s certs/ca.key ]; then
    echo "ERROR: Existing CA not found."
    exit 1
fi

# Initialize CA database
mkdir -p certs/ca-db/newcerts

exec 9>certs/ca-db/ca.lock
flock -x 9

[ -f certs/ca-db/index.txt ] || touch certs/ca-db/index.txt

[ -f certs/ca-db/serial ] || \
    echo "1000" > certs/ca-db/serial

[ -f certs/ca-db/crlnumber ] || \
    echo "1000" > certs/ca-db/crlnumber

# Import existing sensor certificates
for ID in s01 s02 s03; do

    CERT="certs/$ID.crt"

    [ -f "$CERT" ] || continue

    SERIAL=$(openssl x509 -in "$CERT" \
        -noout -serial | cut -d= -f2)

    if awk -F '\t' -v serial="$SERIAL" '
        $4 == serial {found=1}
        END {exit !found}
    ' certs/ca-db/index.txt; then

        echo "$ID already registered."

    else

        openssl verify -purpose sslclient \
            -CAfile certs/ca.crt "$CERT"

        openssl ca -config openssl.cnf \
            -valid "$CERT"

        echo "$ID imported successfully."

    fi
done

# Generate CRL from existing database
TMP=$(mktemp certs/ca.crl.XXXXXX)
trap 'rm -f "$TMP"' EXIT

openssl ca -config openssl.cnf \
    -gencrl -out "$TMP"

openssl crl -in "$TMP" \
    -CAfile certs/ca.crt -noout

chmod 644 "$TMP"
mv "$TMP" certs/ca.crl

echo "OK: CA database and CRL initialized."
