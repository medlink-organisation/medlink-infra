#!/usr/bin/env bash
# Persistence-only migration for the already-active production TLS material.
# Run on Vault EC2 through SSM. It does not change vault.hcl or restart Vault.
set -euo pipefail
umask 077

if [ "$#" -ne 0 ]; then
  echo "usage: sudo $0" >&2
  exit 64
fi
if [ "$(id -u)" -ne 0 ]; then
  echo "run as root" >&2
  exit 77
fi

ACTIVE_DIR=/etc/vault.d/tls
ACTIVE_CA=$ACTIVE_DIR/ca.crt
ACTIVE_CERT=$ACTIVE_DIR/vault.crt
ACTIVE_KEY=$ACTIVE_DIR/vault.key
DATA_MOUNT=/opt/vault/data
PERSISTENT_DIR=$DATA_MOUNT/.tls
MIN_VALIDITY_SECONDS=${MIN_VALIDITY_SECONDS:-2592000}
PRIVATE_IP=${VAULT_PRIVATE_IP:-}

for command in openssl mountpoint stat find mktemp; do
  command -v "$command" >/dev/null || { echo "missing command: $command" >&2; exit 69; }
done
mountpoint -q "$DATA_MOUNT" || {
  echo "$DATA_MOUNT is not a mount point; refusing to write to the root volume" >&2
  exit 73
}

for source_file in "$ACTIVE_CA" "$ACTIVE_CERT" "$ACTIVE_KEY"; do
  [ -f "$source_file" ] && [ -s "$source_file" ] || {
    echo "missing or empty active TLS file: $source_file" >&2
    exit 66
  }
  [ "$(stat -c %U "$source_file")" = root ] || {
    echo "$source_file must be owned by root" >&2
    exit 65
  }
done
[ "$(stat -c %a:%U:%G "$ACTIVE_DIR")" = 750:root:vault ] || {
  echo "$ACTIVE_DIR must be mode 750 and owned by root:vault" >&2
  exit 65
}
[ "$(stat -c %a:%U:%G "$ACTIVE_CA")" = 644:root:vault ] || {
  echo "$ACTIVE_CA must be mode 644 and owned by root:vault" >&2
  exit 65
}
[ "$(stat -c %a:%U:%G "$ACTIVE_CERT")" = 644:root:vault ] || {
  echo "$ACTIVE_CERT must be mode 644 and owned by root:vault" >&2
  exit 65
}
[ "$(stat -c %a:%U:%G "$ACTIVE_KEY")" = 640:root:vault ] || {
  echo "$ACTIVE_KEY must be mode 640 and owned by root:vault" >&2
  exit 65
}

openssl x509 -in "$ACTIVE_CA" -noout -checkend "$MIN_VALIDITY_SECONDS" >/dev/null || {
  echo "CA certificate expires within $MIN_VALIDITY_SECONDS seconds" >&2
  exit 65
}
openssl x509 -in "$ACTIVE_CA" -noout -ext basicConstraints | grep -q 'CA:TRUE' || {
  echo "$ACTIVE_CA is not a CA certificate" >&2
  exit 65
}
openssl x509 -in "$ACTIVE_CERT" -noout -checkend "$MIN_VALIDITY_SECONDS" >/dev/null || {
  echo "Vault certificate expires within $MIN_VALIDITY_SECONDS seconds" >&2
  exit 65
}
openssl x509 -in "$ACTIVE_CERT" -noout -purpose | grep -q '^SSL server *: Yes' || {
  echo "$ACTIVE_CERT is not valid for TLS server authentication" >&2
  exit 65
}
openssl pkey -in "$ACTIVE_KEY" -noout -check >/dev/null
openssl verify -CAfile "$ACTIVE_CA" "$ACTIVE_CERT" >/dev/null

cert_public_key=$(openssl x509 -in "$ACTIVE_CERT" -pubkey -noout | sha256sum | cut -d' ' -f1)
key_public_key=$(openssl pkey -in "$ACTIVE_KEY" -pubout | sha256sum | cut -d' ' -f1)
[ "$cert_public_key" = "$key_public_key" ] || {
  echo "Vault certificate and private key do not match" >&2
  exit 65
}

