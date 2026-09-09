#!/usr/bin/env bash

set -euo pipefail

test_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd -P)"
runner_source="$(cd "$test_dir/.." >/dev/null 2>&1 && pwd -P)/scripts/tf_runner.sh"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/tf-op-test.XXXXXX")"
runner="$scratch/tf_runner.sh"
fake_bin="$scratch/bin"
root="$scratch/root with spaces"
workspace_file="$scratch/workspace"
terraform_log="$scratch/terraform.log"
stdout_file="$scratch/stdout"
stderr_file="$scratch/stderr"
pass_count=0

cleanup() {
  rm -rf "$scratch"
}
trap cleanup EXIT

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  if [ -s "$stdout_file" ]; then
    printf '%s\n' '--- stdout ---' >&2
    sed -n '1,160p' "$stdout_file" >&2
  fi
  if [ -s "$stderr_file" ]; then
    printf '%s\n' '--- stderr ---' >&2
    sed -n '1,200p' "$stderr_file" >&2
  fi
  exit 1
}

pass() {
  pass_count=$((pass_count + 1))
  printf 'ok %d - %s\n' "$pass_count" "$1"
}

assert_eq() {
  local expected="$1"
  local actual="$2"
  local label="$3"

  [ "$expected" = "$actual" ] || fail "$label: expected '$expected', got '$actual'"
}

assert_file() {
  local file="$1"
  local label="$2"
  [ -f "$file" ] || fail "$label: file not found: $file"
}

assert_no_file() {
  local file="$1"
  local label="$2"
  [ ! -e "$file" ] || fail "$label: unexpected path exists: $file"
}

run_ok() {
  : >"$stdout_file"
  : >"$stderr_file"
  "$@" >"$stdout_file" 2>"$stderr_file" || fail "command unexpectedly failed: $*"
}

run_fail() {
  : >"$stdout_file"
  : >"$stderr_file"
  if "$@" >"$stdout_file" 2>"$stderr_file"; then
    fail "command unexpectedly succeeded: $*"
  fi
}

json_value() {
  local expression="$1"
  jq -r "$expression" "$stdout_file"
}

test_sha256() {
  local file="$1"

  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$file" | awk '{print $1}'
  else
    sha256sum "$file" | awk '{print $1}'
  fi
}

new_plan() {
  local mode="$1"
  shift

  run_ok env \
    FAKE_TF_MODE="$mode" \
    FAKE_TF_WORKSPACE_FILE="$workspace_file" \
    FAKE_TF_LOG="$terraform_log" \
    PATH="$fake_bin:$PATH" \
    "$runner" plan --repo "$root" --workspace dev "$@"
  json_value '.plan_id'
}

mkdir -p "$fake_bin" "$root"
cp "$runner_source" "$runner"
chmod +x "$runner"
printf '%s\n' 'dev' >"$workspace_file"
: >"$terraform_log"
: >"$root/main.tf"
printf '%s\n' 'name = "fixture"' >"$root/vars file.tfvars"

cat >"$fake_bin/terraform" <<'FAKE_TERRAFORM'
#!/usr/bin/env bash
set -euo pipefail

command_name="${1:-}"
[ -n "$command_name" ] || exit 64
shift

{
  printf '%s' "$command_name"
  for argument in "$@"; do
    printf ' <%s>' "$argument"
  done
  printf '\n'
} >>"$FAKE_TF_LOG"

