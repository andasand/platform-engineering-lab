#!/bin/bash
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
compose_file=$repo_root/infra/deploy/elasticsearch/compose.yaml
first_run_file=$repo_root/infra/deploy/elasticsearch/compose.first-run.yaml
prepare_script=$repo_root/infra/deploy/elasticsearch/prepare-host.sh
expected_image='docker.elastic.co/elasticsearch/elasticsearch:8.19.24@sha256:7a3639ce96811cdc2cf7449c32a0ff7a2784d02642c30123135ff5bde7345e2c'
test_dir=$(mktemp -d)
trap 'rm -rf "$test_dir"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

docker compose -f "$compose_file" config --format json >"$test_dir/config.json"
docker compose -f "$compose_file" -f "$first_run_file" config --format json >"$test_dir/first-run-config.json"
python3 - "$test_dir/config.json" "$expected_image" <<'PY'
import json
import sys

path, expected_image = sys.argv[1:]
with open(path, encoding="utf-8") as source:
    config = json.load(source)

assert config["name"] == "platform-engineering-lab-elasticsearch"
assert set(config["services"]) == {"elasticsearch"}
service = config["services"]["elasticsearch"]
assert service["image"] == expected_image
assert service["platform"] == "linux/amd64"
assert service["user"] == "1000:0"
assert not service.get("init", False)
assert service["restart"] == "unless-stopped"
assert int(service["mem_limit"]) == 3221225472
assert int(service["mem_reservation"]) == 2147483648
assert service["cpus"] == 1.5
assert service["pids_limit"] == 2048
assert not service.get("read_only", False)
assert service["security_opt"] == ["no-new-privileges:true"]
assert service["cap_drop"] == ["ALL"]
assert service["cap_add"] == ["IPC_LOCK"]
assert service["ulimits"]["memlock"] == {"soft": -1, "hard": -1}
assert service["ulimits"]["nofile"] == {"soft": 65535, "hard": 65535}
assert service["ulimits"]["nproc"] == {"soft": 4096, "hard": 4096}
assert service["logging"]["driver"] == "json-file"
assert service["logging"]["options"] == {"max-file": "3", "max-size": "10m"}

ports = service["ports"]
assert ports == [{"name": "https", "mode": "ingress", "host_ip": "10.42.1.50", "target": 9200, "published": "443", "protocol": "tcp"}]
assert not config["networks"]["elasticsearch"].get("internal", False)
assert "ELASTIC_PASSWORD_FILE" not in service.get("environment", {})
assert "ELASTIC_PASSWORD" not in service.get("environment", {})
assert "secrets" not in service
assert "secrets" not in config
healthcheck = service["healthcheck"]["test"][-1]
assert "--cacert" in healthcheck and "401" in healthcheck
assert "elastic_password" not in healthcheck and "--config" not in healthcheck

mounts = {mount["target"]: mount for mount in service["volumes"]}
assert mounts["/usr/share/elasticsearch/data"]["source"] == "/srv/elasticsearch/data"
assert not mounts["/usr/share/elasticsearch/data"].get("read_only", False)
for target in (
    "/usr/share/elasticsearch/config/elasticsearch.yml",
    "/usr/share/elasticsearch/config/jvm.options.d/heap.options",
    "/usr/share/elasticsearch/config/certs/ca.crt",
    "/usr/share/elasticsearch/config/certs/elasticsearch.crt",
    "/usr/share/elasticsearch/config/certs/elasticsearch.key",
):
    assert mounts[target]["read_only"] is True
PY

python3 - "$test_dir/first-run-config.json" "$expected_image" <<'PY'
import json
import sys

path, expected_image = sys.argv[1:]
with open(path, encoding="utf-8") as source:
    config = json.load(source)
service = config["services"]["elasticsearch"]
assert service["image"] == expected_image
assert service["environment"] == {"ELASTIC_PASSWORD_FILE": "/run/secrets/elastic_password"}
assert service["secrets"] == [
    {"source": "elastic_password", "target": "/run/secrets/elastic_password"}
]
assert config["secrets"]["elastic_password"]["file"] == "/run/platform-lab-elasticsearch/elastic-password"
assert set(config["services"]) == {"elasticsearch"}
PY

grep -Fx -- '-Xms1536m' "$repo_root/infra/deploy/elasticsearch/config/heap.options" >/dev/null
grep -Fx -- '-Xmx1536m' "$repo_root/infra/deploy/elasticsearch/config/heap.options" >/dev/null
grep -F 'discovery.type: single-node' "$repo_root/infra/deploy/elasticsearch/config/elasticsearch.yml" >/dev/null
grep -F 'xpack.security.enabled: true' "$repo_root/infra/deploy/elasticsearch/config/elasticsearch.yml" >/dev/null
grep -F 'xpack.security.http.ssl.enabled: true' "$repo_root/infra/deploy/elasticsearch/config/elasticsearch.yml" >/dev/null
grep -F 'transport.host: 127.0.0.1' "$repo_root/infra/deploy/elasticsearch/config/elasticsearch.yml" >/dev/null

