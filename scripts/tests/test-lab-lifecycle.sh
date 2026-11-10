#!/bin/bash
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
mock_dir=$repo_root/scripts/tests/mocks
test_dir=$(mktemp -d)
trap 'rm -rf "$test_dir"' EXIT
export PATH="$mock_dir:$PATH"
export LAB_AWS=aws
export LAB_TERRAFORM=terraform-must-not-be-used
export LAB_WAIT_SECONDS=5

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

assert_contains() {
  grep -F -- "$2" "$1" >/dev/null || fail "expected '$2' in $1"
}

assert_not_contains() {
  if grep -F -- "$2" "$1" >/dev/null; then fail "did not expect '$2' in $1"; fi
}

run_script() {
  local name=$1
  shift
  export MOCK_AWS_LOG=$test_dir/$name.aws.log
  : >"$MOCK_AWS_LOG"
  set +e
  "$@" >"$test_dir/$name.out" 2>"$test_dir/$name.err"
  RUN_STATUS=$?
  set -e
}

# IAM simulation must include the regional context used by the managed
# Organizations policy; otherwise the simulator reports a false explicit deny.
run_script iam_validation "$repo_root/scripts/verify-lab-lifecycle-iam.sh"
[[ $RUN_STATUS -eq 0 ]] || fail "IAM validation returned $RUN_STATUS"
assert_contains "$MOCK_AWS_LOG" "iam simulate-principal-policy"
assert_contains "$MOCK_AWS_LOG" "ContextKeyName=aws:RequestedRegion,ContextKeyValues=us-east-2,ContextKeyType=string"
assert_contains "$MOCK_AWS_LOG" "ec2:StopInstances"
assert_contains "$MOCK_AWS_LOG" "ssm:SendCommand"
assert_contains "$test_dir/iam_validation.out" "Lifecycle Scheduler role authorization is valid"

# Runtime discovery uses only AWS and requires the exact project ownership tags.
export MOCK_APP_STATE=running MOCK_MISSING_ES=true
run_script aws_only "$repo_root/scripts/lab-start.sh" --protect-only
[[ $RUN_STATUS -eq 0 ]] || fail "AWS-only protect-only returned $RUN_STATUS"
assert_contains "$MOCK_AWS_LOG" "ssm describe-document"
assert_contains "$MOCK_AWS_LOG" "scheduler get-schedule-group"
assert_contains "$MOCK_AWS_LOG" "iam list-roles"
assert_contains "$MOCK_AWS_LOG" "Name=tag:ManagedBy,Values=Terraform"
assert_contains "$MOCK_AWS_LOG" "Name=tag:Name,Values=platform-engineering-lab"
assert_not_contains "$MOCK_AWS_LOG" "ec2 start-instances"
assert_not_contains "$MOCK_AWS_LOG" "ec2 stop-instances"
unset MOCK_MISSING_ES

# Ambiguous or unexpected tag discovery fails before any EC2 mutation.
export MOCK_MULTIPLE_APP=true MOCK_MISSING_ES=true
run_script ambiguous_app "$repo_root/scripts/lab-start.sh"
[[ $RUN_STATUS -ne 0 ]] || fail "ambiguous application discovery unexpectedly succeeded"
assert_not_contains "$MOCK_AWS_LOG" "ec2 start-instances"
assert_not_contains "$MOCK_AWS_LOG" "ec2 stop-instances"
unset MOCK_MULTIPLE_APP MOCK_MISSING_ES

export MOCK_WRONG_APP=true MOCK_MISSING_ES=true
run_script wrong_app "$repo_root/scripts/lab-stop.sh"
[[ $RUN_STATUS -ne 0 ]] || fail "wrong application discovery unexpectedly succeeded"
assert_not_contains "$MOCK_AWS_LOG" "ec2 start-instances"
assert_not_contains "$MOCK_AWS_LOG" "ec2 stop-instances"
unset MOCK_WRONG_APP MOCK_MISSING_ES