case "$command_name" in
  init)
    exit 0
    ;;
  workspace)
    operation="${1:-}"
    shift || true
    case "$operation" in
      show)
        cat "$FAKE_TF_WORKSPACE_FILE"
        ;;
      select)
        workspace_name="${1:-}"
        if [ "$workspace_name" = "-or-create" ]; then
          workspace_name="${2:-}"
          printf '%s\n' "$workspace_name" >"$FAKE_TF_WORKSPACE_FILE"
        elif [ "$workspace_name" = "missing" ]; then
          printf '%s\n' 'Workspace does not exist' >&2
          exit 1
        else
          printf '%s\n' "$workspace_name" >"$FAKE_TF_WORKSPACE_FILE"
        fi
        ;;
      new)
        workspace_name="${1:-}"
        printf '%s\n' "$workspace_name" >"$FAKE_TF_WORKSPACE_FILE"
        ;;
      *) exit 64 ;;
    esac
    ;;
  validate)
    if [ "${FAKE_VALIDATE_FAIL:-0}" = 1 ]; then
      printf '%s\n' 'fixture validation failure' >&2
      exit 1
    fi
    ;;
  plan)
    [ -z "${TF_CLI_ARGS+x}" ] || { printf '%s\n' 'TF_CLI_ARGS leaked' >&2; exit 65; }
    [ -z "${TF_CLI_ARGS_plan+x}" ] || { printf '%s\n' 'TF_CLI_ARGS_plan leaked' >&2; exit 65; }
    [ -z "${TF_WORKSPACE+x}" ] || { printf '%s\n' 'TF_WORKSPACE leaked' >&2; exit 65; }
    [ -z "${TF_LOG+x}" ] || { printf '%s\n' 'TF_LOG leaked' >&2; exit 65; }
    [ -z "${TF_LOG_PATH+x}" ] || { printf '%s\n' 'TF_LOG_PATH leaked' >&2; exit 65; }

    output_path=""
    seen_var_file=""
    for argument in "$@"; do
      case "$argument" in
        -out=*) output_path="${argument#-out=}" ;;
        -var-file=*) seen_var_file="${argument#-var-file=}" ;;
        -destroy | -refresh-only | -target=* | -replace=* | -invoke=*)
          printf '%s\n' "unsafe plan argument: $argument" >&2
          exit 66
          ;;
      esac
    done
    [ -n "$output_path" ] || { printf '%s\n' 'saved-plan path missing' >&2; exit 67; }
    if [ -n "${FAKE_EXPECT_VAR_FILE:-}" ] && [ "$seen_var_file" != "$FAKE_EXPECT_VAR_FILE" ]; then
      printf '%s\n' "wrong var file: $seen_var_file" >&2
      exit 68
    fi
    if [ "${FAKE_PLAN_FAIL:-0}" = 1 ]; then
      printf '%s\n' 'fixture plan failure' >&2
      exit 1
    fi
    printf '%s\n' "${FAKE_TF_MODE:-create}" >"$output_path"
    if [ "${FAKE_TF_MODE:-create}" = "no-change" ]; then
      exit 0
    fi
    exit 2
    ;;
  show)
    format="${1:-}"
    plan_path="${2:-}"
    mode="$(sed -n '1p' "$plan_path")"
    if [ "$format" = "-no-color" ]; then
      printf 'Review for %s: sensitive_value = (sensitive value)\n' "$mode"
      exit 0
    fi
    [ "$format" = "-json" ] || exit 64
    if [ "${FAKE_SHOW_FORMAT_V2:-0}" = 1 ]; then
      cat <<'JSON'
{"format_version":"2.0","terraform_version":"2.0.0","applyable":true,"complete":true,"errored":false,"resource_changes":[{"address":"terraform_data.future","mode":"managed","type":"terraform_data","change":{"actions":["create"]}}],"output_changes":{},"resource_drift":[],"checks":[]}
JSON
      exit 0
    fi
    case "$mode" in
      create)
        cat <<'JSON'
{"format_version":"1.2","terraform_version":"1.14.9","applyable":true,"complete":true,"errored":false,"resource_changes":[{"address":"terraform_data.example","mode":"managed","type":"terraform_data","provider_name":"terraform.io/builtin/terraform","change":{"actions":["create"],"before":null,"after":{"input":{"password":"TOP_SECRET"}},"after_sensitive":{"input":{"password":true}}}}],"output_changes":{},"resource_drift":[],"checks":[]}
JSON
        ;;
      destructive)
        cat <<'JSON'
{"format_version":"1.2","terraform_version":"1.14.9","applyable":true,"complete":true,"errored":false,"resource_changes":[{"address":"terraform_data.replaced","mode":"managed","type":"terraform_data","action_reason":"replace_because_cannot_update","change":{"actions":["delete","create"],"replace_paths":[["input"]]}},{"address":"terraform_data.removed","mode":"managed","type":"terraform_data","change":{"actions":["delete"]}}],"output_changes":{},"resource_drift":[],"checks":[]}
JSON
        ;;
      move-import)
        cat <<'JSON'
{"format_version":"1.2","terraform_version":"1.14.9","applyable":true,"complete":true,"errored":false,"resource_changes":[{"address":"terraform_data.new","previous_address":"terraform_data.old","mode":"managed","type":"terraform_data","change":{"actions":["update"]}},{"address":"terraform_data.imported","mode":"managed","type":"terraform_data","change":{"actions":["no-op"],"importing":{"id":"example-id"}}}],"output_changes":{"result":{"actions":["update"],"before_sensitive":false,"after_sensitive":true}},"resource_drift":[{"address":"terraform_data.drifted","mode":"managed","type":"terraform_data","change":{"actions":["update"]}}],"checks":[{"status":"pass"},{"status":"unknown"}]}
JSON
        ;;
      unknown)
        cat <<'JSON'
{"format_version":"1.2","terraform_version":"1.14.9","applyable":true,"complete":true,"errored":false,"resource_changes":[{"address":"terraform_data.future","mode":"managed","type":"terraform_data","change":{"actions":["future-action"]}}],"output_changes":{},"resource_drift":[],"checks":[]}
JSON
        ;;
      action)
        cat <<'JSON'
{"format_version":"1.2","terraform_version":"1.14.9","applyable":true,"complete":true,"errored":false,"resource_changes":[],"output_changes":{},"resource_drift":[],"checks":[],"action_invocations":[{"address":"action.example_restart.service","type":"example_restart","name":"service","provider_name":"registry.example.com/example/example","config_values":{"token":"TOP_ACTION_SECRET"},"config_sensitive":{"token":true},"lifecycle_action_trigger":{"triggering_resource_address":"example_service.main","action_trigger_event":"after_update","action_trigger_block_index":0,"actions_list_index":0}}]}
JSON
        ;;
      format-v2)
        cat <<'JSON'
{"format_version":"2.0","terraform_version":"2.0.0","applyable":true,"complete":true,"errored":false,"resource_changes":[{"address":"terraform_data.future","mode":"managed","type":"terraform_data","change":{"actions":["create"]}}],"output_changes":{},"resource_drift":[],"checks":[]}
JSON
        ;;
      no-change)
        cat <<'JSON'
{"format_version":"1.2","terraform_version":"1.14.9","applyable":false,"complete":true,"errored":false,"resource_changes":[{"address":"terraform_data.example","mode":"managed","type":"terraform_data","change":{"actions":["no-op"]}}],"output_changes":{},"resource_drift":[],"checks":[]}
JSON
        ;;
      *)
        printf '%s\n' "unknown fixture mode: $mode" >&2
        exit 69
        ;;
    esac
    ;;
  apply)
    [ -z "${TF_CLI_ARGS+x}" ] || { printf '%s\n' 'TF_CLI_ARGS leaked' >&2; exit 65; }
    [ -z "${TF_CLI_ARGS_apply+x}" ] || { printf '%s\n' 'TF_CLI_ARGS_apply leaked' >&2; exit 65; }
    [ -z "${TF_WORKSPACE+x}" ] || { printf '%s\n' 'TF_WORKSPACE leaked' >&2; exit 65; }
    if [ "${FAKE_APPLY_FAIL:-0}" = 1 ]; then
      printf '%s\n' 'fixture apply failure' >&2
      exit 1
    fi
    printf '%s\n' 'Apply complete! Resources: 1 added, 0 changed, 0 destroyed.'
    ;;
  *)
    printf '%s\n' "unsupported fake command: $command_name" >&2
    exit 64
    ;;
