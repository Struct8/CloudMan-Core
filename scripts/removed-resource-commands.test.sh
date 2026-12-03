#!/usr/bin/env bash
#
# Proves the step that lets a removed block run the command it left in the
# state (`write_removed_resource_commands` in pipeline.sh, which asks
# scripts/removed-resource-commands.mjs).
#
# WHY THIS EXISTS. On 2026-11-30 an OCI identity domain removed from the
# diagram was deleted without the deactivation its removed `terraform_data`
# held, and the apply stopped with 412 on DeleteDomain.
#
# HOW. The function is lifted out of pipeline.sh and run under the engine's
# shell options, each scenario in a folder of its own. `terraform` is a stub
# that answers `state pull`, `plan` and `show -json` from fixtures and logs
# every call; node and removed-resource-commands.mjs are the real ones.
#
# The last section runs the real Terraform on a local state, when it is on the
# PATH, and says SKIP without it -- a skip is not a pass. It applies a domain,
# the block that holds its command and an application that depends on the
# block, removes the three from the code, and checks the order of the apply:
# the application is deleted, then the command runs, then the domain is
# deleted. Nothing here reaches a cloud or GitHub.
#
# Usage:
#   bash scripts/removed-resource-commands.test.sh

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PIPELINE="$HERE/pipeline.sh"
ORIGINAL_PATH="$PATH"
failures=0
skips=0

check() {
  local label="$1" expected="$2" got="$3"
  if [ "$expected" == "$got" ]; then
    echo "PASS - $label"
  else
    echo "FAIL - $label"
    echo "         expected: $expected"
    echo "         got:      $got"
    failures=$((failures + 1))
  fi
}

contains() { case "$2" in *"$1"*) echo yes ;; *) echo no ;; esac; }

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin"

# ------------------------------------------------------------ the function
# Line endings stripped: a Windows checkout carries CRLF, which bash does not
# read.
awk '/^write_removed_resource_commands\(\) \{/{f=1} f{print} f && /^\}/{exit}' "$PIPELINE" | tr -d '\r' > "$work/fns.sh"
check "write_removed_resource_commands is defined in pipeline.sh" "1" \
  "$(grep -c '^write_removed_resource_commands() {' "$work/fns.sh")"

plain="$(tr -d '\r' < "$PIPELINE")"
check "the script is the one beside pipeline.sh" "1" \
  "$(grep -c '^REMOVED_RESOURCE_COMMANDS="\$ENGINE_PATH/scripts/removed-resource-commands.mjs"$' <<< "$plain")"
check "the file has a name Terraform reads" "1" \
  "$(grep -c '^REMOVED_RESOURCE_FILE="struct8_engine_removed_resources.tf"$' <<< "$plain")"
check "the step is called once" "1" \
  "$(grep -c '^ *write_removed_resource_commands "\$label"$' <<< "$plain")"

# The call comes right before the apply, and the file goes right after it,
# before a failed apply exits.
call_line="$(grep -n '^ *write_removed_resource_commands "\$label"$' <<< "$plain" | cut -d: -f1)"
apply_line="$(grep -n '^ *apply_with_transient_retry "\$label" || APPLY_STATUS=\$?$' <<< "$plain" | cut -d: -f1)"
rm_line="$(grep -n '^ *rm -f "\./\$REMOVED_RESOURCE_FILE"$' <<< "$plain" | tail -n1 | cut -d: -f1)"
exit_line="$(awk -v from="$apply_line" 'NR > from && /^ *if \[ \$APPLY_STATUS -ne 0 \]; then$/ { print NR; exit }' <<< "$plain")"
check "the step runs two lines before the apply" "$((apply_line - 2))" "${call_line:-none}"
check "the file is removed on the line after the apply" "$((apply_line + 1))" "${rm_line:-none}"
check "and before a failed apply exits" "yes" "$([ -n "$exit_line" ] && [ "$rm_line" -lt "$exit_line" ] && echo yes || echo no)"