# Repeated start is idempotent: already-existing schedules are updated, and both exact instances start.
export MOCK_APP_STATE=stopped MOCK_ES_STATE=stopped MOCK_SCHEDULE_EXISTS=true
unset MOCK_MISSING_ES MOCK_SSM_TIMEOUT MOCK_PARTIAL_FAILURE
start_before=$(date -u +%s)
run_script start "$repo_root/scripts/lab-start.sh"
[[ $RUN_STATUS -eq 0 ]] || fail "start returned $RUN_STATUS"
assert_contains "$MOCK_AWS_LOG" "ec2 start-instances --instance-ids i-0ae38585502b57a05"
assert_contains "$MOCK_AWS_LOG" "ec2 start-instances --instance-ids i-0123456789abcdef0"
assert_contains "$MOCK_AWS_LOG" "scheduler update-schedule"
assert_contains "$MOCK_AWS_LOG" "arn:aws:scheduler:::aws-sdk:ssm:sendCommand"
assert_contains "$MOCK_AWS_LOG" "arn:aws:scheduler:::aws-sdk:ec2:stopInstances"
assert_contains "$MOCK_AWS_LOG" '\"Force\":false'
assert_contains "$MOCK_AWS_LOG" '\"SkipOsShutdown\":false'
assert_contains "$MOCK_AWS_LOG" "Action=StartAndHealth"
assert_not_contains "$MOCK_AWS_LOG" "--instance-ids i-unrelated"
app_stop_line=$(grep -n 'scheduler update-schedule.*platform-engineering-lab-application-stop' "$MOCK_AWS_LOG" | head -1 | cut -d: -f1)
app_grace_line=$(grep -n 'scheduler update-schedule.*platform-engineering-lab-application-graceful' "$MOCK_AWS_LOG" | head -1 | cut -d: -f1)
(( app_stop_line < app_grace_line )) || fail "mandatory EC2 stop schedule was not installed before graceful shutdown"
app_stop_expression=$(grep 'scheduler update-schedule.*platform-engineering-lab-application-stop' "$MOCK_AWS_LOG" | sed -E 's/.*--schedule-expression at\(([^)]*)\).*/\1/')
app_grace_expression=$(grep 'scheduler update-schedule.*platform-engineering-lab-application-graceful' "$MOCK_AWS_LOG" | sed -E 's/.*--schedule-expression at\(([^)]*)\).*/\1/')
app_stop_epoch=$(date -u -d "$app_stop_expression UTC" +%s)
app_grace_epoch=$(date -u -d "$app_grace_expression UTC" +%s)
(( app_stop_epoch >= start_before + 14395 && app_stop_epoch <= start_before + 14405 )) || fail "automatic stop was not scheduled four hours ahead"
(( app_stop_epoch - app_grace_epoch == 300 )) || fail "graceful stop was not scheduled five minutes before EC2 stop"

# Elasticsearch receives its own independent hard and graceful schedules.
assert_contains "$MOCK_AWS_LOG" "platform-engineering-lab-elasticsearch-stop"
assert_contains "$MOCK_AWS_LOG" "platform-engineering-lab-elasticsearch-graceful"
es_stop_line=$(grep -n 'scheduler update-schedule.*platform-engineering-lab-elasticsearch-stop' "$MOCK_AWS_LOG" | head -1 | cut -d: -f1)
es_grace_line=$(grep -n 'scheduler update-schedule.*platform-engineering-lab-elasticsearch-graceful' "$MOCK_AWS_LOG" | head -1 | cut -d: -f1)
(( es_stop_line < es_grace_line )) || fail "Elasticsearch EC2 stop schedule was not installed before graceful shutdown"
es_stop_expression=$(grep 'scheduler update-schedule.*platform-engineering-lab-elasticsearch-stop' "$MOCK_AWS_LOG" | sed -E 's/.*--schedule-expression at\(([^)]*)\).*/\1/')
es_grace_expression=$(grep 'scheduler update-schedule.*platform-engineering-lab-elasticsearch-graceful' "$MOCK_AWS_LOG" | sed -E 's/.*--schedule-expression at\(([^)]*)\).*/\1/')
es_stop_epoch=$(date -u -d "$es_stop_expression UTC" +%s)
es_grace_epoch=$(date -u -d "$es_grace_expression UTC" +%s)
(( es_stop_epoch >= start_before + 14395 && es_stop_epoch <= start_before + 14405 )) || fail "Elasticsearch stop was not scheduled four hours ahead"
(( es_stop_epoch - es_grace_epoch == 300 )) || fail "Elasticsearch graceful stop was not scheduled five minutes before EC2 stop"
assert_contains "$MOCK_AWS_LOG" '\"InstanceIds\":[\"i-0123456789abcdef0\"]'