esac
FAKE_TERRAFORM
chmod +x "$fake_bin/terraform"

bash -n "$runner" || fail "runner is not valid Bash"
pass "runner parses as Bash"

run_ok "$runner" --help
grep -Fq -- '--allow-destructive' "$stdout_file" || fail "help omits destructive approval"
grep -Fq -- '--allow-actions' "$stdout_file" || fail "help omits provider-action approval"
pass "help documents the guarded interface"

run_fail env PATH="$fake_bin:$PATH" "$runner" plan --repo "$root" --workspace
grep -Fq -- '--workspace requires a non-empty value' "$stderr_file" || fail "missing option value is not diagnosed"
pass "missing option values fail closed"

printf '%s\n' 'default' >"$workspace_file"
run_ok env FAKE_TF_WORKSPACE_FILE="$workspace_file" FAKE_TF_LOG="$terraform_log" PATH="$fake_bin:$PATH" \
  "$runner" init --repo "$root" --workspace dev
assert_eq "dev" "$(json_value '.workspace')" "selected workspace"
assert_eq "false" "$(json_value '.created_workspace')" "existing workspace marker"
pass "init selects and verifies an existing workspace"

printf '%s\n' 'default' >"$workspace_file"
run_fail env FAKE_TF_WORKSPACE_FILE="$workspace_file" FAKE_TF_LOG="$terraform_log" PATH="$fake_bin:$PATH" \
  "$runner" init --repo "$root" --workspace missing