# ------------------------------------------------------------ fixtures
STATE_WITH_FIELD='{"version":4,"resources":[{"mode":"managed","type":"terraform_data","name":"agent_deactivate","instances":[{"attributes":{"input":{"value":{"struct8_on_delete":{"resource":"oci_identity_domain.agent","command":"echo deactivate"}}}}}]}]}'
STATE_WITHOUT_FIELD='{"version":4,"resources":[{"mode":"managed","type":"terraform_data","name":"kept","instances":[{"attributes":{"input":{"value":"k"}}}]}]}'

helper_change() {
  printf '{"address":"%s","mode":"managed","type":"terraform_data","name":"%s","change":{"actions":["delete"],"before":{"input":{"struct8_on_delete":{"resource":"oci_identity_domain.agent","command":"echo deactivate"}}}},"action_reason":"delete_because_no_resource_config"}' "$1" "$2"
}
DOMAIN_DELETED='{"address":"oci_identity_domain.agent","mode":"managed","type":"oci_identity_domain","name":"agent","change":{"actions":["delete"],"before":{}},"action_reason":"delete_because_no_resource_config"}'
DOMAIN_KEPT='{"address":"oci_identity_domain.agent","mode":"managed","type":"oci_identity_domain","name":"agent","change":{"actions":["no-op"],"before":{}}}'
PLAN_QUALIFIES="{\"resource_changes\":[$DOMAIN_DELETED,$(helper_change terraform_data.agent_deactivate agent_deactivate)]}"
PLAN_KEPT="{\"resource_changes\":[$DOMAIN_KEPT,$(helper_change terraform_data.agent_deactivate agent_deactivate)]}"
PLAN_BAD_NAME="{\"resource_changes\":[$DOMAIN_DELETED,$(helper_change 'terraform_data.bad name' 'bad name')]}"

# ------------------------------------------------------------ stubs
cat > "$work/bin/terraform" <<'SH'
#!/usr/bin/env bash
echo "$*" >> "$FAKE_TF_LOG"
case "$1" in
  state)
    [ -f "$FAKE_STATE" ] || { echo "No state." >&2; exit 1; }
    cat "$FAKE_STATE" ;;
  plan)
    echo "terraform_data.agent_deactivate: Refreshing state..."
    if [ -n "${FAKE_PLAN_FAILS:-}" ]; then
      echo "Error: Invalid reference"
      exit 1
    fi
    for arg in "$@"; do
      case "$arg" in -out=*) echo plan > "${arg#-out=}" ;; esac
    done
    echo "Plan: 0 to add, 0 to change, 2 to destroy." ;;
  show)
    cat "$FAKE_PLAN_JSON" ;;
esac
SH
chmod +x "$work/bin/terraform"

# One scenario: the state, the plan as JSON (empty for no file), and whether
# the plan fails. Prints what the function printed, then "status=<n>",
# "plans=<n>", "file=<yes|no>" and "temp=<files left in TMPDIR>".
scenario() {
  local name="$1" state="$2" plan_json="$3" plan_fails="${4:-}" leftover="${5:-}"
  local dir="$work/$name"
  mkdir -p "$dir/tmp"
  : > "$dir/tf.log"
  [ -n "$state" ] && printf '%s' "$state" > "$dir/state.json"
  printf '%s' "$plan_json" > "$dir/plan.json"
  [ -n "$leftover" ] && echo '# left by an earlier apply' > "$dir/struct8_engine_removed_resources.tf"
  (
    cd "$dir"
    export PATH="$work/bin:$ORIGINAL_PATH" TMPDIR="$dir/tmp"
    export FAKE_TF_LOG="$dir/tf.log" FAKE_STATE="$dir/state.json" FAKE_PLAN_JSON="$dir/plan.json" FAKE_PLAN_FAILS="$plan_fails"
    set -eo pipefail
    YELLOW='' NC=''
    ENGINE_PATH="$HERE/.."
    REMOVED_RESOURCE_COMMANDS="$ENGINE_PATH/scripts/removed-resource-commands.mjs"
    REMOVED_RESOURCE_FILE="struct8_engine_removed_resources.tf"
    # shellcheck source=/dev/null
    source "$work/fns.sh"
    # A bare call, as in pipeline.sh: under set -e a failure inside would end
    # the subshell before the lines below.
    write_removed_resource_commands "[$name]"
    echo "status=0"
    echo "plans=$(grep -c '^plan' "$dir/tf.log")"
    echo "file=$([ -f "$REMOVED_RESOURCE_FILE" ] && echo yes || echo no)"
    echo "temp=$(ls -A "$dir/tmp" | wc -l | tr -d ' ')"
  ) 2>&1
}