# Existing running instances can be protected without starting/stopping EC2 or changing containers.
export MOCK_APP_STATE=running MOCK_ES_STATE=running MOCK_SCHEDULE_EXISTS=false
run_script protect_only "$repo_root/scripts/lab-start.sh" --protect-only
[[ $RUN_STATUS -eq 0 ]] || fail "protect-only returned $RUN_STATUS"
assert_contains "$MOCK_AWS_LOG" "scheduler create-schedule"
assert_not_contains "$MOCK_AWS_LOG" "ec2 start-instances"
assert_not_contains "$MOCK_AWS_LOG" "ec2 stop-instances"
assert_not_contains "$MOCK_AWS_LOG" "ssm send-command"
assert_contains "$test_dir/protect_only.out" "without changing EC2 or container state"

# A repeated start updates deadlines and rechecks health without another StartInstances call.
export MOCK_APP_STATE=running MOCK_ES_STATE=running MOCK_SCHEDULE_EXISTS=true
run_script repeated_start "$repo_root/scripts/lab-start.sh"
[[ $RUN_STATUS -eq 0 ]] || fail "repeated start returned $RUN_STATUS"
assert_not_contains "$MOCK_AWS_LOG" "ec2 start-instances"
assert_contains "$MOCK_AWS_LOG" "scheduler update-schedule"
assert_contains "$MOCK_AWS_LOG" "Action=StartAndHealth"

# Manual stop gracefully stops services before stopping each exact EC2 instance.
export MOCK_APP_STATE=running MOCK_ES_STATE=running MOCK_SCHEDULE_EXISTS=true
run_script stop "$repo_root/scripts/lab-stop.sh"
[[ $RUN_STATUS -eq 0 ]] || fail "stop returned $RUN_STATUS"
assert_contains "$MOCK_AWS_LOG" "Action=GracefulStop"
assert_contains "$MOCK_AWS_LOG" "ec2 stop-instances --instance-ids i-0ae38585502b57a05"
assert_contains "$MOCK_AWS_LOG" "ec2 stop-instances --instance-ids i-0123456789abcdef0"
assert_contains "$MOCK_AWS_LOG" "scheduler delete-schedule"

# A repeated stop does not issue another StopInstances call and clears obsolete schedules.
export MOCK_APP_STATE=stopped MOCK_ES_STATE=stopped MOCK_SCHEDULE_EXISTS=true
run_script repeated_stop "$repo_root/scripts/lab-stop.sh"
[[ $RUN_STATUS -eq 0 ]] || fail "repeated stop returned $RUN_STATUS"
assert_not_contains "$MOCK_AWS_LOG" "ec2 stop-instances"
assert_contains "$MOCK_AWS_LOG" "scheduler delete-schedule"

# SSM timeout leaves the independent cloud stop schedules in place and reports failure.
export MOCK_APP_STATE=stopped MOCK_ES_STATE=stopped MOCK_SSM_TIMEOUT=true MOCK_SCHEDULE_EXISTS=false
run_script timeout "$repo_root/scripts/lab-start.sh"
[[ $RUN_STATUS -ne 0 ]] || fail "timeout unexpectedly succeeded"
assert_contains "$MOCK_AWS_LOG" "scheduler create-schedule"
assert_not_contains "$MOCK_AWS_LOG" "ssm send-command"
assert_contains "$test_dir/timeout.err" "SSM did not become Online"
unset MOCK_SSM_TIMEOUT

# A partial startup health failure is reported while the other target completes.
export MOCK_APP_STATE=stopped MOCK_ES_STATE=stopped MOCK_SCHEDULE_EXISTS=true MOCK_PARTIAL_FAILURE=true
run_script partial_start "$repo_root/scripts/lab-start.sh"
[[ $RUN_STATUS -ne 0 ]] || fail "partial startup failure unexpectedly succeeded"
assert_contains "$MOCK_AWS_LOG" "ec2 start-instances --instance-ids i-0ae38585502b57a05"
assert_contains "$MOCK_AWS_LOG" "ec2 start-instances --instance-ids i-0123456789abcdef0"
assert_contains "$test_dir/partial_start.out" "Application instance and required services are healthy"
assert_contains "$test_dir/partial_start.err" "elasticsearch StartAndHealth failed"
unset MOCK_PARTIAL_FAILURE

