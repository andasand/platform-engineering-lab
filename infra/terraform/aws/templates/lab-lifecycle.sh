#!/bin/bash
set -euo pipefail
umask 077

role=${SSM_HostRole:-}
action=${SSM_Action:-}
deploy_root=/opt/platform-engineering-lab

# SSM treats literal double-brace expressions as document parameters. Build
# Docker's Go-template delimiters at runtime so the document itself contains no
# undeclared SSM parameter expressions.
docker_open_braces='{'
docker_open_braces+='{'
docker_close_braces='}'
docker_close_braces+='}'
docker_health_format="${docker_open_braces}if .State.Health${docker_close_braces}${docker_open_braces}.State.Health.Status${docker_close_braces}${docker_open_braces}else${docker_close_braces}${docker_open_braces}.State.Status${docker_close_braces}${docker_open_braces}end${docker_close_braces}"
docker_compose_ps_format="table ${docker_open_braces}.Service${docker_close_braces}\\t${docker_open_braces}.State${docker_close_braces}\\t${docker_open_braces}.Health${docker_close_braces}"
docker_container_id_format="${docker_open_braces}.ID${docker_close_braces}"
docker_container_status_format="table ${docker_open_braces}.Names${docker_close_braces}\\t${docker_open_braces}.Status${docker_close_braces}"

log() {
  printf '[lab-lifecycle] %s\n' "$*"
}

application_compose() {
  docker compose \
    --project-directory "$deploy_root" \
    --env-file "$deploy_root/.env" \
    -f "$deploy_root/compose.yaml" \
    -f "$deploy_root/infra/deploy/compose.aws.yaml" \
    "$@"
}

wait_for_application_health() {
  local service container status attempt
  for attempt in $(seq 1 60); do
    status=0
    for service in postgres eventflow log-ingestor prometheus grafana; do
      container=$(application_compose ps -q "$service")
      if [[ -z $container || $(docker inspect --format "$docker_health_format" "$container") != healthy ]]; then
        status=1
      fi
    done
    (( status == 0 )) && break
    sleep 5
  done
  (( status == 0 ))
  curl --fail --silent --show-error http://127.0.0.1:8001/health >/dev/null
  curl --fail --silent --show-error http://127.0.0.1:8002/health >/dev/null
  curl --fail --silent --show-error http://127.0.0.1:8002/ready >/dev/null
  curl --fail --silent --show-error http://127.0.0.1:9090/-/ready >/dev/null
  curl --fail --silent --show-error http://127.0.0.1:3000/api/health >/dev/null
  application_compose exec -T postgres sh -c 'pg_isready -U "$POSTGRES_USER" -d "$POSTGRES_DB"' >/dev/null
  application_compose ps --format "$docker_compose_ps_format"
  log "APPLICATION_STATUS=healthy"
}

elasticsearch_containers() {
  docker ps -a --filter label=com.docker.compose.service=elasticsearch --format "$docker_container_id_format"
}

wait_for_elasticsearch_health() {
  local containers container status attempt
  containers=$(elasticsearch_containers)
  [[ $(wc -w <<<"$containers") -eq 1 ]]
  container=$containers
  for attempt in $(seq 1 60); do
    status=$(docker inspect --format "$docker_health_format" "$container")
    if [[ $status == healthy ]]; then
      docker ps --filter "id=$container" --format "$docker_container_status_format"
      log "ELASTICSEARCH_STATUS=healthy"
      return 0
    fi
    sleep 5
  done
  log "Elasticsearch container did not become healthy."
  return 1
}

case "$role:$action" in
  application:StartAndHealth)
    [[ -f $deploy_root/.env && -f $deploy_root/compose.yaml && -f $deploy_root/infra/deploy/compose.aws.yaml ]]
    application_compose config --quiet
    application_compose start postgres eventflow log-ingestor prometheus grafana
    wait_for_application_health
    ;;
  application:Health)
    wait_for_application_health
    ;;
  application:GracefulStop)
    if [[ -f $deploy_root/.env && -f $deploy_root/compose.yaml && -f $deploy_root/infra/deploy/compose.aws.yaml ]]; then
      # Stop writers and observability first, then PostgreSQL. Never remove containers or volumes.
      application_compose stop --timeout 60 eventflow log-ingestor prometheus grafana
      application_compose stop --timeout 120 postgres
    else
      log "Application checkout is absent; no containers to stop."
    fi
    ;;
  elasticsearch:StartAndHealth)
    containers=$(elasticsearch_containers)
    if [[ -z $containers ]]; then
      log "ELASTICSEARCH_STATUS=not-deployed"
    else
      [[ $(wc -w <<<"$containers") -eq 1 ]]
      docker start $containers >/dev/null
      wait_for_elasticsearch_health
    fi
    ;;
  elasticsearch:Health)
    containers=$(elasticsearch_containers)
    if [[ -z $containers ]]; then
      log "ELASTICSEARCH_STATUS=not-deployed"
    else
      wait_for_elasticsearch_health
    fi
    ;;
  elasticsearch:GracefulStop)
    containers=$(elasticsearch_containers)
    if [[ -n $containers ]]; then
      docker stop --time 120 $containers >/dev/null
    else
      log "Elasticsearch is not deployed; no container to stop."
    fi
    ;;
  *)
    log "Unsupported role/action combination."
    exit 64
    ;;
esac

log "$role $action completed without removing persistent data."