grep -F 'expected_uuid=da5a0d1b-f716-4fce-bacc-1a3e92220f24' "$prepare_script" >/dev/null
grep -F 'expected_serial=vol0d9cf11db2f766006' "$prepare_script" >/dev/null
grep -F 'Non-empty data directory is not owned by 1000:0' "$prepare_script" >/dev/null
if grep -E 'chown[[:space:]]+(-[^[:space:]]*[Rr][^[:space:]]*[[:space:]]+)*.*(/srv/elasticsearch|\$mountpoint)' "$prepare_script" | grep -E '(^|[[:space:]])-[^[:space:]]*[Rr]' >/dev/null; then
  fail "prepare-host contains a recursive ownership change"
fi
if grep -E '(^|[^[:alnum:]_.-])(mkfs|wipefs|fdisk|sfdisk|parted)([^[:alnum:]_.-]|$)' "$prepare_script" >/dev/null; then
  fail "prepare-host contains a forbidden filesystem or partitioning command"
fi
if grep -ER '(^|[^[:alnum:]_.-])(mkfs|wipefs|fdisk|sfdisk|parted)([^[:alnum:]_.-]|$)' \
  "$repo_root/infra/deploy/elasticsearch" --include='*.sh' >/dev/null; then
  fail "Elasticsearch deployment scripts contain a forbidden filesystem or partitioning command"
fi
grep -F 'com.docker.compose.service=elasticsearch' \
  "$repo_root/infra/terraform/aws/templates/lab-lifecycle.sh" >/dev/null

# Exercise the actual password and partial-TLS functions in an isolated tree.
mock_dir=$test_dir/mocks
mkdir -p "$mock_dir"
cat >"$mock_dir/chown" <<'MOCK'
#!/bin/bash
exit 0
MOCK
cat >"$mock_dir/openssl" <<'MOCK'
#!/bin/bash
if [[ ${1:-} == rand ]]; then
  printf '%s\n' test-only-administrator-password
  [[ ${MOCK_OPENSSL_FAIL:-false} != true ]]
  exit