assert_eq "default" "$(sed -n '1p' "$workspace_file")" "workspace after refused creation"
pass "init refuses implicit workspace creation"

run_ok env FAKE_TF_WORKSPACE_FILE="$workspace_file" FAKE_TF_LOG="$terraform_log" PATH="$fake_bin:$PATH" \
  "$runner" init --repo "$root" --workspace missing --create-workspace
assert_eq "missing" "$(json_value '.workspace')" "created workspace"
assert_eq "true" "$(json_value '.created_workspace')" "created workspace marker"
pass "init creates a workspace only with the explicit flag"

printf '%s\n' 'dev' >"$workspace_file"
expected_var_file="$(cd "$root" >/dev/null 2>&1 && pwd -P)/vars file.tfvars"
run_ok env \
  FAKE_TF_MODE=create \
  FAKE_EXPECT_VAR_FILE="$expected_var_file" \
  FAKE_TF_WORKSPACE_FILE="$workspace_file" \
  FAKE_TF_LOG="$terraform_log" \
  TF_CLI_ARGS=-destroy \
  TF_CLI_ARGS_plan=-destroy \
  TF_WORKSPACE=wrong \
  TF_LOG=TRACE \
  TF_LOG_PATH="$scratch/leaked.log" \
  PATH="$fake_bin:$PATH" \
  "$runner" plan --repo "$root" --workspace dev --var-file "vars file.tfvars"
create_plan_id="$(json_value '.plan_id')"
create_plan_dir="$root/.terraform/tf-op/plans/$create_plan_id"
assert_eq "1" "$(json_value '.summary.add')" "create count"
assert_eq "false" "$(json_value '.requires_extra_approval')" "create safety gate"
assert_eq "$expected_var_file" "$(json_value '.var_file')" "canonical var file"
assert_file "$create_plan_dir/plan.tfplan" "saved plan"
assert_file "$create_plan_dir/review.txt" "review plan"
if grep -Fq 'TOP_SECRET' "$stdout_file"; then
  fail "raw sensitive plan value leaked into summary"
fi
pass "plan is saved, summarized, redacted, and immune to CLI argument injection"
assert_no_file "$scratch/leaked.log" "Terraform debug log"

run_ok env FAKE_TF_WORKSPACE_FILE="$workspace_file" FAKE_TF_LOG="$terraform_log" PATH="$fake_bin:$PATH" \
  "$runner" inspect --repo "$root" --plan-id "$create_plan_id"
assert_eq "$create_plan_id" "$(json_value '.plan_id')" "inspected plan ID"
pass "inspect verifies and returns saved-plan metadata"

run_fail env FAKE_TF_WORKSPACE_FILE="$workspace_file" FAKE_TF_LOG="$terraform_log" PATH="$fake_bin:$PATH" \
  "$runner" apply --repo "$root" --workspace dev --plan-id "$create_plan_id"
grep -Fq -- '--approve is required' "$stderr_file" || fail "missing approval was not diagnosed"
pass "apply requires a plan-specific approval token"

printf '%s\n' 'wrong' >"$workspace_file"
run_fail env FAKE_TF_WORKSPACE_FILE="$workspace_file" FAKE_TF_LOG="$terraform_log" PATH="$fake_bin:$PATH" \
  "$runner" apply --repo "$root" --workspace dev --plan-id "$create_plan_id" --approve "$create_plan_id"
grep -Fq 'Workspace mismatch' "$stderr_file" || fail "workspace mismatch was not diagnosed"
printf '%s\n' 'dev' >"$workspace_file"
pass "apply rejects an active-workspace mismatch"

printf '%s\n' 'tamper' >>"$create_plan_dir/plan.tfplan"
run_fail env FAKE_TF_WORKSPACE_FILE="$workspace_file" FAKE_TF_LOG="$terraform_log" PATH="$fake_bin:$PATH" \
  "$runner" apply --repo "$root" --workspace dev --plan-id "$create_plan_id" --approve "$create_plan_id"
grep -Fq 'hash mismatch' "$stderr_file" || fail "tampered plan was not diagnosed"
pass "apply rejects a modified saved plan"

