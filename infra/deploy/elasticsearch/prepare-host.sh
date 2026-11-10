#!/bin/bash
# Prepare the already-mounted Elasticsearch volume without touching existing index files.
set -euo pipefail
umask 077

expected_instance=i-08553843a9e9bf9a3
expected_serial=vol0d9cf11db2f766006
expected_uuid=da5a0d1b-f716-4fce-bacc-1a3e92220f24
expected_ip=10.42.1.50
mountpoint=/srv/elasticsearch
repo_root=/opt/platform-engineering-lab
source_dir=$repo_root/infra/deploy/elasticsearch/config

fail() {
  echo "[elasticsearch-prepare] ERROR: $*" >&2
  exit 1
}

password_tmp=
tls_tmp=

cleanup_temporaries() {
  [[ -z $password_tmp ]] || rm -f -- "$password_tmp"
  [[ -z $tls_tmp ]] || rm -rf -- "$tls_tmp"
}

directory_is_empty() {
  [[ -z $(find "$1" -mindepth 1 -maxdepth 1 -print -quit) ]]
}

prepare_password() {
  local data_dir=$1 password_file=$2
  if [[ -e $password_file ]]; then
    [[ -f $password_file && ! -L $password_file && -s $password_file ]] || fail "Existing password path is unsafe or empty; it was not changed."
  else
    directory_is_empty "$data_dir" || fail "Elasticsearch data exists but the administrator password file is missing. No replacement was generated. Follow 'Administrator password recovery' in infra/deploy/elasticsearch/README.md."
    password_tmp=$(mktemp "$(dirname "$password_file")/.elastic-password.XXXXXX")
    openssl rand -base64 48 >"$password_tmp"
    [[ -s $password_tmp ]] || fail "Password generation produced an empty file."
    chown root:root "$password_tmp"
    chmod 0600 "$password_tmp"
    ln -- "$password_tmp" "$password_file" || fail "Password destination appeared during generation; no existing credential was overwritten."
    rm -f -- "$password_tmp"
    password_tmp=
  fi
  chown root:root "$password_file"
  chmod 0600 "$password_file"
}

validate_tls_bundle() {
  local ca_key=$1 ca_cert=$2 server_key=$3 server_cert=$4 certificate_ip=$5
  for file in "$ca_key" "$ca_cert" "$server_key" "$server_cert"; do
    [[ -f $file && ! -L $file ]] || fail "TLS bundle entry $file is not a regular file."
  done
  openssl verify -CAfile "$ca_cert" "$server_cert" >/dev/null || fail "Server certificate does not verify against the private CA."
  openssl x509 -checkend 2592000 -noout -in "$server_cert" >/dev/null || fail "Server certificate expires within 30 days."
  openssl x509 -in "$server_cert" -noout -ext subjectAltName | grep -Fq "IP Address:$certificate_ip" || fail "Server certificate lacks the private-IP SAN."
  local cert_key_hash private_key_hash
  cert_key_hash=$(openssl x509 -in "$server_cert" -pubkey -noout | openssl pkey -pubin -outform DER 2>/dev/null | sha256sum | awk '{print $1}')
  private_key_hash=$(openssl pkey -in "$server_key" -pubout -outform DER 2>/dev/null | sha256sum | awk '{print $1}')
  [[ $cert_key_hash == "$private_key_hash" ]] || fail "Server certificate and private key do not match."
  openssl pkey -in "$ca_key" -noout >/dev/null 2>&1 || fail "CA private key is unreadable."
}

