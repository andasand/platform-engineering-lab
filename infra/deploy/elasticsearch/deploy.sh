#!/bin/bash
# Explicit operator entry point. This script is not called by Terraform or bootstrap.
set -euo pipefail

repo_root=/opt/platform-engineering-lab
compose_file=$repo_root/infra/deploy/elasticsearch/compose.yaml
first_run_file=$repo_root/infra/deploy/elasticsearch/compose.first-run.yaml
image='docker.elastic.co/elasticsearch/elasticsearch:8.19.24@sha256:7a3639ce96811cdc2cf7449c32a0ff7a2784d02642c30123135ff5bde7345e2c'
first_run_secret_dir=/run/platform-lab-elasticsearch
initialization_marker=/srv/elasticsearch/config/initialization-complete
marker_tmp=

cleanup_first_run_secret() {
  rm -f -- "$first_run_secret_dir/elastic-password"
  rmdir -- "$first_run_secret_dir" 2>/dev/null || true
  [[ -z $marker_tmp ]] || rm -f -- "$marker_tmp"
}
trap cleanup_first_run_secret EXIT

[[ $EUID -eq 0 ]] || { echo 'Run as root on the dedicated Elasticsearch host.' >&2; exit 1; }
[[ $(pwd -P) == "$repo_root" ]] || { echo "Run from $repo_root." >&2; exit 1; }

first_run=false
if [[ -e $initialization_marker ]]; then
  [[ -f $initialization_marker && ! -L $initialization_marker ]] || {
    echo "Initialization marker is unsafe; refusing deployment." >&2
    exit 1
  }
  grep -Fx 'version=1' "$initialization_marker" >/dev/null || {
    echo "Initialization marker is invalid; refusing deployment." >&2
    exit 1
  }
elif [[ -z $(find /srv/elasticsearch/data -mindepth 1 -maxdepth 1 -print -quit) ]]; then
  first_run=true
else
  echo "Elasticsearch data exists but the initialization-complete marker is missing. Refusing to infer authentication state; follow the recovery runbook." >&2
  exit 1
fi

"$repo_root/infra/deploy/elasticsearch/prepare-host.sh"
docker compose -f "$compose_file" config --quiet
docker pull "$image"
if [[ $first_run == true ]]; then
  # Elasticsearch requires *_PASSWORD_FILE to be mode 0400 or 0600. Keep the
  # durable recovery copy root-only and expose a short-lived copy behind a
  # root-only directory so the host's UID-1000 ec2-user cannot read it.
  install -d -o root -g root -m 0700 "$first_run_secret_dir"
  install -o 1000 -g 0 -m 0600 \
    /srv/elasticsearch/config/elastic-password \
    "$first_run_secret_dir/elastic-password"
  docker compose -f "$compose_file" -f "$first_run_file" config --quiet
  docker compose -f "$compose_file" -f "$first_run_file" up -d \
    --wait --wait-timeout 300 elasticsearch
  "$repo_root/infra/deploy/elasticsearch/verify.sh" --first-run

  marker_tmp=$(mktemp /srv/elasticsearch/config/.initialization-complete.XXXXXX)
  printf 'version=1\n' >"$marker_tmp"
  chown root:root "$marker_tmp"
  chmod 0600 "$marker_tmp"
  ln -- "$marker_tmp" "$initialization_marker"
  rm -f -- "$marker_tmp"
  marker_tmp=

  cleanup_first_run_secret

  # Recreate the same container against the same bind-mounted data, without
  # the administrator bootstrap secret or ELASTIC_PASSWORD_FILE.
  docker compose -f "$compose_file" up -d --force-recreate \
    --wait --wait-timeout 300 elasticsearch
else
  docker compose -f "$compose_file" up -d --wait --wait-timeout 300 elasticsearch
fi
"$repo_root/infra/deploy/elasticsearch/verify.sh"