san_extension=$(openssl x509 -in "$ACTIVE_CERT" -noout -ext subjectAltName)
[ -n "$san_extension" ] || { echo "Vault certificate has no SAN extension" >&2; exit 65; }
openssl x509 -in "$ACTIVE_CERT" -noout -checkip 127.0.0.1 >/dev/null || {
  echo "Vault certificate must contain the 127.0.0.1 IP SAN" >&2
  exit 65
}
if [ -z "$PRIVATE_IP" ]; then
  PRIVATE_IP=$(ip -4 route get 1.1.1.1 | awk '{for (i=1; i<=NF; i++) if ($i == "src") {print $(i+1); exit}}')
fi
[ -n "$PRIVATE_IP" ] || { echo "unable to determine the Vault private IP" >&2; exit 65; }
openssl x509 -in "$ACTIVE_CERT" -noout -checkip "$PRIVATE_IP" >/dev/null || {
  echo "Vault certificate does not contain private IP SAN $PRIVATE_IP" >&2
  exit 65
}
for dns_name in ${VAULT_TLS_DNS_NAMES:-}; do
  openssl x509 -in "$ACTIVE_CERT" -noout -checkhost "$dns_name" >/dev/null || {
    echo "Vault certificate does not contain DNS SAN $dns_name" >&2
    exit 65
  }
done

# Idempotent path: validate the existing persistent copy and never overwrite a
# different CA, certificate, or key. Certificate rotation is a separate procedure.
if [ -e "$PERSISTENT_DIR" ]; then
  [ -d "$PERSISTENT_DIR" ] || { echo "$PERSISTENT_DIR is not a directory" >&2; exit 73; }
  for tls_file in ca.crt vault.crt vault.key; do
    [ -f "$PERSISTENT_DIR/$tls_file" ] || { echo "incomplete persistent TLS directory" >&2; exit 73; }
    cmp -s "$ACTIVE_DIR/$tls_file" "$PERSISTENT_DIR/$tls_file" || {
      echo "refusing to overwrite differing $PERSISTENT_DIR/$tls_file" >&2
      exit 73
    }
  done
  [ "$(stat -c %a:%U:%G "$PERSISTENT_DIR")" = 750:root:vault ]
  [ "$(stat -c %a:%U:%G "$PERSISTENT_DIR/ca.crt")" = 644:root:vault ]
  [ "$(stat -c %a:%U:%G "$PERSISTENT_DIR/vault.crt")" = 644:root:vault ]
  [ "$(stat -c %a:%U:%G "$PERSISTENT_DIR/vault.key")" = 640:root:vault ]
  echo "Persistent TLS copy already matches the active listener; no changes made."
  exit 0
fi

STAGING=$(mktemp -d "$DATA_MOUNT/.tls.staging.XXXXXXXX")
cleanup() {
  if [ -d "$STAGING" ]; then
    find "$STAGING" -type f -exec shred -u {} + 2>/dev/null || true
    rmdir "$STAGING" 2>/dev/null || true
  fi
}
trap cleanup EXIT HUP INT TERM

chown root:vault "$STAGING"
chmod 750 "$STAGING"
install -o root -g vault -m 0644 "$ACTIVE_CA" "$STAGING/ca.crt"
install -o root -g vault -m 0644 "$ACTIVE_CERT" "$STAGING/vault.crt"
install -o root -g vault -m 0640 "$ACTIVE_KEY" "$STAGING/vault.key"

# Validate staged contents and permissions before the atomic directory rename.
cmp -s "$ACTIVE_CA" "$STAGING/ca.crt"
cmp -s "$ACTIVE_CERT" "$STAGING/vault.crt"
cmp -s "$ACTIVE_KEY" "$STAGING/vault.key"
[ "$(stat -c %a:%U:%G "$STAGING")" = 750:root:vault ]
[ "$(stat -c %a:%U:%G "$STAGING/ca.crt")" = 644:root:vault ]
[ "$(stat -c %a:%U:%G "$STAGING/vault.crt")" = 644:root:vault ]
[ "$(stat -c %a:%U:%G "$STAGING/vault.key")" = 640:root:vault ]

mv "$STAGING" "$PERSISTENT_DIR"
trap - EXIT HUP INT TERM
echo "TLS material persisted to $PERSISTENT_DIR; active files and Vault service were not changed."