tampered_hash="$(test_sha256 "$create_plan_dir/plan.tfplan")"
jq --arg tampered_hash "$tampered_hash" '.artifacts.plan_sha256 = $tampered_hash' \
  "$create_plan_dir/summary.json" >"$create_plan_dir/summary.tmp"
mv "$create_plan_dir/summary.tmp" "$create_plan_dir/summary.json"
run_fail env FAKE_TF_WORKSPACE_FILE="$workspace_file" FAKE_TF_LOG="$terraform_log" PATH="$fake_bin:$PATH" \
  "$runner" inspect --repo "$root" --plan-id "$create_plan_id"
grep -Fq 'Plan ID does not match' "$stderr_file" || fail "plan replacement with edited metadata was not diagnosed"
pass "the approved plan ID is cryptographically bound to the plan binary"

rm -rf "$create_plan_dir"
review_plan_id="$(new_plan create)"
review_plan_dir="$root/.terraform/tf-op/plans/$review_plan_id"
printf '%s\n' 'tampered review' >>"$review_plan_dir/review.txt"
run_fail env FAKE_TF_WORKSPACE_FILE="$workspace_file" FAKE_TF_LOG="$terraform_log" PATH="$fake_bin:$PATH" \
  "$runner" inspect --repo "$root" --plan-id "$review_plan_id"
grep -Fq 'review hash mismatch' "$stderr_file" || fail "tampered review was not diagnosed"
rm -rf "$review_plan_dir"
pass "inspect rejects a modified human review"

format_apply_plan_id="$(new_plan create)"
run_fail env FAKE_SHOW_FORMAT_V2=1 FAKE_TF_WORKSPACE_FILE="$workspace_file" FAKE_TF_LOG="$terraform_log" PATH="$fake_bin:$PATH" \
  "$runner" apply --repo "$root" --workspace dev --plan-id "$format_apply_plan_id" --approve "$format_apply_plan_id"
grep -Fq 'supported format' "$stderr_file" || fail "apply-time plan format change was not diagnosed"
assert_eq "planned" "$(jq -r '.status' "$root/.terraform/tf-op/plans/$format_apply_plan_id/summary.json")" "format-rejected plan status"
run_ok env FAKE_TF_WORKSPACE_FILE="$workspace_file" FAKE_TF_LOG="$terraform_log" PATH="$fake_bin:$PATH" \
  "$runner" discard --repo "$root" --plan-id "$format_apply_plan_id"
pass "apply revalidates the plan format before consuming approval"

create_plan_id="$(new_plan create)"
create_plan_dir="$root/.terraform/tf-op/plans/$create_plan_id"
run_ok env \
  FAKE_TF_WORKSPACE_FILE="$workspace_file" \
  FAKE_TF_LOG="$terraform_log" \
  TF_CLI_ARGS_apply=-destroy \
  TF_WORKSPACE=wrong \
  PATH="$fake_bin:$PATH" \
  "$runner" apply --repo "$root" --workspace dev --plan-id "$create_plan_id" --approve "$create_plan_id"
assert_eq "applied" "$(json_value '.status')" "apply status"
receipt_path="$(json_value '.artifacts.receipt_path')"
assert_file "$receipt_path" "apply receipt"
assert_no_file "$create_plan_dir" "consumed successful plan"
pass "apply uses the reviewed plan, writes a receipt, and removes sensitive plan artifacts"

destructive_plan_id="$(new_plan destructive)"
destructive_plan_dir="$root/.terraform/tf-op/plans/$destructive_plan_id"
run_ok env FAKE_TF_WORKSPACE_FILE="$workspace_file" FAKE_TF_LOG="$terraform_log" PATH="$fake_bin:$PATH" \
  "$runner" inspect --repo "$root" --plan-id "$destructive_plan_id"
assert_eq "2" "$(json_value '.summary.destroy')" "destroy count"
assert_eq "1" "$(json_value '.summary.replace')" "replacement count"
assert_eq "true" "$(json_value '.requires_extra_approval')" "destructive safety gate"
run_fail env FAKE_TF_WORKSPACE_FILE="$workspace_file" FAKE_TF_LOG="$terraform_log" PATH="$fake_bin:$PATH" \
  "$runner" apply --repo "$root" --workspace dev --plan-id "$destructive_plan_id" --approve "$destructive_plan_id"
