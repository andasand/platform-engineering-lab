#!/bin/bash
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib/lab-lifecycle-common.sh"

usage() {
  echo "Usage: $0 [--extend-hours 1-12 | --protect-only]"
}

extend_hours=
protect_only=false
if (( $# > 0 )); then
  if [[ ${1:-} == --extend-hours && ${2:-} =~ ^([1-9]|1[0-2])$ && $# -eq 2 ]]; then
    extend_hours=$2
  elif [[ ${1:-} == --protect-only && $# -eq 1 ]]; then
    protect_only=true
  else
    usage >&2
    exit 64
  fi
fi

lab_require_tools || exit 1
lab_verify_account || exit 1
lab_load_control_plane || exit 1

application_id=$(lab_discover_application) || exit 1
elasticsearch_id=$(lab_discover_elasticsearch)
discovery_status=$?
(( discovery_status < 2 )) || exit 1

targets=("$application_id:application")
if [[ -n $elasticsearch_id ]]; then
  targets+=("$elasticsearch_id:elasticsearch")
else
  lab_log "Elasticsearch instance is not provisioned; operating the application instance only."
fi

for target in "${targets[@]}"; do
  instance_id=${target%%:*}
  role=${target##*:}
  lab_verify_target "$instance_id" "$role" || exit 1
done

if [[ $protect_only == true ]]; then
  deadline=$(date -u -d '+4 hours' +%Y-%m-%dT%H:%M:%S)
  failures=0
  for target in "${targets[@]}"; do
    instance_id=${target%%:*}
    role=${target##*:}
    state=$(lab_instance_state "$instance_id") || { ((failures += 1)); continue; }
    case "$state" in
      stopped|stopping|pending|running) ;;
      *)
        lab_error "Refusing unsupported $role state '$state' for $instance_id."
        ((failures += 1))
        continue
        ;;
    esac
    lab_install_safeguard "$instance_id" "$role" "$deadline" || { ((failures += 1)); continue; }
    lab_log "$role four-hour AWS shutdown protection installed without changing EC2 or container state."
  done
  lab_log "Automatic stop deadline: $deadline UTC (graceful shutdown starts $LAB_GRACE_MINUTES minutes earlier)."
  lab_print_cost "$deadline" "$([[ -n $elasticsearch_id ]] && echo true || echo false)"
  (( failures == 0 )) || { lab_error "$failures target safeguard(s) failed."; exit 1; }
  exit 0
fi

if [[ -n $extend_hours ]]; then
  failures=0
  now_epoch=$(date -u +%s)
  maximum_epoch=$((now_epoch + 24 * 3600))
  for target in "${targets[@]}"; do
    instance_id=${target%%:*}
    role=${target##*:}
    old_deadline=$(lab_get_deadline "$role") || { ((failures += 1)); continue; }
    new_deadline=$(date -u -d "$old_deadline UTC + $extend_hours hours" +%Y-%m-%dT%H:%M:%S)
    new_epoch=$(date -u -d "$new_deadline UTC" +%s)
    if (( new_epoch <= now_epoch + LAB_GRACE_MINUTES * 60 )); then
      lab_error "Extended $role deadline would not leave time for graceful shutdown."
      ((failures += 1))
      continue
    fi
    if (( new_epoch > maximum_epoch )); then
      lab_error "Refusing to extend $role beyond 24 hours from now."
      ((failures += 1))
      continue
    fi
    lab_install_safeguard "$instance_id" "$role" "$new_deadline" || { ((failures += 1)); continue; }
    lab_log "$role shutdown deadline extended to $new_deadline UTC."
  done
  (( failures == 0 )) || exit 1
  lab_print_cost "$new_deadline" "$([[ -n $elasticsearch_id ]] && echo true || echo false)"
  exit 0
fi

deadline=$(date -u -d '+4 hours' +%Y-%m-%dT%H:%M:%S)
failures=0

for target in "${targets[@]}"; do
  instance_id=${target%%:*}
  role=${target##*:}
  state=$(lab_instance_state "$instance_id") || { ((failures += 1)); continue; }
  case "$state" in
    stopped|stopping|pending|running) ;;
    *)
      lab_error "Refusing unsupported $role state '$state' for $instance_id."
      ((failures += 1))
      continue
      ;;
  esac

  # Install the cloud-side deadline before any StartInstances call.
  lab_install_safeguard "$instance_id" "$role" "$deadline" || { ((failures += 1)); continue; }
  case "$state" in
    stopped)
      lab_log "Starting $role instance $instance_id."
      lab_aws ec2 start-instances --instance-ids "$instance_id" >/dev/null || { ((failures += 1)); continue; }
      ;;
    stopping)
      lab_log "Waiting for $role instance $instance_id to finish stopping before restart."
      lab_aws ec2 wait instance-stopped --instance-ids "$instance_id" || { ((failures += 1)); continue; }
      lab_aws ec2 start-instances --instance-ids "$instance_id" >/dev/null || { ((failures += 1)); continue; }
      ;;
    pending|running)
      lab_log "$role instance $instance_id is already $state."
      ;;
  esac
  lab_aws ec2 wait instance-running --instance-ids "$instance_id" || { ((failures += 1)); continue; }
  lab_aws ec2 wait instance-status-ok --instance-ids "$instance_id" || { ((failures += 1)); continue; }
  lab_wait_for_ssm "$instance_id" || { ((failures += 1)); continue; }
  lab_run_lifecycle "$instance_id" "$role" StartAndHealth || { ((failures += 1)); continue; }
  if [[ $role == elasticsearch ]]; then
    lab_log "Elasticsearch host readiness completed; status is reported above."
  else
    lab_log "Application instance and required services are healthy."
  fi
done

lab_log "Automatic stop deadline: $deadline UTC (graceful shutdown starts $LAB_GRACE_MINUTES minutes earlier)."
lab_print_cost "$deadline" "$([[ -n $elasticsearch_id ]] && echo true || echo false)"
(( failures == 0 )) || { lab_error "$failures target operation(s) failed; successful targets retain their independent shutdown schedules."; exit 1; }
