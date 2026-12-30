#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCRIPT="$ROOT/scripts/aws-s3-decommission.sh"
TEST_TMP="$(mktemp -d)"
trap 'rm -rf "$TEST_TMP"' EXIT
mkdir -p "$TEST_TMP/bin" "$TEST_TMP/state"
export PATH="$TEST_TMP/bin:$PATH"
export XDG_STATE_HOME="$TEST_TMP/state"
export AWS_PROFILE=personal
export FAKE_AWS_LOG="$TEST_TMP/aws.log"

cat >"$TEST_TMP/bin/op" <<'STUB'
#!/usr/bin/env bash
printf 'AKIAFAKEFORTESTONLY\n'
STUB

cat >"$TEST_TMP/bin/date" <<'STUB'
#!/usr/bin/env bash
if [[ "$*" == *"-d"* ]]; then
  printf '1790000000\n'
else
  printf '1790000100\n'
fi
STUB

cat >"$TEST_TMP/bin/aws" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$FAKE_AWS_LOG"
case "$1 $2" in
  "sts get-caller-identity")
    printf '{"Account":"%s","Arn":"arn:aws:iam::%s:user/tester","UserId":"AIDATEST"}\n' "${FAKE_ACCOUNT:-036785638465}" "${FAKE_ACCOUNT:-036785638465}"
    ;;
  "configure get") printf 'us-east-1\n' ;;
  "iam simulate-principal-policy")
    printf '{"EvaluationResults":[{"EvalActionName":"test","EvalDecision":"allowed"}]}\n'
    ;;
  "iam get-access-key-last-used") printf '{"UserName":"Longhorn"}\n' ;;
  "s3api get-bucket-location") printf '{"LocationConstraint":null}\n' ;;
  "s3api list-object-versions") printf '{"Versions":[],"DeleteMarkers":[]}\n' ;;
  "dynamodb describe-table") printf '{"Table":{"TableName":"infra-terraform-lock-table"}}\n' ;;
  "s3api delete-bucket"|"s3api delete-objects"|"dynamodb delete-table"|"dynamodb wait"|"iam update-access-key"|"iam delete-access-key") printf '{}\n' ;;
  *) printf 'unexpected fake aws call: %s\n' "$*" >&2; exit 99 ;;
esac
STUB
chmod +x "$TEST_TMP/bin/aws" "$TEST_TMP/bin/date" "$TEST_TMP/bin/op"

failures=0
run_test() {
  local name="$1"
  shift
  if "$@"; then
    printf 'PASS %s\n' "$name"
  else
    printf 'FAIL %s\n' "$name" >&2
    failures=$((failures + 1))
  fi
}

rejects_wrong_account() {
  local rc=0
  FAKE_ACCOUNT=999999999999 "$SCRIPT" --dry-run >"$TEST_TMP/wrong-account.out" 2>&1 || rc=$?
  [[ "$rc" -ne 0 ]] && grep -q 'conta AWS inesperada' "$TEST_TMP/wrong-account.out"
}

execute_requires_successful_prior_dry_run() {
  local rc=0
  : >"$FAKE_AWS_LOG"
  "$SCRIPT" --execute >"$TEST_TMP/no-receipt.out" 2>&1 || rc=$?
  [[ "$rc" -ne 0 ]] || return 1
  grep -q 'dry-run' "$TEST_TMP/no-receipt.out" || return 1
  ! grep -Eq 'delete-bucket|delete-objects|delete-table|update-access-key|delete-access-key' "$FAKE_AWS_LOG"
}

successful_dry_run_unlocks_only_fixed_scope() {
  : >"$FAKE_AWS_LOG"
  "$SCRIPT" --dry-run >"$TEST_TMP/dry-run.out" 2>&1 || return 1
  grep -q 'dry-run concluido' "$TEST_TMP/dry-run.out" || return 1
  [[ -f "$XDG_STATE_HOME/infra-iac/aws-s3-decommission-dry-run.json" ]] || return 1
  "$SCRIPT" --execute >"$TEST_TMP/execute.out" 2>&1 || return 1
  grep -q 'delete-bucket --bucket infra-terraform-state-seila' "$FAKE_AWS_LOG" || return 1
  grep -q 'delete-bucket --bucket backup-longhorn-k3s' "$FAKE_AWS_LOG" || return 1
  grep -q 'delete-table --table-name infra-terraform-lock-table' "$FAKE_AWS_LOG" || return 1
  ! grep -Eq 'postgres-backup-seila|meu-bucket-de-backup' "$FAKE_AWS_LOG"
}

run_test rejects_wrong_account rejects_wrong_account
run_test execute_requires_successful_prior_dry_run execute_requires_successful_prior_dry_run
run_test successful_dry_run_unlocks_only_fixed_scope successful_dry_run_unlocks_only_fixed_scope

(( failures == 0 ))