grep -Fq -- '--allow-destructive' "$stderr_file" || fail "destructive approval was not required"
assert_file "$destructive_plan_dir/plan.tfplan" "blocked destructive plan"
run_ok env FAKE_TF_WORKSPACE_FILE="$workspace_file" FAKE_TF_LOG="$terraform_log" PATH="$fake_bin:$PATH" \
  "$runner" apply --repo "$root" --workspace dev --plan-id "$destructive_plan_id" --approve "$destructive_plan_id" --allow-destructive "$destructive_plan_id"
assert_eq "applied" "$(json_value '.status')" "destructive apply status"
pass "deletes and replacements require a second matching approval token"

move_plan_id="$(new_plan move-import)"
run_ok env FAKE_TF_WORKSPACE_FILE="$workspace_file" FAKE_TF_LOG="$terraform_log" PATH="$fake_bin:$PATH" \
  "$runner" inspect --repo "$root" --plan-id "$move_plan_id"
assert_eq "1" "$(json_value '.summary.import')" "import count"
assert_eq "1" "$(json_value '.summary.move')" "move count"
assert_eq "1" "$(json_value '.summary.output_changes')" "output count"
assert_eq "1" "$(json_value '.summary.drift')" "drift count"
assert_eq "1" "$(json_value '.checks.pass')" "passing check count"
assert_eq "1" "$(json_value '.checks.unknown')" "unknown check count"
run_ok env FAKE_TF_WORKSPACE_FILE="$workspace_file" FAKE_TF_LOG="$terraform_log" PATH="$fake_bin:$PATH" \
  "$runner" discard --repo "$root" --plan-id "$move_plan_id"
assert_no_file "$root/.terraform/tf-op/plans/$move_plan_id" "discarded plan"
pass "imports, outputs, drift, checks, and discard are represented safely"

unknown_plan_id="$(new_plan unknown)"
run_ok env FAKE_TF_WORKSPACE_FILE="$workspace_file" FAKE_TF_LOG="$terraform_log" PATH="$fake_bin:$PATH" \
  "$runner" inspect --repo "$root" --plan-id "$unknown_plan_id"
assert_eq "true" "$(json_value '.has_unknown_actions')" "unknown action marker"
assert_eq "true" "$(json_value '.requires_extra_approval')" "unknown action safety gate"
run_ok env FAKE_TF_WORKSPACE_FILE="$workspace_file" FAKE_TF_LOG="$terraform_log" PATH="$fake_bin:$PATH" \
  "$runner" discard --repo "$root" --plan-id "$unknown_plan_id"
pass "future or unknown Terraform actions fail into the stricter gate"

action_plan_id="$(new_plan action)"
action_plan_dir="$root/.terraform/tf-op/plans/$action_plan_id"
run_ok env FAKE_TF_WORKSPACE_FILE="$workspace_file" FAKE_TF_LOG="$terraform_log" PATH="$fake_bin:$PATH" \
  "$runner" inspect --repo "$root" --plan-id "$action_plan_id"
assert_eq "1" "$(json_value '.summary.action_invocations')" "provider action count"
assert_eq "true" "$(json_value '.requires_action_approval')" "provider action gate"
assert_eq "false" "$(json_value '.requires_destructive_approval')" "provider action destructive gate"
assert_eq "action.example_restart.service" "$(json_value '.action_invocations[0].address')" "provider action address"
assert_eq "example_service.main" "$(json_value '.action_invocations[0].trigger.triggering_resource_address')" "provider action trigger"
if grep -Fq 'TOP_ACTION_SECRET' "$stdout_file"; then
  fail "provider action configuration leaked into summary"
fi
run_fail env FAKE_TF_WORKSPACE_FILE="$workspace_file" FAKE_TF_LOG="$terraform_log" PATH="$fake_bin:$PATH" \
  "$runner" apply --repo "$root" --workspace dev --plan-id "$action_plan_id" --approve "$action_plan_id"
grep -Fq -- '--allow-actions' "$stderr_file" || fail "provider action approval was not required"
assert_file "$action_plan_dir/plan.tfplan" "blocked provider-action plan"
run_ok env FAKE_TF_WORKSPACE_FILE="$workspace_file" FAKE_TF_LOG="$terraform_log" PATH="$fake_bin:$PATH" \
  "$runner" apply --repo "$root" --workspace dev --plan-id "$action_plan_id" --approve "$action_plan_id" --allow-actions "$action_plan_id"