# ------------------------------------------------------------ scenarios
out="$(scenario no-field "$STATE_WITHOUT_FIELD" "$PLAN_QUALIFIES")"
check "no command in the state: no plan" "yes" "$(contains 'plans=0' "$out")"
check "no command in the state: no file" "yes" "$(contains 'file=no' "$out")"
check "no command in the state: the step returns" "yes" "$(contains 'status=0' "$out")"

out="$(scenario no-state "" "$PLAN_QUALIFIES")"
check "no state yet: no plan, and set -e did not end the shell" "yes" "$(contains 'plans=0' "$out")"

out="$(scenario qualifies "$STATE_WITH_FIELD" "$PLAN_QUALIFIES")"
check "a removed block and its removed domain: the file is written" "yes" "$(contains 'file=yes' "$out")"
check "it says which block runs its command" "yes" \
  "$(contains 'terraform_data.agent_deactivate left the code: Terraform runs the command' "$out")"
check "the file declares the block again" "yes" \
  "$(contains 'resource "terraform_data" "agent_deactivate" {' "$(cat "$work/qualifies/struct8_engine_removed_resources.tf")")"
plan_args="$(grep '^plan' "$work/qualifies/tf.log")"
check "the plan reads no cloud" "yes" "$(contains '-refresh=false' "$plan_args")"
check "the plan takes no lock" "yes" "$(contains '-lock=false' "$plan_args")"
check "the plan file is not in the state's folder" "no" "$(contains "-out=./" "$plan_args")"
check "the plan and its JSON are gone" "yes" "$(contains 'temp=0' "$out")"
check "the plan ran before the file existed" "yes" \
  "$(contains 'plan -input=false -refresh=false -lock=false' "$plan_args")"

out="$(scenario plan-fails "$STATE_WITH_FIELD" "$PLAN_QUALIFIES" yes)"
check "the plan fails: the step returns anyway" "yes" "$(contains 'status=0' "$out")"
check "the plan fails: no file" "yes" "$(contains 'file=no' "$out")"
check "the plan fails: the log says the apply runs without the commands" "yes" \
  "$(contains 'The plan for removed blocks failed, and the apply runs without their commands' "$out")"
check "the plan fails: the log shows its error" "yes" "$(contains 'Error: Invalid reference' "$out")"
check "the plan fails: nothing is left in TMPDIR" "yes" "$(contains 'temp=0' "$out")"

out="$(scenario kept "$STATE_WITH_FIELD" "$PLAN_KEPT")"
check "the domain stays in the code: no file" "yes" "$(contains 'file=no' "$out")"
check "the domain stays in the code: the log says so" "yes" "$(contains 'oci_identity_domain.agent stays in the code' "$out")"

out="$(scenario leftover "$STATE_WITHOUT_FIELD" "$PLAN_QUALIFIES" "" yes)"
check "a file an earlier apply left is removed" "yes" "$(contains 'file=no' "$out")"

out="$(scenario bad-name "$STATE_WITH_FIELD" "$PLAN_BAD_NAME")"
check "a name the script does not write: the step returns" "yes" "$(contains 'status=0' "$out")"
check "a name the script does not write: no file" "yes" "$(contains 'file=no' "$out")"
check "a name the script does not write: the log says why" "yes" \
  "$(contains 'The apply runs without the commands of removed blocks: Nothing was written' "$out")"

# ------------------------------------------------------------ real Terraform
REAL_TF="$(PATH="$ORIGINAL_PATH" command -v terraform || true)"
if [ -n "$REAL_TF" ]; then
  real="$work/real"
  mkdir -p "$real/tmp"
  cat > "$real/main.tf" <<'HCL'