prepare_tls() {
  local cert_dir=$1 certificate_ip=$2 data_dir=$3
  local ca_key=$cert_dir/ca.key
  local ca_cert=$cert_dir/ca.crt
  local server_key=$cert_dir/elasticsearch.key
  local server_cert=$cert_dir/elasticsearch.crt
  local cert_count=0 file
  for file in "$ca_key" "$ca_cert" "$server_key" "$server_cert"; do
    [[ ! -e $file ]] || ((cert_count += 1))
  done
  if [[ $cert_count -ne 0 && $cert_count -ne 4 ]]; then
    fail "TLS state is incomplete ($cert_count of 4 files). Nothing was deleted or overwritten. Follow 'Partial TLS initialization recovery' in infra/deploy/elasticsearch/README.md."
  fi

  if [[ $cert_count -eq 0 ]]; then
    directory_is_empty "$data_dir" || fail "Elasticsearch data exists but the complete TLS identity is missing. No replacement CA was generated. Follow 'Complete TLS loss recovery' in infra/deploy/elasticsearch/README.md."
    tls_tmp=$(mktemp -d "$(dirname "$cert_dir")/.tls-setup.XXXXXX")
    openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:3072 -out "$tls_tmp/ca.key"
    openssl req -x509 -new -sha256 -days 3650 \
      -key "$tls_tmp/ca.key" -out "$tls_tmp/ca.crt" \
      -subj '/CN=platform-engineering-lab Elasticsearch CA' \
      -addext 'basicConstraints=critical,CA:TRUE' \
      -addext 'keyUsage=critical,keyCertSign,cRLSign'
    openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:3072 -out "$tls_tmp/elasticsearch.key"
    openssl req -new -sha256 -key "$tls_tmp/elasticsearch.key" \
      -out "$tls_tmp/elasticsearch.csr" -subj '/CN=elasticsearch'
    cat >"$tls_tmp/server.ext" <<EOF
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=DNS:elasticsearch,DNS:localhost,IP:127.0.0.1,IP:$certificate_ip
EOF
    openssl x509 -req -sha256 -days 397 \
      -in "$tls_tmp/elasticsearch.csr" \
      -CA "$tls_tmp/ca.crt" -CAkey "$tls_tmp/ca.key" -CAcreateserial \
      -extfile "$tls_tmp/server.ext" -out "$tls_tmp/elasticsearch.crt"

    # Validate the complete staged bundle before any final path is published.
    validate_tls_bundle "$tls_tmp/ca.key" "$tls_tmp/ca.crt" \
      "$tls_tmp/elasticsearch.key" "$tls_tmp/elasticsearch.crt" "$certificate_ip"
    chown root:root "$tls_tmp/ca.key"
    chmod 0600 "$tls_tmp/ca.key"
    chown root:0 "$tls_tmp/ca.crt" "$tls_tmp/elasticsearch.key" "$tls_tmp/elasticsearch.crt"
    chmod 0640 "$tls_tmp/ca.crt" "$tls_tmp/elasticsearch.key" "$tls_tmp/elasticsearch.crt"

    # Hard links publish without overwriting an existing destination. An
    # interruption can leave a fail-closed partial set; the runbook documents
    # manual inspection and recovery, and this script never removes it.
    ln -- "$tls_tmp/ca.key" "$ca_key" || fail "TLS publication stopped without overwriting $ca_key. Follow the partial TLS recovery procedure."
    ln -- "$tls_tmp/ca.crt" "$ca_cert" || fail "TLS publication is partial. Follow the partial TLS recovery procedure."
    ln -- "$tls_tmp/elasticsearch.key" "$server_key" || fail "TLS publication is partial. Follow the partial TLS recovery procedure."
    ln -- "$tls_tmp/elasticsearch.crt" "$server_cert" || fail "TLS publication is partial. Follow the partial TLS recovery procedure."
    rm -rf -- "$tls_tmp"
    tls_tmp=
  fi

  chown root:root "$ca_key"
  chmod 0600 "$ca_key"
  chown root:0 "$ca_cert" "$server_key" "$server_cert"
  chmod 0640 "$ca_cert" "$server_key" "$server_cert"
  validate_tls_bundle "$ca_key" "$ca_cert" "$server_key" "$server_cert" "$certificate_ip"
}