assert_eq "applied" "$(json_value '.status')" "provider action apply status"
pass "provider action invocations are redacted, surfaced, and separately approved"

run_fail env FAKE_TF_MODE=format-v2 FAKE_TF_WORKSPACE_FILE="$workspace_file" FAKE_TF_LOG="$terraform_log" PATH="$fake_bin:$PATH" \
  "$runner" plan --repo "$root" --workspace dev
grep -Fq 'unsupported-format plan' "$stderr_file" || fail "unsupported plan format was not diagnosed"
if find "$root/.terraform/tf-op/plans" -maxdepth 1 -name '.pending.*' -print | grep -q .; then
  fail "failed plan left a pending artifact"
fi
pass "unsupported plan-format major versions are rejected and cleaned up"

run_fail env FAKE_VALIDATE_FAIL=1 FAKE_TF_MODE=create FAKE_TF_WORKSPACE_FILE="$workspace_file" FAKE_TF_LOG="$terraform_log" PATH="$fake_bin:$PATH" \
  "$runner" plan --repo "$root" --workspace dev
grep -Fq 'terraform validate failed' "$stderr_file" || fail "validation failure was not diagnosed"
if find "$root/.terraform/tf-op/plans" -maxdepth 1 -name '.pending.*' -print | grep -q .; then
  fail "validation failure left a pending artifact"
fi
pass "validation failures abort planning and clean temporary artifacts"

if command -v git >/dev/null 2>&1; then
  git_root="$scratch/git root"
  mkdir -p "$git_root"
  git -C "$git_root" init -q
  : >"$git_root/main.tf"
  run_fail env FAKE_TF_MODE=create FAKE_TF_WORKSPACE_FILE="$workspace_file" FAKE_TF_LOG="$terraform_log" PATH="$fake_bin:$PATH" \
    "$runner" plan --repo "$git_root" --workspace dev
  grep -Fq 'Git-visible path' "$stderr_file" || fail "Git-visible artifact path was not diagnosed"
  assert_no_file "$git_root/.terraform/tf-op" "Git-visible artifact directory"
  pass "Git-visible plan artifacts are refused"
fi

no_change_plan_id="$(new_plan no-change)"
run_ok env FAKE_TF_WORKSPACE_FILE="$workspace_file" FAKE_TF_LOG="$terraform_log" PATH="$fake_bin:$PATH" \
  "$runner" inspect --repo "$root" --plan-id "$no_change_plan_id"
assert_eq "false" "$(json_value '.has_changes')" "no-change marker"
run_fail env FAKE_TF_WORKSPACE_FILE="$workspace_file" FAKE_TF_LOG="$terraform_log" PATH="$fake_bin:$PATH" \
  "$runner" apply --repo "$root" --workspace dev --plan-id "$no_change_plan_id" --approve "$no_change_plan_id"
grep -Fq 'empty, incomplete, errored, or not applyable' "$stderr_file" || fail "empty apply was not rejected"
run_ok env FAKE_TF_WORKSPACE_FILE="$workspace_file" FAKE_TF_LOG="$terraform_log" PATH="$fake_bin:$PATH" \
  "$runner" discard --repo "$root" --plan-id "$no_change_plan_id"
pass "no-change plans cannot be applied"

failed_plan_id="$(new_plan create)"
failed_plan_dir="$root/.terraform/tf-op/plans/$failed_plan_id"
run_fail env FAKE_APPLY_FAIL=1 FAKE_TF_WORKSPACE_FILE="$workspace_file" FAKE_TF_LOG="$terraform_log" PATH="$fake_bin:$PATH" \
  "$runner" apply --repo "$root" --workspace dev --plan-id "$failed_plan_id" --approve "$failed_plan_id"
assert_eq "failed" "$(jq -r '.status' "$failed_plan_dir/summary.json")" "failed plan status"
assert_file "$(jq -r '.artifacts.apply_log_path' "$failed_plan_dir/summary.json")" "failed apply log"
run_fail env FAKE_TF_WORKSPACE_FILE="$workspace_file" FAKE_TF_LOG="$terraform_log" PATH="$fake_bin:$PATH" \
  "$runner" apply --repo "$root" --workspace dev --plan-id "$failed_plan_id" --approve "$failed_plan_id"
grep -Fq "status 'failed'" "$stderr_file" || fail "failed plan reuse was not rejected"
pass "a failed apply consumes the plan and retry is rejected"

printf '1..%d\n' "$pass_count"