resource "terraform_data" "domain" {
  input = "domain"
}

resource "terraform_data" "agent_deactivate" {
  triggers_replace = terraform_data.domain.id
  input = {
    struct8_on_delete = {
      resource = "terraform_data.domain"
      command  = "echo STRUCT8_COMMAND_RAN"
    }
  }
}

resource "terraform_data" "app" {
  input      = "app"
  depends_on = [terraform_data.agent_deactivate]
}

resource "terraform_data" "kept" {
  input = "kept"
}
HCL
  (
    cd "$real"
    export PATH="$ORIGINAL_PATH" TMPDIR="$real/tmp" TF_IN_AUTOMATION=1
    terraform init -input=false -no-color > init.log 2>&1 &&
      terraform apply -auto-approve -input=false -no-color > first.log 2>&1
  )
  first_status=$?
  check "real Terraform: the first apply writes the four blocks" "0" "$first_status"

  printf 'resource "terraform_data" "kept" {\n  input = "kept"\n}\n' > "$real/main.tf"
  out="$(
    cd "$real"
    export PATH="$ORIGINAL_PATH" TMPDIR="$real/tmp" TF_IN_AUTOMATION=1
    set -eo pipefail
    YELLOW='' NC=''
    REMOVED_RESOURCE_COMMANDS="$HERE/removed-resource-commands.mjs"
    REMOVED_RESOURCE_FILE="struct8_engine_removed_resources.tf"
    # shellcheck source=/dev/null
    source "$work/fns.sh"
    write_removed_resource_commands "[real]"
    terraform apply -auto-approve -input=false -no-color > second.log 2>&1
    rm -f "./$REMOVED_RESOURCE_FILE"
    echo "status=0"
  )"
  check "real Terraform: the block qualifies" "yes" \
    "$(contains 'terraform_data.agent_deactivate left the code: Terraform runs the command' "$out")"
  check "real Terraform: the second apply passes" "yes" "$(contains 'status=0' "$out")"

  log="$(cat "$real/second.log" 2>/dev/null)"
  app_done="$(grep -n '^terraform_data\.app: Destruction complete' <<< "$log" | head -n1 | cut -d: -f1)"
  ran="$(grep -n 'local-exec.*STRUCT8_COMMAND_RAN' <<< "$log" | grep -v 'Executing' | head -n1 | cut -d: -f1)"
  domain_start="$(grep -n '^terraform_data\.domain: Destroying' <<< "$log" | head -n1 | cut -d: -f1)"
  check "real Terraform: the command ran" "yes" "$([ -n "$ran" ] && echo yes || echo no)"
  check "real Terraform: after the application was deleted" "yes" \
    "$([ -n "$app_done" ] && [ -n "$ran" ] && [ "$app_done" -lt "$ran" ] && echo yes || echo no)"
  check "real Terraform: before the domain was deleted" "yes" \
    "$([ -n "$ran" ] && [ -n "$domain_start" ] && [ "$ran" -lt "$domain_start" ] && echo yes || echo no)"
  left="$(cd "$real" && PATH="$ORIGINAL_PATH" terraform state list 2>/dev/null | tr -d '\r' | tr '\n' ' ')"
  check "real Terraform: only the block kept in the code is left" "terraform_data.kept " "$left"
  check "real Terraform: the file is gone" "no" "$([ -f "$real/struct8_engine_removed_resources.tf" ] && echo yes || echo no)"
  if [ $failures -gt 0 ]; then
    echo "--- second apply ---"
    cat "$real/second.log" 2>/dev/null
  fi
else
  echo "SKIP - the order of the apply with the real Terraform (no terraform on this machine)"
  skips=$((skips + 1))
fi

echo
if [ $failures -gt 0 ]; then
  echo "$failures check(s) failed."
  exit 1
fi
if [ $skips -gt 0 ]; then
  echo "All checks passed ($skips skipped)."
else
  echo "All checks passed."
fi
