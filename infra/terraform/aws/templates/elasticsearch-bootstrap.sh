#!/bin/bash
set -euo pipefail
umask 027

# Infrastructure bootstrap only. It contains no credentials, TLS material,
# Elasticsearch image, Compose project, or container-start command.
dnf install -y docker xfsprogs
systemctl enable --now docker amazon-ssm-agent

# The deployment and lifecycle scripts require the Compose v2 CLI plugin.
# Pin and verify the same reviewed binary used by the application host.
install -d -m 0755 /usr/local/lib/docker/cli-plugins
compose_version=v5.1.1
compose_asset=docker-compose-linux-x86_64
compose_work_dir=$(mktemp -d)
trap 'rm -rf "$compose_work_dir"' EXIT
curl --fail --location --retry 5 \
  "https://github.com/docker/compose/releases/download/$compose_version/$compose_asset" \
  -o "$compose_work_dir/$compose_asset"
printf '%s  %s\n' \
  2ac954c9d506b912a12477d72f01601dc72ec918c429c7bae48fd707bdf0f3e5 \
  "$compose_work_dir/$compose_asset" | sha256sum --check --strict
install -m 0755 "$compose_work_dir/$compose_asset" \
  /usr/local/lib/docker/cli-plugins/docker-compose
docker compose version

cat > /etc/sysctl.d/90-elasticsearch.conf <<'SYSCTL'
vm.max_map_count=1048576
vm.swappiness=1
SYSCTL
sysctl --system
swapoff -a
sed -ri '/[[:space:]]swap[[:space:]]/s/^/#/' /etc/fstab

install -d -m 0755 /etc/docker
cat > /etc/docker/daemon.json <<'JSON'
{"log-driver":"json-file","log-opts":{"max-size":"10m","max-file":"3"}}
JSON
systemctl restart docker

install -d -m 0750 /srv/elasticsearch

cat > /usr/local/sbin/mount-elasticsearch-data <<'SCRIPT'
#!/bin/bash
set -euo pipefail
device=/dev/disk/by-id/nvme-Amazon_Elastic_Block_Store_${data_volume_id}
expected_volume_serial=${data_volume_id}
mountpoint=$${ELASTICSEARCH_DATA_MOUNTPOINT:-/srv/elasticsearch}
fstab=$${ELASTICSEARCH_DATA_FSTAB:-/etc/fstab}

fail() {
  echo "[elasticsearch-data] ERROR: $*" >&2
  exit 1
}

resolved_device=
device_ready=false
for attempt in $(seq 1 120); do
  resolved_device=$(readlink -e "$device" 2>/dev/null || true)
  if [[ -n "$resolved_device" ]] && [[ $(lsblk -dn -o TYPE "$resolved_device" 2>/dev/null || true) == disk ]]; then
    device_ready=true
    break
  fi
  sleep 5
done
[[ "$device_ready" == true ]] || fail "EBS volume ${data_volume_id} did not appear as a whole block device at $device within 600 seconds; refusing to initialize or mount it."

volume_serial=$(lsblk -dn -o SERIAL "$resolved_device" 2>/dev/null || true)
volume_serial=$${volume_serial//[[:space:]]/}
[[ "$volume_serial" == "$expected_volume_serial" ]] || fail "Resolved device $resolved_device has serial '$${volume_serial:-missing}', expected $expected_volume_serial; refusing the wrong or ambiguous device."

if ! device_layout=$(lsblk -nr -o TYPE "$resolved_device" 2>/dev/null); then
  fail "Could not inspect the block layout on $resolved_device; refusing to mount or modify it."
fi

disk_count=0
while IFS= read -r device_type; do
  case "$device_type" in
    disk) ((disk_count += 1)) ;;
    part) fail "EBS volume ${data_volume_id} contains a partition table; manual inspection and an explicit mount target are required." ;;
    '') fail "EBS volume ${data_volume_id} returned an empty block-layout entry; refusing an ambiguous device." ;;
    *) fail "EBS volume ${data_volume_id} contains unsupported block type '$device_type'; manual inspection is required." ;;
  esac
done <<<"$device_layout"
(( disk_count == 1 )) || fail "EBS volume ${data_volume_id} did not resolve to exactly one whole disk; refusing an ambiguous device."

if ! filesystem_type=$(blkid -p -s TYPE -o value "$resolved_device" 2>/dev/null); then
  fail "No readable filesystem was detected on EBS volume ${data_volume_id}; it may be blank, damaged, unsupported, or ambiguous. Automatic formatting is prohibited."
fi
[[ "$filesystem_type" == xfs ]] || fail "EBS volume ${data_volume_id} contains unsupported filesystem '$filesystem_type'; only an existing XFS filesystem is accepted."

if ! uuid=$(blkid -p -s UUID -o value "$resolved_device" 2>/dev/null) || [[ -z "$uuid" ]] || [[ "$uuid" =~ [[:space:]] ]]; then
  fail "Existing XFS filesystem on EBS volume ${data_volume_id} has no single readable UUID; refusing to mount it."
fi

if ! grep -q "^UUID=$uuid[[:space:]]" "$fstab"; then
  printf 'UUID=%s %s xfs defaults,nofail 0 2\n' "$uuid" "$mountpoint" >> "$fstab"
fi

mountpoint -q "$mountpoint" || mount "$mountpoint"
install -d -m 0750 "$mountpoint/data" "$mountpoint/config" "$mountpoint/certs"
SCRIPT
chmod 0750 /usr/local/sbin/mount-elasticsearch-data

cat > /etc/systemd/system/elasticsearch-data-volume.service <<'UNIT'
[Unit]
Description=Mount persistent Elasticsearch EBS data volume
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/mount-elasticsearch-data
RemainAfterExit=yes
Restart=on-failure
RestartSec=10

[Install]
WantedBy=multi-user.target
UNIT

systemctl daemon-reload
systemctl enable --now elasticsearch-data-volume.service

touch /etc/platform-engineering-lab-elasticsearch
chmod 0600 /etc/platform-engineering-lab-elasticsearch
echo 'Elasticsearch host bootstrap complete; no Elasticsearch container has been deployed.'
