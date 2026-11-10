#!/bin/bash
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib/lab-lifecycle-common.sh"

if (( $# != 0 )); then
  echo "Usage: $0" >&2
  exit 64
fi

command -v "$LAB_AWS" >/dev/null || { lab_error "AWS CLI not found: $LAB_AWS"; exit 1; }
lab_verify_account

# These are the reviewed, deployed lifecycle resources. Keeping the verifier
# independent of the Terraform binary makes it usable as a read-only runtime
# check, matching the AWS-only discovery used by the operating scripts.
LAB_DOCUMENT=platform-engineering-lab-lifecycle
LAB_SCHEDULER_ROLE=arn:aws:iam::598387452073:role/platform-engineering-lab-sched-7e2c3e68a440e82077f1fcf685

context=(
  --context-entries
  "ContextKeyName=aws:RequestedRegion,ContextKeyValues=$LAB_REGION,ContextKeyType=string"
)

simulate_allowed() {
  local action=$1
  shift
  local decision organizations
  read -r decision organizations < <(
    lab_aws iam simulate-principal-policy \
      --policy-source-arn "$LAB_SCHEDULER_ROLE" \
      --action-names "$action" \
      --resource-arns "$@" \
      "${context[@]}" \
      --query '[EvaluationResults[0].EvalDecision,EvaluationResults[0].OrganizationsDecisionDetail.AllowedByOrganizations]' \
      --output text
  )
  if [[ $decision != allowed || $organizations != True ]]; then
    lab_error "$action is not allowed for $LAB_SCHEDULER_ROLE (decision=$decision, organizations=$organizations)."
    return 1
  fi
  lab_log "$action is allowed by IAM and AWS Organizations in $LAB_REGION."
}

instance_arn="arn:aws:ec2:$LAB_REGION:$LAB_EXPECTED_ACCOUNT:instance/$LAB_APPLICATION_INSTANCE"
document_arn="arn:aws:ssm:$LAB_REGION:$LAB_EXPECTED_ACCOUNT:document/$LAB_DOCUMENT"

simulate_allowed ec2:StopInstances "$instance_arn"
simulate_allowed ssm:SendCommand "$document_arn" "$instance_arn"

lab_log "Lifecycle Scheduler role authorization is valid for $LAB_APPLICATION_INSTANCE."
