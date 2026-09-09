#!/usr/bin/env bash

set -euo pipefail

test_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd -P)"
runner="$(cd "$test_dir/.." >/dev/null 2>&1 && pwd -P)/scripts/tf_runner.sh"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/tf-op-integration.XXXXXX")"
root="$scratch/terraform root"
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
    sed -n '1,240p' "$stderr_file" >&2
  fi
  exit 1
}

pass() {
  pass_count=$((pass_count + 1))
  printf 'ok %d - %s\n' "$pass_count" "$1"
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

assert_json() {
  local expression="$1"
  local label="$2"
  jq -e "$expression" "$stdout_file" >/dev/null || fail "$label"
}

require_command() {
  command -v "$1" >/dev/null 2>&1 || {
    printf 'SKIP: required command not found: %s\n' "$1"
    exit 0
  }
}

require_command terraform
require_command jq
mkdir -p "$root"

cat >"$root/main.tf" <<'HCL'
terraform {
  required_version = ">= 1.4.0"
}

variable "fixture_value" {
  type    = string
  default = "one"
}

resource "terraform_data" "example" {
  input = var.fixture_value
}

output "fixture_value" {
  value = terraform_data.example.output
}
HCL

run_ok bash "$runner" init --repo "$root" --workspace default
assert_json '.status == "success" and .workspace == "default"' "real init result is incorrect"
pass "real Terraform initializes and verifies the default workspace"

run_ok bash "$runner" plan --repo "$root" --workspace default
assert_json '.has_changes == true and .summary.add == 1 and .summary.destroy == 0' "real create plan summary is incorrect"
create_plan_id="$(jq -r '.plan_id' "$stdout_file")"
run_ok bash "$runner" apply --repo "$root" --workspace default --plan-id "$create_plan_id" --approve "$create_plan_id"
assert_json '.status == "applied" and .summary.add == 1' "real create apply receipt is incorrect"
pass "real Terraform create plan is applied by exact plan ID"

run_ok bash "$runner" plan --repo "$root" --workspace default
assert_json '.has_changes == false and .applyable == false' "real no-change plan is not recognized"
no_change_plan_id="$(jq -r '.plan_id' "$stdout_file")"
run_fail bash "$runner" apply --repo "$root" --workspace default --plan-id "$no_change_plan_id" --approve "$no_change_plan_id"
grep -Fq 'not applyable' "$stderr_file" || fail "real no-change apply failure is not diagnosed"
run_ok bash "$runner" discard --repo "$root" --plan-id "$no_change_plan_id"
pass "real Terraform no-change plan is blocked and discardable"

printf '%s\n' 'fixture_value = "two"' >"$root/fixture.tfvars"
run_ok bash "$runner" plan --repo "$root" --workspace default --var-file fixture.tfvars
assert_json '.has_changes == true and .summary.change == 1 and .var_file != null' "real update plan summary is incorrect"
update_plan_id="$(jq -r '.plan_id' "$stdout_file")"
run_ok bash "$runner" apply --repo "$root" --workspace default --plan-id "$update_plan_id" --approve "$update_plan_id"
assert_json '.status == "applied" and .summary.change == 1' "real update apply receipt is incorrect"
pass "real Terraform variable-file update is planned and applied"

cat >"$root/main.tf" <<'HCL'
terraform {
  required_version = ">= 1.4.0"
}
HCL
rm -f "$root/fixture.tfvars"

run_ok bash "$runner" plan --repo "$root" --workspace default
assert_json '.destructive == true and .requires_extra_approval == true and .summary.destroy == 1' "real destroy summary is incorrect"
destroy_plan_id="$(jq -r '.plan_id' "$stdout_file")"
run_fail bash "$runner" apply --repo "$root" --workspace default --plan-id "$destroy_plan_id" --approve "$destroy_plan_id"
grep -Fq -- '--allow-destructive' "$stderr_file" || fail "real destructive plan was not blocked"
run_ok bash "$runner" apply --repo "$root" --workspace default --plan-id "$destroy_plan_id" --approve "$destroy_plan_id" --allow-destructive "$destroy_plan_id"
assert_json '.status == "applied" and .summary.destroy == 1' "real destructive apply receipt is incorrect"
pass "real Terraform deletion requires and accepts the second plan-specific gate"

printf '1..%d\n' "$pass_count"