fi
exec /usr/bin/openssl "$@"
MOCK
chmod 0700 "$mock_dir"/*

run_password_case() {
  local name=$1 data_state=$2 password_state=$3 expected_status=$4
  local case_dir=$test_dir/$name
  mkdir -p "$case_dir/data" "$case_dir/config"
  [[ $data_state != nonempty ]] || printf 'preserve me\n' >"$case_dir/data/existing-data"
  [[ $password_state != existing ]] || printf 'existing-credential\n' >"$case_dir/config/elastic-password"
  set +e
  PATH="$mock_dir:$PATH" bash -c '
    source "$1"
    trap cleanup_temporaries EXIT
    prepare_password "$2/data" "$2/config/elastic-password"
  ' bash "$prepare_script" "$case_dir" >"$case_dir/out" 2>"$case_dir/err"
  status=$?
  set -e
  if [[ $expected_status == success && $status -ne 0 ]]; then
    fail "$name returned $status: $(<"$case_dir/err")"
  fi
  if [[ $expected_status == failure && $status -eq 0 ]]; then
    fail "$name unexpectedly succeeded"
  fi
}

run_password_case empty_first_run empty missing success
grep -Fx 'test-only-administrator-password' "$test_dir/empty_first_run/config/elastic-password" >/dev/null
[[ $(stat -c '%a' "$test_dir/empty_first_run/config/elastic-password") == 600 ]] || \
  fail "durable administrator password is not mode 0600"
if compgen -G "$test_dir/empty_first_run/config/.elastic-password.*" >/dev/null; then
  fail "temporary password file remained after successful generation"
fi

run_password_case initialized_missing_password nonempty missing failure
grep -F 'No replacement was generated' "$test_dir/initialized_missing_password/err" >/dev/null
[[ ! -e $test_dir/initialized_missing_password/config/elastic-password ]] || fail "replacement password was generated for existing data"
grep -Fx 'preserve me' "$test_dir/initialized_missing_password/data/existing-data" >/dev/null

run_password_case existing_password_preserved nonempty existing success
grep -Fx 'existing-credential' "$test_dir/existing_password_preserved/config/elastic-password" >/dev/null
[[ $(stat -c '%a' "$test_dir/existing_password_preserved/config/elastic-password") == 600 ]] || \
  fail "existing administrator password was not secured as mode 0600"
grep -Fx 'preserve me' "$test_dir/existing_password_preserved/data/existing-data" >/dev/null

failure_dir=$test_dir/password_generation_failure
mkdir -p "$failure_dir/data" "$failure_dir/config"
set +e
PATH="$mock_dir:$PATH" MOCK_OPENSSL_FAIL=true bash -c '
  source "$1"
  trap cleanup_temporaries EXIT
  prepare_password "$2/data" "$2/config/elastic-password"
' bash "$prepare_script" "$failure_dir" >"$failure_dir/out" 2>"$failure_dir/err"
failure_status=$?
set -e
[[ $failure_status -ne 0 ]] || fail "simulated password generation failure unexpectedly succeeded"
[[ ! -e $failure_dir/config/elastic-password ]] || fail "failed password generation published a credential"
if compgen -G "$failure_dir/config/.elastic-password.*" >/dev/null; then
  fail "temporary password file remained after failed generation"
fi

partial_dir=$test_dir/partial_tls
mkdir -p "$partial_dir/certs" "$partial_dir/data"
printf 'preserve partial key\n' >"$partial_dir/certs/ca.key"
set +e
bash -c 'source "$1"; prepare_tls "$2/certs" 10.42.1.50 "$2/data"' \
  bash "$prepare_script" "$partial_dir" >"$partial_dir/out" 2>"$partial_dir/err"
partial_status=$?
set -e
[[ $partial_status -ne 0 ]] || fail "partial TLS state unexpectedly succeeded"
grep -F 'TLS state is incomplete' "$partial_dir/err" >/dev/null
grep -Fx 'preserve partial key' "$partial_dir/certs/ca.key" >/dev/null

missing_tls_dir=$test_dir/missing_tls_existing_data
mkdir -p "$missing_tls_dir/certs" "$missing_tls_dir/data"
printf 'preserve index data\n' >"$missing_tls_dir/data/existing-data"
set +e
bash -c 'source "$1"; prepare_tls "$2/certs" 10.42.1.50 "$2/data"' \
  bash "$prepare_script" "$missing_tls_dir" >"$missing_tls_dir/out" 2>"$missing_tls_dir/err"
missing_tls_status=$?
set -e
[[ $missing_tls_status -ne 0 ]] || fail "missing TLS identity with existing data unexpectedly generated a new CA"
grep -F 'complete TLS identity is missing' "$missing_tls_dir/err" >/dev/null
grep -Fx 'preserve index data' "$missing_tls_dir/data/existing-data" >/dev/null
[[ -z $(find "$missing_tls_dir/certs" -mindepth 1 -maxdepth 1 -print -quit) ]] || fail "missing TLS recovery created replacement identity files"

grep -F 'header = "Authorization: Basic %s"' \
  "$repo_root/infra/deploy/elasticsearch/verify.sh" >/dev/null
if grep -F 'user = "elastic:%s"' "$repo_root/infra/deploy/elasticsearch/verify.sh" >/dev/null; then
  fail "verification embeds the raw administrator password in curl configuration"
fi

deploy_script=$repo_root/infra/deploy/elasticsearch/deploy.sh
grep -F 'chown root:root "$password_file"' "$prepare_script" >/dev/null
grep -F 'first_run_secret_dir=/run/platform-lab-elasticsearch' "$deploy_script" >/dev/null
grep -F 'install -o 1000 -g 0 -m 0600' "$deploy_script" >/dev/null
grep -F 'trap cleanup_first_run_secret EXIT' "$deploy_script" >/dev/null
grep -F 'initialization_marker=/srv/elasticsearch/config/initialization-complete' "$deploy_script" >/dev/null
grep -F 'initialization-complete marker is missing' "$deploy_script" >/dev/null
grep -F "printf 'version=1" "$deploy_script" >/dev/null

if grep -ER 'rm .*(/srv/elasticsearch/data|\$mountpoint/data)' \
  "$repo_root/infra/deploy/elasticsearch" --include='*.sh' >/dev/null; then
  fail "deployment scripts delete existing Elasticsearch data"
fi

runbook=$repo_root/infra/deploy/elasticsearch/README.md
for requirement in \
  'Secure deployment-artifact transfer' \
  'SHA-256' \
  'Administrator password backup and recovery' \
  'Partial TLS initialization recovery' \
  'Complete TLS loss recovery' \
  'First-run deployment' \
  'Transition to steady state' \
  'persistent-data verification' \
  'Rollback' \
  'in-place Elasticsearch' \
  'Four-hour shutdown protection'; do
  grep -F "$requirement" "$runbook" >/dev/null || fail "runbook lacks $requirement"
done

echo 'PASS: dedicated Elasticsearch Compose is pinned, private, TLS/authenticated, persistent, resource-bounded, non-root, and guarded against unsafe data ownership changes.'
