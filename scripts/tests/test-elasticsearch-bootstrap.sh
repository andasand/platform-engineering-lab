#!/bin/bash
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
bootstrap=$repo_root/infra/terraform/aws/templates/elasticsearch-bootstrap.sh
test_dir=$(mktemp -d)
trap 'rm -rf "$test_dir"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

assert_contains() {
  grep -F -- "$2" "$1" >/dev/null || fail "expected '$2' in $1"
}

if grep -E '(^|[^[:alnum:]_.-])mkfs([.]xfs)?([^[:alnum:]_.-]|$)' "$bootstrap" >/dev/null; then
  fail "bootstrap contains a forbidden filesystem-formatting command"
fi

assert_contains "$bootstrap" 'compose_version=v5.1.1'
assert_contains "$bootstrap" '2ac954c9d506b912a12477d72f01601dc72ec918c429c7bae48fd707bdf0f3e5'
assert_contains "$bootstrap" 'sha256sum --check --strict'
assert_contains "$bootstrap" '/usr/local/lib/docker/cli-plugins/docker-compose'
assert_contains "$bootstrap" 'docker compose version'

helper=$test_dir/mount-elasticsearch-data
awk '
  /^cat > \/usr\/local\/sbin\/mount-elasticsearch-data <<.SCRIPT.$/ { capture=1; next }
  capture && /^SCRIPT$/ { exit }
  capture { print }
' "$bootstrap" | sed -e 's/${data_volume_id}/vol0d9cf11db2f766006/g' -e 's/$${/${/g' >"$helper"
chmod 0700 "$helper"

mock_dir=$test_dir/mocks
mkdir -p "$mock_dir"

cat >"$mock_dir/readlink" <<'MOCK'
#!/bin/bash
[[ ${1:-} == -e ]] || exit 64
printf '%s\n' /dev/nvme1n1
MOCK

cat >"$mock_dir/lsblk" <<'MOCK'
#!/bin/bash
case "$*" in
  '-dn -o TYPE /dev/nvme1n1') printf '%s\n' disk ;;
  '-dn -o SERIAL /dev/nvme1n1') printf '%s\n' vol0d9cf11db2f766006 ;;
  '-nr -o TYPE /dev/nvme1n1')
    if [[ ${MOCK_VOLUME_LAYOUT:-disk} == partitioned ]]; then
      printf '%s\n' disk part
    else
      printf '%s\n' disk
    fi
    ;;
  *) echo "unexpected lsblk arguments: $*" >&2; exit 64 ;;
esac
MOCK

cat >"$mock_dir/blkid" <<'MOCK'
#!/bin/bash
if [[ ${MOCK_BLKID_MODE:-xfs} == error ]]; then
  echo 'simulated blkid I/O error' >&2
  exit 4
fi
if [[ ${MOCK_BLKID_MODE:-xfs} == blank ]]; then
  exit 2
fi
case "$*" in
  '-p -s TYPE -o value /dev/nvme1n1')
    [[ ${MOCK_BLKID_MODE:-xfs} == unsupported ]] && printf '%s\n' ext4 || printf '%s\n' xfs
    ;;
  '-p -s UUID -o value /dev/nvme1n1') printf '%s\n' 11111111-2222-3333-4444-555555555555 ;;
  *) echo "unexpected blkid arguments: $*" >&2; exit 64 ;;
esac
MOCK

cat >"$mock_dir/mountpoint" <<'MOCK'
#!/bin/bash
exit 1
MOCK

cat >"$mock_dir/mount" <<'MOCK'
#!/bin/bash
printf 'mount %s\n' "$*" >>"$MOCK_COMMAND_LOG"
MOCK

cat >"$mock_dir/install" <<'MOCK'
#!/bin/bash
printf 'install %s\n' "$*" >>"$MOCK_COMMAND_LOG"
MOCK

cat >"$mock_dir/mkfs.xfs" <<'MOCK'
#!/bin/bash
echo 'FORBIDDEN: mkfs.xfs executed' >>"$MOCK_COMMAND_LOG"
exit 99
MOCK

chmod 0700 "$mock_dir"/*

run_case() {
  local name=$1 expected_status=$2 mode=$3 layout=$4
  local case_dir=$test_dir/$name
  mkdir -p "$case_dir/mount"
  : >"$case_dir/fstab"
  : >"$case_dir/commands.log"
  set +e
  PATH="$mock_dir:$PATH" \
    MOCK_BLKID_MODE="$mode" \
    MOCK_VOLUME_LAYOUT="$layout" \
    MOCK_COMMAND_LOG="$case_dir/commands.log" \
    ELASTICSEARCH_DATA_MOUNTPOINT="$case_dir/mount" \
    ELASTICSEARCH_DATA_FSTAB="$case_dir/fstab" \
    "$helper" >"$case_dir/out" 2>"$case_dir/err"
  status=$?
  set -e
  if [[ $expected_status == success && $status -ne 0 ]]; then
    fail "$name returned $status: $(<"$case_dir/err")"
  fi
  if [[ $expected_status == failure && $status -eq 0 ]]; then
    fail "$name unexpectedly succeeded"
  fi
  if grep -F 'FORBIDDEN: mkfs.xfs executed' "$case_dir/commands.log" >/dev/null; then
    fail "$name executed mkfs.xfs"
  fi
}

run_case existing_xfs success xfs disk
assert_contains "$test_dir/existing_xfs/fstab" 'UUID=11111111-2222-3333-4444-555555555555'
assert_contains "$test_dir/existing_xfs/commands.log" 'mount '

run_case blank_volume failure blank disk
assert_contains "$test_dir/blank_volume/err" 'Automatic formatting is prohibited'

run_case unsupported_filesystem failure unsupported disk
assert_contains "$test_dir/unsupported_filesystem/err" "unsupported filesystem 'ext4'"

run_case partitioned_volume failure xfs partitioned
assert_contains "$test_dir/partitioned_volume/err" 'contains a partition table'

run_case blkid_error failure error disk
assert_contains "$test_dir/blkid_error/err" 'Automatic formatting is prohibited'

echo 'PASS: existing XFS accepted; blank, unsupported, partitioned, and blkid-error volumes rejected; no formatting executed'