main() {
trap cleanup_temporaries EXIT

[[ $EUID -eq 0 ]] || fail "Run as root on the dedicated Elasticsearch host."
[[ -f /etc/platform-engineering-lab-elasticsearch ]] || fail "Elasticsearch bootstrap completion marker is absent."
[[ $(stat -c '%a:%U:%G' /etc/platform-engineering-lab-elasticsearch) == 600:root:root ]] || fail "Bootstrap marker permissions are unexpected."
[[ $(pwd -P) == "$repo_root" ]] || fail "Run from the reviewed checkout at $repo_root."
[[ -f $source_dir/elasticsearch.yml && -f $source_dir/heap.options ]] || fail "Reviewed configuration files are missing."

token=$(curl -fsS -X PUT -H 'X-aws-ec2-metadata-token-ttl-seconds: 60' http://169.254.169.254/latest/api/token) || fail "IMDSv2 token request failed."
instance_id=$(curl -fsS -H "X-aws-ec2-metadata-token: $token" http://169.254.169.254/latest/meta-data/instance-id) || fail "Instance identity lookup failed."
[[ $instance_id == "$expected_instance" ]] || fail "Host is $instance_id, expected $expected_instance."

device_link=/dev/disk/by-id/nvme-Amazon_Elastic_Block_Store_$expected_serial
device=$(readlink -e "$device_link") || fail "Expected EBS device link is absent."
[[ -b $device ]] || fail "$device is not a block device."
serial=$(lsblk -dn -o SERIAL "$device" | tr -d '[:space:]')
[[ $serial == "$expected_serial" ]] || fail "EBS serial is $serial, expected $expected_serial."
[[ $(blkid -p -s TYPE -o value "$device") == xfs ]] || fail "Expected XFS on $device."
[[ $(blkid -p -s UUID -o value "$device") == "$expected_uuid" ]] || fail "Filesystem UUID differs from the reviewed value."
mountpoint -q "$mountpoint" || fail "$mountpoint is not mounted."
[[ $(findmnt -nr -T "$mountpoint" -o UUID) == "$expected_uuid" ]] || fail "Mounted filesystem UUID differs from the reviewed value."
mount_source=$(findmnt -nr -T "$mountpoint" -o SOURCE)
[[ $(readlink -e "$mount_source") == "$device" ]] || fail "Mount source does not resolve to the reviewed EBS device."
grep -qw rw < <(findmnt -nr -T "$mountpoint" -o OPTIONS | tr ',' ' ') || fail "$mountpoint is not writable."

for directory in "$mountpoint" "$mountpoint/data" "$mountpoint/config" "$mountpoint/certs"; do
  [[ -d $directory ]] || fail "Required directory $directory is absent."
done
[[ $(stat -c '%a:%U:%G' "$mountpoint") == 750:root:root ]] || fail "$mountpoint must be 0750 root:root."

# Elasticsearch's official image runs as UID 1000, GID 0. Never recurse into
# data: an empty first-run directory may change owner; non-empty data must
# already have the reviewed top-level ownership or an operator must inspect it.
if ! directory_is_empty "$mountpoint/data"; then
  [[ $(stat -c '%u:%g' "$mountpoint/data") == 1000:0 ]] || fail "Non-empty data directory is not owned by 1000:0; refusing any ownership change."
  unexpected_owner=$(find "$mountpoint/data" -xdev \( ! -uid 1000 -o ! -gid 0 \) -print -quit)
  [[ -z $unexpected_owner ]] || fail "Existing data entry $unexpected_owner is not owned by 1000:0; refusing any recursive ownership change."
else
  chown 1000:0 "$mountpoint/data"
fi
chmod 0750 "$mountpoint/data"
chown root:0 "$mountpoint/config" "$mountpoint/certs"
chmod 0750 "$mountpoint/config" "$mountpoint/certs"

install_reviewed_config() {
  local source=$1 destination=$2
  if [[ -e $destination ]]; then
    [[ -f $destination && ! -L $destination ]] || fail "$destination is not a regular file."
    cmp -s "$source" "$destination" || fail "$destination differs from the reviewed repository file; inspect it before replacement."
  else
    install -o root -g 0 -m 0640 "$source" "$destination"
  fi
  chown root:0 "$destination"
  chmod 0640 "$destination"
}

install_reviewed_config "$source_dir/elasticsearch.yml" "$mountpoint/config/elasticsearch.yml"
install_reviewed_config "$source_dir/heap.options" "$mountpoint/config/heap.options"

prepare_password "$mountpoint/data" "$mountpoint/config/elastic-password"
prepare_tls "$mountpoint/certs" "$expected_ip" "$mountpoint/data"

echo "Elasticsearch host preparation passed. Existing index contents were not traversed or modified."
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  main "$@"
fi
