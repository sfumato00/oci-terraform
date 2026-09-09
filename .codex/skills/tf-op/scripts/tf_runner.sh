#!/usr/bin/env bash
# Deterministic Terraform plan/apply wrapper for Codex agents.

set -euo pipefail
umask 077

program_name="${0##*/}"
action="${1:-}"

repo_arg=""
workspace_arg=""
var_file_arg=""
plan_id_arg=""
approval_arg=""
destructive_approval_arg=""
action_approval_arg=""
create_workspace=false

usage() {
  cat <<'USAGE'
Usage:
  tf_runner.sh init    --repo PATH --workspace NAME [--create-workspace]
  tf_runner.sh plan    --repo PATH --workspace NAME [--var-file FILE]
  tf_runner.sh inspect --repo PATH --plan-id ID
  tf_runner.sh apply   --repo PATH --workspace NAME --plan-id ID --approve ID [--allow-destructive ID] [--allow-actions ID]
  tf_runner.sh discard --repo PATH --plan-id ID

Safety properties:
  - plan creates only a normal-mode saved plan after terraform validate;
  - apply requires the exact returned plan ID as a post-review approval token;
  - deletes, replacements, state-forget actions, and unknown action forms require
    the same ID via --allow-destructive;
  - provider action invocations require the same ID via --allow-actions;
  - plan hashes, roots, statuses, and workspaces are checked before apply;
  - TF_CLI_ARGS*, TF_WORKSPACE, Terraform debug logging, and interactive input
    are disabled;
  - saved plan artifacts must be Git-ignored and cannot traverse symlinked
    artifact directories.

Result JSON is written to stdout. Diagnostics are written to stderr.
USAGE
}

emit_error() {
  local message="$1"

  if command -v jq >/dev/null 2>&1; then
    jq -cn --arg error "$message" '{status:"error", error:$error}' >&2
  else
    printf '%s\n' "tf_runner.sh: $message" >&2
  fi
}

die() {
  local message="$1"
  emit_error "$message"
  exit 1
}

log() {
  printf '%s: %s\n' "$program_name" "$*" >&2
}

require_value() {
  local option="$1"
  local remaining="$2"
  local value="${3:-}"

  if [ "$remaining" -lt 2 ] || [ -z "$value" ]; then
    die "$option requires a non-empty value"
  fi
}

reject_duplicate() {
  local option="$1"
  local current="$2"

  if [ -n "$current" ]; then
    die "$option may be specified only once"
  fi
}

reject_set() {
  local option="$1"
  local value="$2"

  if [ -n "$value" ]; then
    die "$option is not valid for the '$action' action"
  fi
}

require_command() {
  local command_name="$1"
  command -v "$command_name" >/dev/null 2>&1 || die "Required command not found: $command_name"
}

validate_workspace_name() {
  local workspace="$1"

  [ -n "$workspace" ] || die "--workspace is required"
  case "$workspace" in
    -* | *$'\n'* | *$'\r'*)
      die "Invalid workspace name"
      ;;
  esac
}

validate_plan_id() {
  local plan_id="$1"

  [ -n "$plan_id" ] || die "--plan-id is required"
  if [[ ! "$plan_id" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ ]]; then
    die "Invalid plan ID"
  fi
}

canonical_repo() {
  local requested_repo="$1"
  local resolved_repo

  [ -n "$requested_repo" ] || die "--repo is required"
  [ -d "$requested_repo" ] || die "Terraform root does not exist or is not a directory: $requested_repo"
  resolved_repo="$(cd "$requested_repo" >/dev/null 2>&1 && pwd -P)" || die "Cannot resolve Terraform root: $requested_repo"
  printf '%s\n' "$resolved_repo"
}