# An EC2 API failure is isolated and leaves the preinstalled shutdown schedule in AWS.
export MOCK_APP_STATE=stopped MOCK_ES_STATE=stopped MOCK_SCHEDULE_EXISTS=true MOCK_START_FAILURE=true
run_script api_failure "$repo_root/scripts/lab-start.sh"
[[ $RUN_STATUS -ne 0 ]] || fail "EC2 API failure unexpectedly succeeded"
assert_contains "$MOCK_AWS_LOG" "scheduler update-schedule"
assert_contains "$test_dir/api_failure.err" "Simulated StartInstances failure"
unset MOCK_START_FAILURE

# Explicit extension updates all existing schedules without starting an instance.
export MOCK_SCHEDULE_EXISTS=true
MOCK_OLD_DEADLINE=$(date -u -d '+8 hours' +%Y-%m-%dT%H:%M:%S)
export MOCK_OLD_DEADLINE
run_script extend "$repo_root/scripts/lab-start.sh" --extend-hours 4
[[ $RUN_STATUS -eq 0 ]] || fail "extension returned $RUN_STATUS"
assert_contains "$MOCK_AWS_LOG" "scheduler update-schedule"
assert_not_contains "$MOCK_AWS_LOG" "ec2 start-instances"
extended_expression=$(grep 'scheduler update-schedule.*platform-engineering-lab-application-stop' "$MOCK_AWS_LOG" | sed -E 's/.*--schedule-expression at\(([^)]*)\).*/\1/')
extended_epoch=$(date -u -d "$extended_expression UTC" +%s)
old_epoch=$(date -u -d "$MOCK_OLD_DEADLINE UTC" +%s)
(( extended_epoch - old_epoch == 14400 )) || fail "extension did not add four hours"

# A graceful-stop failure is isolated: the healthy target stops, the failed target does not.
export MOCK_APP_STATE=running MOCK_ES_STATE=running MOCK_PARTIAL_FAILURE=true
run_script partial "$repo_root/scripts/lab-stop.sh"
[[ $RUN_STATUS -ne 0 ]] || fail "partial failure unexpectedly succeeded"
assert_contains "$MOCK_AWS_LOG" "ec2 stop-instances --instance-ids i-0ae38585502b57a05"
assert_not_contains "$MOCK_AWS_LOG" "ec2 stop-instances --instance-ids i-0123456789abcdef0"
assert_contains "$test_dir/partial.err" "Not issuing EC2 stop"
unset MOCK_PARTIAL_FAILURE

# Elasticsearch may be absent before its reviewed Terraform apply; application lifecycle still works.
export MOCK_MISSING_ES=true MOCK_APP_STATE=stopped MOCK_SCHEDULE_EXISTS=false
run_script missing_es "$repo_root/scripts/lab-start.sh"
[[ $RUN_STATUS -eq 0 ]] || fail "missing-Elasticsearch start returned $RUN_STATUS"
assert_contains "$test_dir/missing_es.out" "Elasticsearch instance is not provisioned"
assert_contains "$MOCK_AWS_LOG" "ec2 start-instances --instance-ids i-0ae38585502b57a05"
assert_not_contains "$MOCK_AWS_LOG" "i-0123456789abcdef0"
unset MOCK_MISSING_ES

# The four-hour guard is an AWS one-time schedule, not a workstation sleep/background process.
assert_contains "$test_dir/start.aws.log" "--action-after-completion DELETE"
assert_contains "$test_dir/start.aws.log" "--schedule-expression at("
if rg -n 'sleep[[:space:]]+(14400|4h)|nohup|disown' "$repo_root/scripts/lab-start.sh" "$repo_root/scripts/lib/lab-lifecycle-common.sh" >/dev/null; then
  fail "found a laptop-dependent timeout implementation"
fi

echo "PASS: start, stop, timeout, extension, partial failure, missing Elasticsearch, and independent shutdown safeguards"
