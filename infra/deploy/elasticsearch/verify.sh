#!/bin/bash
# Verify TLS, authentication, bind mounts, persistence, and optional restart recovery.
set -euo pipefail
umask 077

repo_root=/opt/platform-engineering-lab
compose_file=$repo_root/infra/deploy/elasticsearch/compose.yaml
mountpoint=/srv/elasticsearch
expected_uuid=da5a0d1b-f716-4fce-bacc-1a3e92220f24
expected_image='docker.elastic.co/elasticsearch/elasticsearch:8.19.24@sha256:7a3639ce96811cdc2cf7449c32a0ff7a2784d02642c30123135ff5bde7345e2c'
endpoint=https://10.42.1.50:443
restart_check=false
first_run=false
for argument in "$@"; do
  case "$argument" in
    --restart-check) restart_check=true ;;
    --first-run) first_run=true ;;
    *) echo 'Usage: verify.sh [--first-run | --restart-check]' >&2; exit 64 ;;
  esac
done
[[ $first_run != true || $restart_check != true ]] || { echo '--first-run and --restart-check are mutually exclusive.' >&2; exit 64; }

fail() {
  echo "[elasticsearch-verify] ERROR: $*" >&2
  exit 1
}

[[ $EUID -eq 0 ]] || fail "Run as root on the dedicated Elasticsearch host."
[[ $(pwd -P) == "$repo_root" ]] || fail "Run from $repo_root."
mountpoint -q "$mountpoint" || fail "$mountpoint is not mounted."
[[ $(findmnt -nr -T "$mountpoint" -o UUID) == "$expected_uuid" ]] || fail "Mounted UUID differs from the reviewed value."

container=$(docker compose -f "$compose_file" ps -q elasticsearch)
[[ -n $container ]] || fail "Elasticsearch container is absent."
[[ $(docker inspect -f '{{.State.Health.Status}}' "$container") == healthy ]] || fail "Elasticsearch container is not healthy."
[[ $(docker inspect -f '{{.Config.User}}' "$container") == 1000:0 ]] || fail "Container user is not 1000:0."
[[ $(docker inspect -f '{{.Config.Image}}' "$container") == "$expected_image" ]] || fail "Container image differs from the reviewed digest."
[[ $(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/usr/share/elasticsearch/data"}}{{.Source}}{{end}}{{end}}' "$container") == "$mountpoint/data" ]] || fail "Persistent data bind mount differs from the reviewed path."
secret_mount=$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/run/secrets/elastic_password"}}{{.Source}}{{end}}{{end}}' "$container")
password_environment=$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$container" | grep '^ELASTIC_PASSWORD_FILE=' || true)
if [[ $first_run == true ]]; then
  [[ -n $secret_mount && $password_environment == 'ELASTIC_PASSWORD_FILE=/run/secrets/elastic_password' ]] || fail "First-run container lacks the reviewed bootstrap secret."
else
  [[ -z $secret_mount && -z $password_environment ]] || fail "Administrator bootstrap secret is present in the steady-state container."
fi

auth_file=$(mktemp)
trap 'rm -f "$auth_file"' EXIT
password=$(<"$mountpoint/config/elastic-password")
authorization=$(printf 'elastic:%s' "$password" | base64 -w0)
printf 'header = "Authorization: Basic %s"\n' "$authorization" >"$auth_file"
unset password authorization
chmod 0600 "$auth_file"

api() {
  curl --fail --silent --show-error --config "$auth_file" \
    --cacert "$mountpoint/certs/ca.crt" "$@"
}

api "$endpoint/" >/dev/null
api "$endpoint/_cluster/health?wait_for_status=yellow&timeout=10s" >/dev/null
unauthenticated_status=$(curl --silent --output /dev/null --write-out '%{http_code}' \
  --cacert "$mountpoint/certs/ca.crt" "$endpoint/")
[[ $unauthenticated_status == 401 ]] || fail "Unauthenticated request returned HTTP $unauthenticated_status, expected 401."
openssl verify -CAfile "$mountpoint/certs/ca.crt" "$mountpoint/certs/elasticsearch.crt" >/dev/null
[[ -n $(find "$mountpoint/data" -mindepth 1 -maxdepth 1 -print -quit) ]] || fail "Persistent data directory is unexpectedly empty after startup."

if [[ $restart_check == true ]]; then
  probe_index=platform-lab-persistence-check-$(date -u +%Y%m%d%H%M%S)
  api -X PUT -H 'Content-Type: application/json' \
    "$endpoint/$probe_index/_doc/probe?refresh=wait_for" \
    --data '{"purpose":"restart-persistence-verification"}' >/dev/null
  docker compose -f "$compose_file" restart elasticsearch
  for attempt in $(seq 1 60); do
    [[ $(docker inspect -f '{{.State.Health.Status}}' "$container" 2>/dev/null || true) == healthy ]] && break
    sleep 5
  done
  [[ $(docker inspect -f '{{.State.Health.Status}}' "$container") == healthy ]] || fail "Container did not recover after restart."
  api "$endpoint/$probe_index/_doc/probe" | grep -Fq 'restart-persistence-verification' || fail "Probe document did not survive restart."
  api -X DELETE "$endpoint/$probe_index" >/dev/null
fi

docker compose -f "$compose_file" ps
echo "Elasticsearch TLS, authentication, health, and persistent bind-mount verification passed."
[[ $restart_check == false ]] || echo "Restart persistence verification passed and its temporary index was removed."
