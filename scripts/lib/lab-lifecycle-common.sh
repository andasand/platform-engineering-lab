#!/bin/bash

LAB_PROJECT=platform-engineering-lab
LAB_EXPECTED_ACCOUNT=598387452073
LAB_EXPECTED_PROFILE=platform-lab
LAB_EXPECTED_REGION=us-east-2
LAB_PROFILE=${AWS_PROFILE:-$LAB_EXPECTED_PROFILE}
LAB_REGION=${AWS_REGION:-$LAB_EXPECTED_REGION}
LAB_APPLICATION_INSTANCE=i-0ae38585502b57a05
LAB_AWS=${LAB_AWS:-aws}
LAB_WAIT_SECONDS=${LAB_WAIT_SECONDS:-600}
LAB_GRACE_MINUTES=5

lab_log() {
  printf '[platform-lab] %s\n' "$*"
}

lab_error() {
  printf '[platform-lab] ERROR: %s\n' "$*" >&2
}

lab_aws() {
  "$LAB_AWS" --profile "$LAB_PROFILE" --region "$LAB_REGION" "$@"
}

lab_require_tools() {
  command -v "$LAB_AWS" >/dev/null || { lab_error "AWS CLI not found: $LAB_AWS"; return 1; }
  command -v python3 >/dev/null || { lab_error "python3 is required."; return 1; }
}

lab_verify_account() {
  local account
  if [[ $LAB_PROFILE != "$LAB_EXPECTED_PROFILE" ]]; then
    lab_error "Refusing AWS profile '$LAB_PROFILE'; expected '$LAB_EXPECTED_PROFILE'."
    return 1
  fi
  if [[ $LAB_REGION != "$LAB_EXPECTED_REGION" ]]; then
    lab_error "Refusing AWS region '$LAB_REGION'; expected '$LAB_EXPECTED_REGION'."
    return 1
  fi
  lab_log "AWS context: profile=$LAB_PROFILE region=$LAB_REGION expected-account=$LAB_EXPECTED_ACCOUNT."
  account=$(lab_aws sts get-caller-identity --query Account --output text)
  if [[ $account != "$LAB_EXPECTED_ACCOUNT" ]]; then
    lab_error "Refusing AWS account $account; expected $LAB_EXPECTED_ACCOUNT."
    return 1
  fi
}

