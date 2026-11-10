#!/bin/bash
set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib/lab-lifecycle-common.sh"

if (( $# != 0 )); then
  echo "Usage: $0" >&2
  exit 64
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
  lab_log "Elasticsearch instance is not provisioned; stopping the application instance only."
fi

for target in "${targets[@]}"; do
  instance_id=${target%%:*}
  role=${target##*:}
  lab_verify_target "$instance_id" "$role" || exit 1
done

failures=0
for target in "${targets[@]}"; do
  instance_id=${target%%:*}
  role=${target##*:}
  state=$(lab_instance_state "$instance_id") || { ((failures += 1)); continue; }
  case "$state" in
    stopped)
      lab_log "$role instance $instance_id is already stopped."
      lab_delete_safeguard "$role" || ((failures += 1))
      continue
      ;;
    stopping)
      lab_log "$role instance $instance_id is already stopping."
      lab_aws ec2 wait instance-stopped --instance-ids "$instance_id" || { ((failures += 1)); continue; }
      lab_delete_safeguard "$role" || ((failures += 1))
      continue
      ;;
    pending|running)
      ;;
    *)
      lab_error "Refusing unsupported $role state '$state' for $instance_id."
      ((failures += 1))
      continue
      ;;
  esac

  lab_aws ec2 wait instance-running --instance-ids "$instance_id" || { ((failures += 1)); continue; }
  lab_wait_for_ssm "$instance_id" || { ((failures += 1)); continue; }
  if ! lab_run_lifecycle "$instance_id" "$role" GracefulStop; then
    lab_error "Not issuing EC2 stop for $instance_id because graceful shutdown failed."
    ((failures += 1))
    continue
  fi
  lab_aws ec2 stop-instances --instance-ids "$instance_id" >/dev/null || { ((failures += 1)); continue; }
  lab_aws ec2 wait instance-stopped --instance-ids "$instance_id" || { ((failures += 1)); continue; }
  lab_delete_safeguard "$role" || ((failures += 1))
  lab_log "$role instance $instance_id is stopped; EBS and Docker volumes were retained."
done

(( failures == 0 )) || { lab_error "$failures target operation(s) failed; no unrelated instance was targeted."; exit 1; }
lab_log "All provisioned lab instances are stopped. EBS storage charges continue."