canonical_file() {
  local repo="$1"
  local requested_file="$2"
  local candidate
  local file_dir
  local file_name

  case "$requested_file" in
    /*) candidate="$requested_file" ;;
    *) candidate="$repo/$requested_file" ;;
  esac

  [ -f "$candidate" ] || die "Variable file does not exist or is not a regular file: $requested_file"
  file_dir="$(cd "$(dirname "$candidate")" >/dev/null 2>&1 && pwd -P)" || die "Cannot resolve variable file: $requested_file"
  file_name="$(basename "$candidate")"
  printf '%s/%s\n' "$file_dir" "$file_name"
}

run_terraform() {
  local subcommand="$1"
  shift

  env \
    -u TF_CLI_ARGS \
    -u TF_WORKSPACE \
    -u "TF_CLI_ARGS_${subcommand}" \
    -u TF_LOG \
    -u TF_LOG_PATH \
    -u TF_LOG_CORE \
    -u TF_LOG_PROVIDER \
    TF_IN_AUTOMATION=1 \
    TF_INPUT=0 \
    CHECKPOINT_DISABLE=1 \
    terraform "$subcommand" "$@"
}

current_workspace() {
  local selected

  selected="$(run_terraform workspace show 2>/dev/null)" || die "Cannot read the active Terraform workspace; run init first"
  [ -n "$selected" ] || die "Terraform returned an empty workspace name"
  printf '%s\n' "$selected"
}

require_workspace() {
  local expected="$1"
  local selected

  selected="$(current_workspace)"
  if [ "$selected" != "$expected" ]; then
    die "Workspace mismatch: expected '$expected', active workspace is '$selected'"
  fi
}

sha256_file() {
  local file="$1"

  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$file" | awk '{print $1}'
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$file" | awk '{print $1}'
  else
    die "Required SHA-256 command not found (shasum or sha256sum)"
  fi
}

artifact_root_for() {
  local repo="$1"
  printf '%s/.terraform/tf-op\n' "$repo"
}

ensure_safe_artifact_root() {
  local repo="$1"
  local terraform_dir="$repo/.terraform"
  local artifact_root
  local plans_root
  local receipts_root

  artifact_root="$(artifact_root_for "$repo")"
  plans_root="$artifact_root/plans"
  receipts_root="$artifact_root/receipts"

  [ ! -L "$terraform_dir" ] || die "Refusing a symlinked Terraform data directory: $terraform_dir"
  [ ! -L "$artifact_root" ] || die "Refusing a symlinked artifact directory: $artifact_root"
  [ ! -L "$plans_root" ] || die "Refusing a symlinked plans directory: $plans_root"
  [ ! -L "$receipts_root" ] || die "Refusing a symlinked receipts directory: $receipts_root"

  if command -v git >/dev/null 2>&1 \
    && git -C "$repo" rev-parse --is-inside-work-tree >/dev/null 2>&1 \
    && ! git -C "$repo" check-ignore -q -- "$artifact_root"; then
    die "Refusing to save plan data in Git-visible path $artifact_root; ignore .terraform/ first"
  fi
}

plan_directory_for() {
  local repo="$1"
  local plan_id="$2"
  printf '%s/plans/%s\n' "$(artifact_root_for "$repo")" "$plan_id"
}

# jq variables in this filter must remain literal until jq evaluates them.
# shellcheck disable=SC2016
summary_filter='def classify($actions; $importing; $previous):
  if $importing then "import"
  elif ($previous != null and $actions == ["no-op"]) then "move"
  elif (($actions | index("delete")) != null and ($actions | index("create")) != null) then "replace"
  elif $actions == ["create"] then "create"
  elif $actions == ["update"] then "update"
  elif $actions == ["delete"] then "delete"
  elif $actions == ["read"] then "read"
  elif $actions == ["forget"] then "forget"
  elif $actions == ["no-op"] then "no-op"
  else "other"
  end;

def resource_item:
  (.change.actions // []) as $actions
  | {
      address,
      previous_address: (.previous_address // null),
      mode: (.mode // null),
      type: (.type // null),
      provider_name: (.provider_name // null),
      actions: $actions,
      kind: classify($actions; (.change.importing != null); (.previous_address // null)),
      action_reason: (.action_reason // null),
      replacement_paths: (.change.replace_paths // []),
      importing: (.change.importing != null)
    };

def output_item:
  {
    name: .key,
    actions: (.value.actions // []),
    before_sensitive: (.value.before_sensitive // false),
    after_sensitive: (.value.after_sensitive // false)
  };

def action_invocation_item:
  {
    address: (.address // null),
    type: (.type // null),
    name: (.name // null),
    provider_name: (.provider_name // null),
    trigger: (
      if .lifecycle_action_trigger != null then {
        kind: "lifecycle",
        triggering_resource_address: (.lifecycle_action_trigger.triggering_resource_address // null),
        event: (.lifecycle_action_trigger.action_trigger_event // null),
        block_index: (.lifecycle_action_trigger.action_trigger_block_index // null),
        action_index: (.lifecycle_action_trigger.actions_list_index // null)
      }
      elif .invoke_action_trigger != null then {kind: "cli"}
      else {kind: "unknown"}
      end
    )
  };

[.resource_changes[]? | resource_item] as $resources
| [.resource_drift[]? | resource_item] as $drift
| [(.output_changes // {}) | to_entries[] | output_item] as $outputs
| [(.action_invocations // [])[] | action_invocation_item] as $invocations
| ($resources | map(select((.actions | index("delete")) != null))) as $destroying
| ($resources | map(select((.actions | index("forget")) != null))) as $forgetting
| ($resources | map(select(.kind == "other"))) as $unknown
| {
    schema_version: 1,
    status: "planned",
    plan_id: $plan_id,
    created_at: $created_at,
    repo: $repo,
    workspace: $workspace,
    var_file: (if $var_file == "" then null else $var_file end),
    terraform_version: (.terraform_version // null),
    plan_format_version: (.format_version // null),
    applyable: (.applyable // false),
    complete: (.complete // true),
    errored: (.errored // false),
    has_changes: (
      (.applyable == true)
      or (($resources | map(select(.kind != "no-op" and .kind != "read")) | length) > 0)
      or (($outputs | map(select(.actions != ["no-op"])) | length) > 0)
    ),
    destructive: (($destroying | length) > 0),
    state_forgetting: (($forgetting | length) > 0),
    has_unknown_actions: (($unknown | length) > 0),
    requires_destructive_approval: ((($destroying | length) > 0) or (($forgetting | length) > 0) or (($unknown | length) > 0)),
    requires_action_approval: (($invocations | length) > 0),
    requires_extra_approval: (
      (($destroying | length) > 0)
      or (($forgetting | length) > 0)
      or (($unknown | length) > 0)
      or (($invocations | length) > 0)
    ),
    summary: {
      add: ($resources | map(select((.actions | index("create")) != null)) | length),
      change: ($resources | map(select(.actions == ["update"])) | length),
      destroy: ($destroying | length),
      replace: ($resources | map(select(.kind == "replace")) | length),
      import: ($resources | map(select(.importing)) | length),
      move: ($resources | map(select(.previous_address != null)) | length),
      forget: ($forgetting | length),
      read: ($resources | map(select(.kind == "read")) | length),
      other: ($unknown | length),
      output_changes: ($outputs | map(select(.actions != ["no-op"])) | length),
      drift: ($drift | map(select(.kind != "no-op")) | length),
      action_invocations: ($invocations | length)
    },
    resource_changes: ($resources | map(select(.kind != "no-op"))),
    output_changes: ($outputs | map(select(.actions != ["no-op"]))),
    resource_drift: ($drift | map(select(.kind != "no-op"))),
    action_invocations: $invocations,
    checks: {
      total: ([.checks[]?] | length),
      pass: ([.checks[]? | select(.status == "pass")] | length),
      fail: ([.checks[]? | select(.status == "fail" or .status == "error")] | length),
      unknown: ([.checks[]? | select(.status == "unknown")] | length)
    },
    artifacts: {
      plan_path: $plan_path,
      review_path: $review_path,
      plan_log_path: $plan_log_path,
      summary_path: $summary_path,
      plan_sha256: $plan_sha256,
      review_sha256: $review_sha256
    }
  }'

write_summary() {
  local raw_plan_json="$1"
  local output_file="$2"
  local plan_id="$3"
  local created_at="$4"
  local repo="$5"
  local workspace="$6"
  local var_file="$7"
  local plan_path="$8"
  local review_path="$9"
  local plan_log_path="${10}"
  local summary_path="${11}"
  local plan_sha256="${12}"
  local review_sha256="${13}"

  jq \
    --arg plan_id "$plan_id" \
    --arg created_at "$created_at" \
    --arg repo "$repo" \
    --arg workspace "$workspace" \
    --arg var_file "$var_file" \
    --arg plan_path "$plan_path" \
    --arg review_path "$review_path" \
    --arg plan_log_path "$plan_log_path" \
    --arg summary_path "$summary_path" \
    --arg plan_sha256 "$plan_sha256" \
    --arg review_sha256 "$review_sha256" \
    "$summary_filter" \
    "$raw_plan_json" >"$output_file"
}

verify_plan_artifacts() {
  local repo="$1"
  local plan_id="$2"
  local plan_dir="$3"
  local plan_file="$plan_dir/plan.tfplan"
  local review_file="$plan_dir/review.txt"
  local summary_file="$plan_dir/summary.json"
  local metadata_repo
  local metadata_plan_id
  local expected_hash
  local actual_hash
  local expected_review_hash
  local actual_review_hash

  [ -d "$plan_dir" ] || die "Plan not found: $plan_id"
  [ ! -L "$plan_dir" ] || die "Refusing a symlinked plan directory: $plan_dir"
  [ -f "$plan_file" ] || die "Saved plan is missing: $plan_id"
  [ -f "$review_file" ] || die "Saved plan review is missing: $plan_id"
  [ -f "$summary_file" ] || die "Plan summary is missing: $plan_id"
  jq -e '.schema_version == 1' "$summary_file" >/dev/null 2>&1 || die "Plan summary is invalid or unsupported: $plan_id"

  metadata_repo="$(jq -r '.repo // empty' "$summary_file")"
  metadata_plan_id="$(jq -r '.plan_id // empty' "$summary_file")"
  [ "$metadata_repo" = "$repo" ] || die "Plan root mismatch for plan $plan_id"
  [ "$metadata_plan_id" = "$plan_id" ] || die "Plan ID does not match its metadata"

  expected_hash="$(jq -r '.artifacts.plan_sha256 // empty' "$summary_file")"
  [ -n "$expected_hash" ] || die "Plan hash is missing: $plan_id"
  actual_hash="$(sha256_file "$plan_file")"
  [ "$actual_hash" = "$expected_hash" ] || die "Saved plan hash mismatch; generate and review a new plan"
  case "$plan_id" in
    *-"${actual_hash:0:12}") ;;
    *) die "Plan ID does not match the saved plan hash; generate and review a new plan" ;;
  esac

  expected_review_hash="$(jq -r '.artifacts.review_sha256 // empty' "$summary_file")"
  [ -n "$expected_review_hash" ] || die "Plan review hash is missing: $plan_id"
  actual_review_hash="$(sha256_file "$review_file")"
  [ "$actual_review_hash" = "$expected_review_hash" ] || die "Saved plan review hash mismatch; generate and review a new plan"
}

do_init() {
  local repo
  local init_log
  local workspace_log
  local created=false
  local selected

  reject_set "--var-file" "$var_file_arg"
  reject_set "--plan-id" "$plan_id_arg"
  reject_set "--approve" "$approval_arg"
  reject_set "--allow-destructive" "$destructive_approval_arg"
  reject_set "--allow-actions" "$action_approval_arg"
  validate_workspace_name "$workspace_arg"
  require_command terraform
  require_command jq

  repo="$(canonical_repo "$repo_arg")"
  ensure_safe_artifact_root "$repo"
  mkdir -p "$(artifact_root_for "$repo")"
  init_log="$(mktemp "$(artifact_root_for "$repo")/.init.XXXXXX")"
  workspace_log="$(mktemp "$(artifact_root_for "$repo")/.workspace.XXXXXX")"
  trap 'rm -f "$init_log" "$workspace_log"' EXIT

  log "initializing $repo"
  if ! (cd "$repo" && run_terraform init -input=false -no-color) >"$init_log" 2>&1; then
    sed -n '1,200p' "$init_log" >&2
    die "terraform init failed"
  fi

  if (cd "$repo" && run_terraform workspace select "$workspace_arg") >"$workspace_log" 2>&1; then
    created=false
  elif [ "$create_workspace" = true ]; then
    : >"$workspace_log"
    if ! (cd "$repo" && run_terraform workspace new "$workspace_arg") >"$workspace_log" 2>&1; then
      sed -n '1,200p' "$workspace_log" >&2
      die "Could not create Terraform workspace '$workspace_arg'"
    fi
    created=true
  else
    sed -n '1,120p' "$workspace_log" >&2
    die "Workspace '$workspace_arg' does not exist; creation requires --create-workspace"
  fi

  selected="$(cd "$repo" && current_workspace)"
  [ "$selected" = "$workspace_arg" ] || die "Workspace selection failed: expected '$workspace_arg', active workspace is '$selected'"

  rm -f "$init_log" "$workspace_log"
  trap - EXIT
  jq -n \
    --arg repo "$repo" \
    --arg workspace "$selected" \
    --argjson created_workspace "$created" \
    '{status:"success", action:"init", repo:$repo, workspace:$workspace, created_workspace:$created_workspace}'
}

do_plan() {
  local repo
  local var_file=""
  local artifact_root
  local plans_root
  local pending_dir
  local plan_file
  local raw_plan_json
  local plan_log
  local validate_log
  local plan_rc=0
  local plan_sha256
  local review_sha256
  local created_at
  local compact_time
  local plan_id
  local final_dir
  local final_plan_path
  local final_review_path
  local final_plan_log_path
  local final_summary_path
  local summary_file
  local plan_args

  reject_set "--plan-id" "$plan_id_arg"
  reject_set "--approve" "$approval_arg"
  reject_set "--allow-destructive" "$destructive_approval_arg"
  reject_set "--allow-actions" "$action_approval_arg"
  [ "$create_workspace" = false ] || die "--create-workspace is valid only for init"
  validate_workspace_name "$workspace_arg"
  require_command terraform
  require_command jq
  require_command awk

  repo="$(canonical_repo "$repo_arg")"
  ensure_safe_artifact_root "$repo"
  if [ -n "$var_file_arg" ]; then
    var_file="$(canonical_file "$repo" "$var_file_arg")"
  fi
  (cd "$repo" && require_workspace "$workspace_arg")

  artifact_root="$(artifact_root_for "$repo")"
  plans_root="$artifact_root/plans"
  mkdir -p "$plans_root"
  pending_dir="$(mktemp -d "$plans_root/.pending.XXXXXX")"
  plan_file="$pending_dir/plan.tfplan"
  raw_plan_json="$pending_dir/plan.raw.json"
  plan_log="$pending_dir/plan.log"
  validate_log="$pending_dir/validate.log"
  trap 'rm -rf "$pending_dir"' EXIT

  log "validating $repo in workspace $workspace_arg"
  if ! (cd "$repo" && run_terraform validate -no-color) >"$validate_log" 2>&1; then
    sed -n '1,200p' "$validate_log" >&2
    die "terraform validate failed"
  fi

  plan_args=(-input=false -no-color -detailed-exitcode "-out=$plan_file")
  if [ -n "$var_file" ]; then
    plan_args+=("-var-file=$var_file")
  fi

  log "creating a saved normal-mode plan"
  (cd "$repo" && run_terraform plan "${plan_args[@]}") >"$plan_log" 2>&1 || plan_rc=$?
  if [ "$plan_rc" -ne 0 ] && [ "$plan_rc" -ne 2 ]; then
    sed -n '1,240p' "$plan_log" >&2
    die "terraform plan failed with exit code $plan_rc"
  fi
  [ -f "$plan_file" ] || die "terraform plan succeeded without creating the saved plan"

  if ! (cd "$repo" && run_terraform show -json "$plan_file") >"$raw_plan_json" 2>"$pending_dir/show-json.log"; then
    sed -n '1,200p' "$pending_dir/show-json.log" >&2
    die "Could not render the saved plan as JSON"
  fi
  if ! (cd "$repo" && run_terraform show -no-color "$plan_file") >"$pending_dir/review.txt" 2>"$pending_dir/show-review.log"; then
    sed -n '1,200p' "$pending_dir/show-review.log" >&2
    die "Could not render the saved plan for review"
  fi

  jq -e '
    type == "object"
    and (.errored != true)
    and (.complete != false)
    and (.format_version | type == "string" and (split(".")[0] == "1"))
  ' "$raw_plan_json" >/dev/null \
    || die "Terraform produced an errored, incomplete, or unsupported-format plan"

  plan_sha256="$(sha256_file "$plan_file")"
  review_sha256="$(sha256_file "$pending_dir/review.txt")"
  created_at="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  compact_time="$(date -u '+%Y%m%dT%H%M%SZ')"
  plan_id="${compact_time}-$$-${plan_sha256:0:12}"
  validate_plan_id "$plan_id"
  final_dir="$plans_root/$plan_id"
  [ ! -e "$final_dir" ] || die "Generated plan ID already exists; rerun plan"

  final_plan_path="$final_dir/plan.tfplan"
  final_review_path="$final_dir/review.txt"
  final_plan_log_path="$final_dir/plan.log"
  final_summary_path="$final_dir/summary.json"
  summary_file="$pending_dir/summary.json"

  if ! write_summary \
    "$raw_plan_json" \
    "$summary_file" \
    "$plan_id" \
    "$created_at" \
    "$repo" \
    "$workspace_arg" \
    "$var_file" \
    "$final_plan_path" \
    "$final_review_path" \
    "$final_plan_log_path" \
    "$final_summary_path" \
    "$plan_sha256" \
    "$review_sha256"; then
    die "Could not summarize the saved plan"
  fi

  rm -f "$raw_plan_json" "$pending_dir/show-json.log" "$pending_dir/show-review.log" "$validate_log"
  mv "$pending_dir" "$final_dir"
  pending_dir=""
  trap - EXIT
  jq '.' "$final_summary_path"
}

do_inspect() {
  local repo
  local plan_dir
  local summary_file

  reject_set "--workspace" "$workspace_arg"
  reject_set "--var-file" "$var_file_arg"
  reject_set "--approve" "$approval_arg"
  reject_set "--allow-destructive" "$destructive_approval_arg"
  reject_set "--allow-actions" "$action_approval_arg"
  [ "$create_workspace" = false ] || die "--create-workspace is valid only for init"
  validate_plan_id "$plan_id_arg"
  require_command jq
  require_command awk

  repo="$(canonical_repo "$repo_arg")"
  ensure_safe_artifact_root "$repo"
  plan_dir="$(plan_directory_for "$repo" "$plan_id_arg")"
  summary_file="$plan_dir/summary.json"
  verify_plan_artifacts "$repo" "$plan_id_arg" "$plan_dir"
  jq '.' "$summary_file"
}

do_apply() {
  local repo
  local plan_dir
  local plan_file
  local summary_file
  local plan_workspace
  local plan_status
  local metadata_destructive_approval
  local metadata_action_approval
  local actual_safety
  local actual_destructive_approval
  local actual_action_approval
  local check_json
  local check_review
  local expected_review_hash
  local actual_review_hash
  local apply_log
  local apply_rc=0
  local started_at
  local completed_at
  local temp_summary
  local artifact_root
  local receipts_root
  local receipt_file
  local temp_receipt

  reject_set "--var-file" "$var_file_arg"
  [ "$create_workspace" = false ] || die "--create-workspace is valid only for init"
  validate_workspace_name "$workspace_arg"
  validate_plan_id "$plan_id_arg"
  [ -n "$approval_arg" ] || die "--approve is required and must equal the reviewed plan ID"
  [ "$approval_arg" = "$plan_id_arg" ] || die "Approval token does not match the reviewed plan ID"
  require_command terraform
  require_command jq
  require_command awk

  repo="$(canonical_repo "$repo_arg")"
  ensure_safe_artifact_root "$repo"
  (cd "$repo" && require_workspace "$workspace_arg")
  plan_dir="$(plan_directory_for "$repo" "$plan_id_arg")"
  plan_file="$plan_dir/plan.tfplan"
  summary_file="$plan_dir/summary.json"
  verify_plan_artifacts "$repo" "$plan_id_arg" "$plan_dir"

  plan_workspace="$(jq -r '.workspace // empty' "$summary_file")"
  plan_status="$(jq -r '.status // empty' "$summary_file")"
  [ "$plan_workspace" = "$workspace_arg" ] || die "Plan workspace mismatch: plan uses '$plan_workspace', requested '$workspace_arg'"
  [ "$plan_status" = "planned" ] || die "Plan $plan_id_arg has status '$plan_status' and cannot be applied"
  jq -e '.complete == true and .errored == false and .has_changes == true and .applyable == true' "$summary_file" >/dev/null 2>&1 \
    || die "Plan is empty, incomplete, errored, or not applyable; generate a fresh plan"

  check_json="$(mktemp "$plan_dir/.apply-check.XXXXXX")"
  check_review="$(mktemp "$plan_dir/.apply-review.XXXXXX")"
  trap 'rm -f "$check_json" "$check_review"' EXIT
  if ! (cd "$repo" && run_terraform show -json "$plan_file") >"$check_json" 2>"$plan_dir/apply-check.log"; then
    sed -n '1,200p' "$plan_dir/apply-check.log" >&2
    die "Could not re-read the saved plan before apply"
  fi
  if ! (cd "$repo" && run_terraform show -no-color "$plan_file") >"$check_review" 2>"$plan_dir/apply-review.log"; then
    sed -n '1,200p' "$plan_dir/apply-review.log" >&2
    die "Could not re-render the saved plan before apply"
  fi
  jq -e '
    type == "object"
    and (.applyable == true)
    and (.errored == false)
    and (.complete == true)
    and (.format_version | type == "string" and (split(".")[0] == "1"))
  ' "$check_json" >/dev/null \
    || die "Saved plan is no longer applyable, complete, or in a supported format; generate a fresh plan"
  expected_review_hash="$(jq -r '.artifacts.review_sha256 // empty' "$summary_file")"
  actual_review_hash="$(sha256_file "$check_review")"
  [ "$actual_review_hash" = "$expected_review_hash" ] \
    || die "Saved plan no longer renders as the reviewed plan; generate and review a fresh plan"
  actual_safety="$(jq -c '
    [.resource_changes[]? | (.change.actions // [])] as $actions
    | ((.action_invocations // []) | length) as $invocation_count
    | {
        destructive: ([$actions[] | select(index("delete") != null)] | length > 0),
        state_forgetting: ([$actions[] | select(index("forget") != null)] | length > 0),
        unknown: ([$actions[] | select(
          . != ["create"] and
          . != ["update"] and
          . != ["delete"] and
          . != ["read"] and
          . != ["forget"] and
          . != ["no-op"] and
          . != ["delete", "create"] and
          . != ["create", "delete"]
        )] | length > 0)
      }
    | . + {
        action_invocations: $invocation_count,
        requires_destructive_approval: (.destructive or .state_forgetting or .unknown),
        requires_action_approval: ($invocation_count > 0),
        requires_extra_approval: (.destructive or .state_forgetting or .unknown or ($invocation_count > 0))
      }
  ' "$check_json")" || die "Could not verify saved-plan actions"
  rm -f "$check_json" "$check_review" "$plan_dir/apply-check.log" "$plan_dir/apply-review.log"
  trap - EXIT

  metadata_destructive_approval="$(jq -r '.requires_destructive_approval' "$summary_file")"
  actual_destructive_approval="$(printf '%s\n' "$actual_safety" | jq -r '.requires_destructive_approval')"
  if [ "$metadata_destructive_approval" = true ] || [ "$actual_destructive_approval" = true ]; then
    [ -n "$destructive_approval_arg" ] \
      || die "Plan includes destructive, state-forget, or unknown resource actions; --allow-destructive with this plan ID is required"
    [ "$destructive_approval_arg" = "$plan_id_arg" ] \
      || die "Destructive approval token does not match the reviewed plan ID"
  elif [ -n "$destructive_approval_arg" ] && [ "$destructive_approval_arg" != "$plan_id_arg" ]; then
    die "Destructive approval token does not match the reviewed plan ID"
  fi

  metadata_action_approval="$(jq -r '.requires_action_approval' "$summary_file")"
  actual_action_approval="$(printf '%s\n' "$actual_safety" | jq -r '.requires_action_approval')"
  if [ "$metadata_action_approval" = true ] || [ "$actual_action_approval" = true ]; then
    [ -n "$action_approval_arg" ] \
      || die "Plan includes provider action invocations; --allow-actions with this plan ID is required"
    [ "$action_approval_arg" = "$plan_id_arg" ] \
      || die "Provider-action approval token does not match the reviewed plan ID"
  elif [ -n "$action_approval_arg" ] && [ "$action_approval_arg" != "$plan_id_arg" ]; then
    die "Provider-action approval token does not match the reviewed plan ID"
  fi

  started_at="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  temp_summary="$plan_dir/.summary.$$.json"
  jq --arg started_at "$started_at" '.status = "applying" | .apply_started_at = $started_at' "$summary_file" >"$temp_summary"
  mv "$temp_summary" "$summary_file"

  apply_log="$plan_dir/apply.log"
  log "applying reviewed plan $plan_id_arg in workspace $workspace_arg"
  (cd "$repo" && run_terraform apply -input=false -no-color "$plan_file") >"$apply_log" 2>&1 || apply_rc=$?
  completed_at="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"

  if [ "$apply_rc" -ne 0 ]; then
    temp_summary="$plan_dir/.summary.$$.json"
    jq \
      --arg completed_at "$completed_at" \
      --arg apply_log_path "$apply_log" \
      --argjson exit_code "$apply_rc" \
      '.status = "failed"
        | .apply_completed_at = $completed_at
        | .apply_exit_code = $exit_code
        | .artifacts.apply_log_path = $apply_log_path' \
      "$summary_file" >"$temp_summary"
    mv "$temp_summary" "$summary_file"
    jq -n \
      --arg error "terraform apply failed; this plan is consumed and must not be retried" \
      --slurpfile plan "$summary_file" \
      '{status:"error", error:$error, plan:$plan[0]}'
    exit 1
  fi

  artifact_root="$(artifact_root_for "$repo")"
  receipts_root="$artifact_root/receipts"
  receipt_file="$receipts_root/$plan_id_arg.json"
  mkdir -p "$receipts_root"
  temp_receipt="$receipts_root/.receipt.$$.json"
  jq \
    --arg completed_at "$completed_at" \
    --arg receipt_path "$receipt_file" \
    '.status = "applied"
      | .apply_completed_at = $completed_at
      | .apply_exit_code = 0
      | .artifacts = {receipt_path: $receipt_path}' \
    "$summary_file" >"$temp_receipt"
  mv "$temp_receipt" "$receipt_file"

  rm -rf "$plan_dir"
  jq '.' "$receipt_file"
}

do_discard() {
  local repo
  local plan_dir

  reject_set "--workspace" "$workspace_arg"
  reject_set "--var-file" "$var_file_arg"
  reject_set "--approve" "$approval_arg"
  reject_set "--allow-destructive" "$destructive_approval_arg"
  reject_set "--allow-actions" "$action_approval_arg"
  [ "$create_workspace" = false ] || die "--create-workspace is valid only for init"
  validate_plan_id "$plan_id_arg"
  require_command jq
  require_command awk

  repo="$(canonical_repo "$repo_arg")"
  ensure_safe_artifact_root "$repo"
  plan_dir="$(plan_directory_for "$repo" "$plan_id_arg")"
  verify_plan_artifacts "$repo" "$plan_id_arg" "$plan_dir"
  rm -rf "$plan_dir"
  jq -n --arg repo "$repo" --arg plan_id "$plan_id_arg" \
    '{status:"success", action:"discard", repo:$repo, plan_id:$plan_id}'
}

if [ -z "$action" ] || [ "$action" = "--help" ] || [ "$action" = "-h" ] || [ "$action" = "help" ]; then
  usage
  exit 0
fi
shift

case "$action" in
  init | plan | inspect | apply | discard) ;;
  *)
    emit_error "Invalid action '$action'. Allowed: init, plan, inspect, apply, discard"
    exit 1
    ;;
esac

while [ "$#" -gt 0 ]; do
  case "$1" in
    --repo)
      require_value "$1" "$#" "${2:-}"
      reject_duplicate "$1" "$repo_arg"
      repo_arg="$2"
      shift 2
      ;;
    --workspace)
      require_value "$1" "$#" "${2:-}"
      reject_duplicate "$1" "$workspace_arg"
      workspace_arg="$2"
      shift 2
      ;;
    --var-file)
      require_value "$1" "$#" "${2:-}"
      reject_duplicate "$1" "$var_file_arg"
      var_file_arg="$2"
      shift 2
      ;;
    --plan-id)
      require_value "$1" "$#" "${2:-}"
      reject_duplicate "$1" "$plan_id_arg"
      plan_id_arg="$2"
      shift 2
      ;;
    --approve)
      require_value "$1" "$#" "${2:-}"
      reject_duplicate "$1" "$approval_arg"
      approval_arg="$2"
      shift 2
      ;;
    --allow-destructive)
      require_value "$1" "$#" "${2:-}"
      reject_duplicate "$1" "$destructive_approval_arg"
      destructive_approval_arg="$2"
      shift 2
      ;;
    --allow-actions)
      require_value "$1" "$#" "${2:-}"
      reject_duplicate "$1" "$action_approval_arg"
      action_approval_arg="$2"
      shift 2
      ;;
    --create-workspace)
      [ "$create_workspace" = false ] || die "$1 may be specified only once"
      create_workspace=true
      shift
      ;;
    --help | -h)
      usage
      exit 0
      ;;
    --)
      shift
      [ "$#" -eq 0 ] || die "Positional arguments are not supported"
      ;;
    *)
      die "Unknown option: $1"
      ;;
  esac
done

case "$action" in
  init) do_init ;;
  plan) do_plan ;;
  inspect) do_inspect ;;
  apply) do_apply ;;
  discard) do_discard ;;
esac
