#!/usr/bin/env bash
# Small private CA for node_exporter TLS and mTLS (labs, or sites without a PKI).
#
#   tools/node_exporter/gen-certs.sh ca
#   tools/node_exporter/gen-certs.sh server web-01.example.com DNS:web-01.example.com,IP:10.0.0.11
#   tools/node_exporter/gen-certs.sh client prometheus DNS:prometheus.internal
#
# Files go to $CERT_DIR (default: files/node_exporter/certs): ca.crt, ca.key, <name>.crt, <name>.key
# Existing files are never overwritten. Encrypt the keys before committing them:
#   ansible-vault encrypt files/node_exporter/certs/*.key
set -euo pipefail

CERT_DIR="${CERT_DIR:-files/node_exporter/certs}"
DAYS="${DAYS:-825}"
CA_DAYS="${CA_DAYS:-3650}"
KIND="${1:-}"
NAME="${2:-}"
SANS="${3:-DNS:$NAME}"

umask 077
mkdir -p "$CERT_DIR"
new_key() { openssl ecparam -genkey -name prime256v1 -noout -out "$1"; }
must_not_exist() { [ ! -e "$1" ] || { echo "$1 already exists" >&2; exit 1; }; }

case "$KIND" in
  ca)
    must_not_exist "$CERT_DIR/ca.key"
    new_key "$CERT_DIR/ca.key"
    printf '%s\n' '[req]' 'distinguished_name=dn' 'x509_extensions=ext' 'prompt=no' '[dn]' 'CN=node_exporter CA' \
      '[ext]' 'basicConstraints=critical,CA:TRUE' 'keyUsage=critical,keyCertSign,cRLSign' 'subjectKeyIdentifier=hash' \
      | openssl req -x509 -new -key "$CERT_DIR/ca.key" -days "$CA_DAYS" -config /dev/stdin -out "$CERT_DIR/ca.crt"
    echo "Created $CERT_DIR/ca.crt" ;;
  server|client)
    [ -n "$NAME" ] || { echo "A name is required" >&2; exit 1; }
    [ -f "$CERT_DIR/ca.key" ] || { echo "Run '$0 ca' first" >&2; exit 1; }
    must_not_exist "$CERT_DIR/$NAME.key"
    tmp="$(mktemp -d)"
    trap 'rm -rf "$tmp"' EXIT
    new_key "$CERT_DIR/$NAME.key"
    openssl req -new -key "$CERT_DIR/$NAME.key" -subj "/CN=$NAME" -out "$tmp/csr"
    printf '%s\n' "subjectAltName=$SANS" 'basicConstraints=CA:FALSE' 'keyUsage=critical,digitalSignature' \
      "extendedKeyUsage=${KIND}Auth" 'subjectKeyIdentifier=hash' 'authorityKeyIdentifier=keyid' > "$tmp/ext"
    openssl x509 -req -in "$tmp/csr" -CA "$CERT_DIR/ca.crt" -CAkey "$CERT_DIR/ca.key" \
      -set_serial "0x$(openssl rand -hex 16)" -days "$DAYS" -sha256 -extfile "$tmp/ext" -out "$CERT_DIR/$NAME.crt"
    echo "Created $CERT_DIR/$NAME.crt ($KIND, $SANS)" ;;
  *) sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