lab_load_control_plane() {
  local details document_name document_status group_arn group_state expected_group_arn
  local role_rows role_name role_arn
  local project_tag managed_by_tag
  local -a matching_roles=()

  LAB_DOCUMENT=$LAB_PROJECT-lifecycle
  if ! details=$(lab_aws ssm describe-document --name "$LAB_DOCUMENT" \
    --query 'Document.[Name,Status]' --output text); then
    lab_error "Lifecycle SSM document $LAB_DOCUMENT is unavailable."
    return 1
  fi
  read -r document_name document_status <<<"$details"
  if [[ $document_name != "$LAB_DOCUMENT" || $document_status != Active ]]; then
    lab_error "Lifecycle SSM document $LAB_DOCUMENT is not active."
    return 1
  fi
  project_tag=$(lab_aws ssm list-tags-for-resource --resource-type Document \
    --resource-id "$LAB_DOCUMENT" --query "TagList[?Key=='Project'].Value | [0]" --output text) || return 1
  managed_by_tag=$(lab_aws ssm list-tags-for-resource --resource-type Document \
    --resource-id "$LAB_DOCUMENT" --query "TagList[?Key=='ManagedBy'].Value | [0]" --output text) || return 1
  if [[ $project_tag != "$LAB_PROJECT" || $managed_by_tag != Terraform ]]; then
    lab_error "Lifecycle SSM document failed the Project/ManagedBy tag check."
    return 1
  fi

  LAB_SCHEDULE_GROUP=$LAB_PROJECT-lifecycle
  expected_group_arn="arn:aws:scheduler:$LAB_REGION:$LAB_EXPECTED_ACCOUNT:schedule-group/$LAB_SCHEDULE_GROUP"
  if ! details=$(lab_aws scheduler get-schedule-group --name "$LAB_SCHEDULE_GROUP" \
    --query '[Arn,State]' --output text); then
    lab_error "Lifecycle Scheduler group $LAB_SCHEDULE_GROUP is unavailable."
    return 1
  fi
  read -r group_arn group_state <<<"$details"
  if [[ $group_arn != "$expected_group_arn" || $group_state != ACTIVE ]]; then
    lab_error "Lifecycle Scheduler group failed the account, region, or state check."
    return 1
  fi
  project_tag=$(lab_aws scheduler list-tags-for-resource --resource-arn "$group_arn" \
    --query "Tags[?Key=='Project'].Value | [0]" --output text) || return 1
  managed_by_tag=$(lab_aws scheduler list-tags-for-resource --resource-arn "$group_arn" \
    --query "Tags[?Key=='ManagedBy'].Value | [0]" --output text) || return 1
  if [[ $project_tag != "$LAB_PROJECT" || $managed_by_tag != Terraform ]]; then
    lab_error "Lifecycle Scheduler group failed the Project/ManagedBy tag check."
    return 1
  fi

  if ! role_rows=$(lab_aws iam list-roles \
    --query "Roles[?starts_with(RoleName, '$LAB_PROJECT-sched-')].[RoleName,Arn]" --output text); then
    lab_error "Lifecycle Scheduler role discovery failed."
    return 1
  fi
  while read -r role_name role_arn; do
    [[ -n ${role_name:-} && -n ${role_arn:-} ]] || continue
    project_tag=$(lab_aws iam list-role-tags --role-name "$role_name" \
      --query "Tags[?Key=='Project'].Value | [0]" --output text) || return 1
    managed_by_tag=$(lab_aws iam list-role-tags --role-name "$role_name" \
      --query "Tags[?Key=='ManagedBy'].Value | [0]" --output text) || return 1
    if [[ $project_tag == "$LAB_PROJECT" && $managed_by_tag == Terraform &&
          $role_arn == "arn:aws:iam::$LAB_EXPECTED_ACCOUNT:role/$role_name" ]]; then
      matching_roles+=("$role_arn")
    fi
  done <<<"$role_rows"
  if (( ${#matching_roles[@]} != 1 )); then
    lab_error "Expected exactly one tagged lifecycle Scheduler role; found ${#matching_roles[@]}."
    return 1
  fi
  LAB_SCHEDULER_ROLE=${matching_roles[0]}
}

lab_validate_instance_id() {
  [[ $1 =~ ^i-[0-9a-f]{17}$ ]]
}

lab_verify_target() {
  local instance_id=$1 role=$2 actual
  local filters=(
    "Name=tag:Project,Values=$LAB_PROJECT"
    'Name=tag:ManagedBy,Values=Terraform'
  )
  if [[ $role == elasticsearch ]]; then
    filters+=("Name=tag:Name,Values=$LAB_PROJECT-elasticsearch" 'Name=tag:Role,Values=elasticsearch')
  else
    filters+=("Name=tag:Name,Values=$LAB_PROJECT")
  fi
  actual=$(lab_aws ec2 describe-instances \
    --instance-ids "$instance_id" \
    --filters "${filters[@]}" \
    --query 'Reservations[].Instances[].InstanceId' \
    --output text)
  if [[ $actual != "$instance_id" ]]; then
    lab_error "Instance $instance_id failed the $role ownership/tag check."
    return 1
  fi
}

lab_discover_application() {
  local candidates
  local -a candidate_list=()
  if ! candidates=$(lab_aws ec2 describe-instances \
    --filters \
      "Name=tag:Project,Values=$LAB_PROJECT" \
      'Name=tag:ManagedBy,Values=Terraform' \
      "Name=tag:Name,Values=$LAB_PROJECT" \
      'Name=instance-state-name,Values=pending,running,stopping,stopped' \
    --query 'Reservations[].Instances[].InstanceId' \
    --output text); then
    lab_error "Application instance tag discovery failed."
    return 1
  fi
  read -r -a candidate_list <<<"$candidates"
  if (( ${#candidate_list[@]} != 1 )); then
    lab_error "Expected exactly one application instance with the exact lab tags; found ${#candidate_list[@]}."
    return 1
  fi
  if [[ ${candidate_list[0]} != "$LAB_APPLICATION_INSTANCE" ]]; then
    lab_error "Tagged application instance ${candidate_list[0]} does not match protected instance $LAB_APPLICATION_INSTANCE."
    return 1
  fi
  printf '%s\n' "${candidate_list[0]}"
}

lab_discover_elasticsearch() {
  local candidates
  local -a candidate_list=()
  if ! candidates=$(lab_aws ec2 describe-instances \
    --filters \
      "Name=tag:Project,Values=$LAB_PROJECT" \
      'Name=tag:ManagedBy,Values=Terraform' \
      "Name=tag:Name,Values=$LAB_PROJECT-elasticsearch" \
      'Name=tag:Role,Values=elasticsearch' \
      'Name=instance-state-name,Values=pending,running,stopping,stopped' \
    --query 'Reservations[].Instances[].InstanceId' \
    --output text); then
    lab_error "Elasticsearch tag discovery failed; refusing to treat an API error as an absent instance."
    return 2
  fi
  read -r -a candidate_list <<<"$candidates"
  if (( ${#candidate_list[@]} > 1 )); then
    lab_error "Multiple Elasticsearch instances matched the exact lab tags; refusing ambiguous operation."
    return 2
  fi
  if (( ${#candidate_list[@]} == 1 )); then
    if ! lab_validate_instance_id "${candidate_list[0]}"; then
      lab_error "Elasticsearch discovery returned an invalid instance ID."
      return 2
    fi
    printf '%s\n' "${candidate_list[0]}"
  fi
}

lab_instance_state() {
  lab_aws ec2 describe-instances --instance-ids "$1" \
    --query 'Reservations[0].Instances[0].State.Name' --output text
}

lab_wait_for_ssm() {
  local instance_id=$1 elapsed=0 status
  while (( elapsed < LAB_WAIT_SECONDS )); do
    status=$(lab_aws ssm describe-instance-information \
      --filters "Key=InstanceIds,Values=$instance_id" \
      --query 'InstanceInformationList[0].PingStatus' --output text 2>/dev/null || true)
    [[ $status == Online ]] && return 0
    sleep 5
    (( elapsed += 5 ))
  done
  lab_error "SSM did not become Online for $instance_id within ${LAB_WAIT_SECONDS}s."
  return 1
}

lab_run_lifecycle() {
  local instance_id=$1 role=$2 action=$3 command_id status details output
  command_id=$(lab_aws ssm send-command \
    --instance-ids "$instance_id" \
    --document-name "$LAB_DOCUMENT" \
    --parameters "HostRole=$role,Action=$action" \
    --timeout-seconds 600 \
    --query 'Command.CommandId' --output text)
  lab_aws ssm wait command-executed --command-id "$command_id" --instance-id "$instance_id"
  read -r status details < <(lab_aws ssm get-command-invocation \
    --command-id "$command_id" --instance-id "$instance_id" \
    --query '[Status,StatusDetails]' --output text)
  if [[ $status != Success ]]; then
    lab_error "$role $action failed on $instance_id: $details"
    return 1
  fi
  output=$(lab_aws ssm get-command-invocation \
    --command-id "$command_id" --instance-id "$instance_id" \
    --query StandardOutputContent --output text 2>/dev/null || true)
  if [[ -n $output && $output != None ]]; then
    while IFS= read -r line; do
      [[ -n $line ]] && lab_log "$role: $line"
    done <<<"$output"
  fi
}

lab_target_json() {
  local mode=$1 instance_id=$2 role=$3
  python3 - "$mode" "$instance_id" "$role" "$LAB_DOCUMENT" "$LAB_SCHEDULER_ROLE" <<'PY'
import json
import sys

mode, instance_id, role, document, role_arn = sys.argv[1:]
if mode == "graceful":
    request = {
        "DocumentName": document,
        "InstanceIds": [instance_id],
        "Parameters": {"HostRole": [role], "Action": ["GracefulStop"]},
    }
    target = {
        "Arn": "arn:aws:scheduler:::aws-sdk:ssm:sendCommand",
        "RoleArn": role_arn,
        "Input": json.dumps(request, separators=(",", ":")),
        "RetryPolicy": {"MaximumEventAgeInSeconds": 600, "MaximumRetryAttempts": 3},
    }
else:
    target = {
        "Arn": "arn:aws:scheduler:::aws-sdk:ec2:stopInstances",
        "RoleArn": role_arn,
        "Input": json.dumps(
            {"InstanceIds": [instance_id], "Force": False, "SkipOsShutdown": False},
            separators=(",", ":"),
        ),
        "RetryPolicy": {"MaximumEventAgeInSeconds": 600, "MaximumRetryAttempts": 3},
    }
print(json.dumps(target, separators=(",", ":")))
PY
}

lab_schedule_name() {
  printf '%s-%s-%s\n' "$LAB_PROJECT" "$1" "$2"
}

lab_put_schedule() {
  local name=$1 expression=$2 target=$3 description=$4
  local operation=create-schedule
  if lab_aws scheduler get-schedule --group-name "$LAB_SCHEDULE_GROUP" --name "$name" >/dev/null 2>&1; then
    operation=update-schedule
  fi
  lab_aws scheduler "$operation" \
    --group-name "$LAB_SCHEDULE_GROUP" \
    --name "$name" \
    --description "$description" \
    --schedule-expression "at($expression)" \
    --schedule-expression-timezone UTC \
    --flexible-time-window 'Mode=OFF' \
    --action-after-completion DELETE \
    --target "$target" >/dev/null
}

lab_install_safeguard() {
  local instance_id=$1 role=$2 deadline=$3 graceful target
  # Install the mandatory EC2 stop first. If graceful-schedule creation fails,
  # the instance still retains its independent cloud-side hard deadline.
  target=$(lab_target_json stop "$instance_id" "$role")
  lab_put_schedule "$(lab_schedule_name "$role" stop)" "$deadline" "$target" \
    "Stop only the verified $role EC2 instance at the lab deadline."
  graceful=$(date -u -d "$deadline UTC - $LAB_GRACE_MINUTES minutes" +%Y-%m-%dT%H:%M:%S)
  target=$(lab_target_json graceful "$instance_id" "$role")
  lab_put_schedule "$(lab_schedule_name "$role" graceful)" "$graceful" "$target" \
    "Gracefully stop $role containers before the lab deadline."
}

lab_delete_safeguard() {
  local role=$1 suffix name
  for suffix in graceful stop; do
    name=$(lab_schedule_name "$role" "$suffix")
    if lab_aws scheduler get-schedule --group-name "$LAB_SCHEDULE_GROUP" --name "$name" >/dev/null 2>&1; then
      lab_aws scheduler delete-schedule --group-name "$LAB_SCHEDULE_GROUP" --name "$name" >/dev/null
    fi
  done
}

lab_get_deadline() {
  local role=$1 expression
  expression=$(lab_aws scheduler get-schedule \
    --group-name "$LAB_SCHEDULE_GROUP" \
    --name "$(lab_schedule_name "$role" stop)" \
    --query ScheduleExpression --output text)
  if [[ $expression =~ ^at\(([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})\)$ ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}"
  else
    lab_error "Unexpected or missing shutdown schedule for $role."
    return 1
  fi
}

lab_print_cost() {
  local deadline=$1 has_elasticsearch=$2
  python3 - "$deadline" "$has_elasticsearch" <<'PY'
from datetime import datetime, timezone
from decimal import Decimal
import sys

deadline = datetime.strptime(sys.argv[1], "%Y-%m-%dT%H:%M:%S").replace(tzinfo=timezone.utc)
hours = max(Decimal("0"), Decimal(str((deadline - datetime.now(timezone.utc)).total_seconds())) / Decimal("3600"))
hourly = Decimal("0.0208") + Decimal("0.005")
if sys.argv[2] == "true":
    hourly += Decimal("0.0416") + Decimal("0.005")
print(f"[platform-lab] Estimated active EC2 + public IPv4 rate: ${hourly:.4f}/hour; through deadline: ${(hourly * hours):.2f}.")
print("[platform-lab] EBS storage continues billing while instances are stopped; data-transfer charges vary with use.")
PY
}
