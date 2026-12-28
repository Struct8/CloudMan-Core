#!/usr/bin/env bash
#
# The plan of a state's code from no state (`code_import`), with the REAL
# Terraform: the code declares a backend, and the override has to keep the plan
# away from it. The functions are pipeline.sh's. Without Terraform it says SKIP:
# a skip is not a pass.
#
# Usage:
#   TERRAFORM=/path/to/terraform-1.5.7 bash scripts/code-import.test.sh

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PIPELINE="$HERE/pipeline.sh"
TF="${TERRAFORM:-terraform}"
failures=0
if ! "$TF" version >/dev/null 2>&1; then
  echo "SKIP - this test needs Terraform (set TERRAFORM to the binary)"
  exit 0
fi
TF="$(command -v "$TF")"
echo "Terraform: $("$TF" version | head -n1)"

check() {
  if [ "$2" == "$3" ]; then
    echo "PASS - $1"
  else
    echo "FAIL - $1"
    echo "         expected: $2"
    echo "         got:      $3"
    failures=$((failures + 1))
  fi
}

work="$(mktemp -d)"
trap 'cd / && rm -rf "${work:?}"' EXIT
export TF_IN_AUTOMATION=1 CHECKPOINT_DISABLE=1

for fn in write_imported_lambda_placeholder refuse_unchecked_code _code_plan_of_commit publish_code_plans publish_state_refusal; do
  awk "/^${fn}\\(\\) \\{/{f=1} f{print} f && /^\\}/{exit}" "$PIPELINE" | tr -d '\r' >> "$work/fns.sh"
  check "$fn is defined in pipeline.sh" "1" "$(grep -c "^${fn}() {" "$work/fns.sh")"
done
# shellcheck disable=SC1091
source "$work/fns.sh"

ENGINE_PATH="$(cd "$HERE/.." && pwd)"
# Where each case publishes: a folder of its own.
published=""
new_case() { published="$(mktemp -d -p "$work")"; }
# The state of the folder is this file: its backend is a bucket that does not exist.
terraform() { if [ "$1 ${2:-}" == "state pull" ]; then cat "$work/state.json"; else "$TF" "$@"; fi; }
_stream_cmd() { "$@" > ./.struct8-live.log 2>&1; }
publish_engine_artifact() { cp "$2" "$published/$2"; }
_publish_failure_file() { { echo "stage=$2"; cat "$3"; } > "$published/$4.failure"; }
publish_apply_failure() { echo "apply refused" > "$published/refused"; }
publish_plan_failure() { :; }
# The two filters the functions use, for a machine with no jq.
jq() {
  local filter="${*: -1}"
  node -e '
    let v = {}; try { v = JSON.parse(require("fs").readFileSync(0, "utf-8")) } catch { process.exit(2) }
    const out = v[process.argv[1].match(/^\.(\w+)/)[1]];
    if (out !== undefined && out !== null) console.log(typeof out === "string" ? out : JSON.stringify(out));
  ' "$filter"
}
read_plan() { gzip -dc "$published/$1.gz" | node -e "const p=JSON.parse(require('fs').readFileSync(0,'utf-8'));console.log(($2)(p))"; }
there() { [ -f "$published/$1" ] && echo yes || echo no; }

# ------------------------------------------------------------ the repository
repo="$work/repo"; state="acct/st"
mkdir -p "$repo/$state" "$repo/shared/m"
cd "$repo" || exit 1
git init -q . && git config user.email t@t && git config user.name t && git config core.autocrlf false
cat > "$repo/shared/m/main.tf" <<'TF'
resource "terraform_data" "in_module" {
  input = "m"
}
TF
write_code() {
cat > "$repo/$state/main.tf" <<TF
terraform {
  backend "s3" {
    bucket = "no-such-bucket"
    key    = "k"
    region = "us-east-1"
  }
}
variable "pw" {
  type      = string
  sensitive = true
  default   = "$1"
}
resource "terraform_data" "a" {
  input = var.pw
}
resource "terraform_data" "b" {
  input = "$2"
}
module "m" {
  source = "../../shared/m"
}
TF
}
commit_all() { git add . && git commit -qm "$1"; }
write_code hunter2 one
echo '{}' > "$repo/$state/manifest.json"
commit_all one; base=$(git rev-parse HEAD)
write_code hunter3 two
commit_all two

# ------------------------------------------------------------ the two plans
cd "$repo/$state" || exit 1
new_case
publish_code_plans "$state" "{\"base\":\"$base\"}" "$repo" "[st]" > "$work/log" 2>&1
check "the run ends well" "0" "$?"
[ "$(there code_plan.json.gz)" == yes ] || cat "$work/log" "$published"/*.failure 2>/dev/null
check "every resource is a creation, whatever the backend holds" "module.m.terraform_data.in_module:create terraform_data.a:create terraform_data.b:create" \
  "$(read_plan code_plan.json 'p=>p.plan.resource_changes.map(r=>r.address+":"+r.change.actions).sort().join(" ")')"
written='p=>p.files["main.tf"].match(/input = "(\w+)"/)[1]'
check "with the code of this commit" "two" "$(read_plan code_plan.json "$written")"
check "and the base's, with its own" "one" "$(read_plan code_plan_base.json "$written")"
check "the files are the code's" "main.tf" "$(read_plan code_plan.json 'p=>Object.keys(p.hashes).join(" ")')"
check "each names its commit" "$(git rev-parse HEAD) $base" "$(read_plan code_plan.json 'p=>p.commit') $(read_plan code_plan_base.json 'p=>p.commit')"
# The value is in the code, which goes along; not in the plan.
check "the sensitive value is not in the plan" "false" "$(read_plan code_plan.json 'p=>/hunter/.test(JSON.stringify(p.plan))')"
fingerprint='p=>p.sensitive_fingerprints["terraform_data.a"].input'
one="$(read_plan code_plan.json "$fingerprint")"; other="$(read_plan code_plan_base.json "$fingerprint")"
check "and its change shows" "yes" "$([ -n "$one" ] && [ "$one" != "$other" ] && echo yes)"
check "the state's folder is left as it was" "main.tf manifest.json " "$(ls -A "$repo/$state" | tr '\n' ' ')"

# ------------------------------------------------------------ what does not plan
new_case
publish_code_plans "$state" '{"base":"0000000000000000000000000000000000000000"}' "$repo" "[st]" > "$work/log" 2>&1
check "a base that is not there does not fail the run" "0" "$?"
check "and says so in its file" "yes yes" "$(there code_plan.json.gz) $(there code_plan_base.json.failure)"
new_case
echo 'resource "terraform_data" "c" { input = nothing.here }' >> "$repo/$state/main.tf"
commit_all broken
publish_code_plans "$state" '' "$repo" "[st]" > "$work/log" 2>&1
check "code that does not plan fails the run" "1" "$?"
check "with the reason, and no base asked for" "1 no" "$(grep -c 'nothing' "$published/code_plan.json.failure" | sed 's/^[1-9].*/1/') $(there code_plan_base.json.failure)"

# ------------------------------------------------------------ code with import blocks
# The first id is another resource's, unknown with no state; the second is a text, and
# Terraform would read that object from the account.
git -C "$repo" checkout -q HEAD~1 -- "$state/main.tf"
cat >> "$repo/$state/main.tf" <<'TF'
import {
  to = terraform_data.b
  id = terraform_data.a.id
}
TF
printf 'resource "terraform_data" "c" {}\nimport {\n  to = terraform_data.c\n  id = "in-the-account"\n}\n' > "$repo/$state/imports.tf"
commit_all imports
new_case
publish_code_plans "$state" "{\"base\":\"$(git rev-parse HEAD)\"}" "$repo" "[st]" > "$work/log" 2>&1
check "code with import blocks plans" "0" "$?"
[ "$(there code_plan.json.gz)" == yes ] || cat "$work/log" "$published"/*.failure 2>/dev/null
check "and its resources are creations too" "module.m.terraform_data.in_module:create: terraform_data.a:create: terraform_data.b:create: terraform_data.c:create:" \
  "$(read_plan code_plan.json 'p=>p.plan.resource_changes.map(r=>r.address+":"+r.change.actions+":"+(r.change.importing?"imported":"")).sort().join(" ")')"
check "in the base as well" "yes" "$(there code_plan_base.json.gz)"
check "the published files keep the blocks, and the folder too" "true true 2" \
  "$(read_plan code_plan.json 'p=>/import \{/.test(p.files["main.tf"])+" "+/import \{/.test(p.files["imports.tf"])') $(cat "$repo/$state"/*.tf | grep -c '^import {')"
git -C "$repo" rm -q -- "$state/imports.tf"

# ------------------------------------------------------------ the code Struct8 would write
git -C "$repo" checkout -q HEAD~2 -- "$state/main.tf" && commit_all mended
new_case
generated() { node -e '
  const [on, ...text] = process.argv.slice(1);
  console.log(JSON.stringify({ generated: { files: { "main.tf": text.join("\n") }, ...(on === "yes" ? { on_state: true } : {}) }, base: "'"$base"'" }))' "$@"; }
OURS='terraform {
  backend "s3" {
    bucket = "no-such-bucket"
    key    = "k"
    region = "us-east-1"
  }
}
resource "terraform_data" "renamed" { input = "two" }
resource "terraform_data" "in_module" { input = "m" }'
echo '# left by init' > .terraform.lock.hcl
publish_code_plans "$state" "$(generated no "$OURS")" "$repo" "[st]" > "$work/log" 2>&1
check "the comparison ends well" "0" "$?"
[ "$(there code_plan_generated.json.gz)" == yes ] || cat "$work/log" "$published"/*.failure 2>/dev/null
check "with the plan of the code and of the generated code, and not the base" "yes yes no" \
  "$(there code_plan.json.gz) $(there code_plan_generated.json.gz) $(there code_plan_base.json.gz)"
check "the generated one has the generated resources only" "terraform_data.in_module:create terraform_data.renamed:create" \
  "$(read_plan code_plan_generated.json 'p=>p.plan.resource_changes.map(r=>r.address+":"+r.change.actions).sort().join(" ")')"
check "and its files" "main.tf true" "$(read_plan code_plan_generated.json 'p=>Object.keys(p.files).join(" ")+" "+p.files["main.tf"].includes("renamed")')"
check "the code in the folder is the customer's" "2" "$(grep -c 'var.pw\|input = "two"' "$repo/$state/main.tf")"
new_case
publish_code_plans "$state" "$(generated no 'resource "terraform_data" "c" { input = nothing.here }')" "$repo" "[st]" > "$work/log" 2>&1
check "a generated code that does not plan does not fail the run" "0" "$?"
check "and says why in its own file" "yes yes" "$(there code_plan.json.gz) $(there code_plan_generated.json.failure)"
new_case
publish_code_plans "$state" '{"generated":{"files":{"../main.tf":"x"}}}' "$repo" "[st]" > "$work/log" 2>&1
check "a file outside the folder is refused, with the reason" "stage=checkout 1" "$(head -n1 "$published/code_plan_generated.json.failure") $(grep -c 'does not take' "$published/code_plan_generated.json.failure")"

# The state an apply of the customer's code left.
applied="$(mktemp -d -p "$work")"
sed '/backend "s3"/,/^  }/d; s#../../shared/m#./m#' "$repo/$state/main.tf" > "$applied/main.tf" && cp -r "$repo/shared/m" "$applied/m"
(cd "$applied" && "$TF" init -input=false && "$TF" apply -input=false -auto-approve) > "$work/log" 2>&1 || cat "$work/log"
cp "$applied/terraform.tfstate" "$work/state.json"
before_state=$(cksum < "$work/state.json")
MOVED='moved {
  from = terraform_data.b
  to   = terraform_data.renamed
}
moved {
  from = module.m.terraform_data.in_module
  to   = terraform_data.in_module
}'
new_case
publish_code_plans "$state" "$(generated yes "$OURS" "$MOVED")" "$repo" "[st]" > "$work/log" 2>&1
check "the comparison with the state ends well" "0" "$?"
[ "$(there generated_plan_result.json.gz)" == yes ] || cat "$work/log" "$published"/*.failure 2>/dev/null
check "only the resource the generated code does not have goes, and the two moved ones stay" \
  "terraform_data.a:delete:- terraform_data.in_module:no-op:module.m.terraform_data.in_module terraform_data.renamed:no-op:terraform_data.b" \
  "$(read_plan generated_plan_result.json 'p=>p.resource_changes.map(r=>[r.address,r.change.actions,r.previous_address??"-"].join(":")).sort().join(" ")')"
check "no other plan is made" "no no" "$(there code_plan.json.gz) $(there code_plan_generated.json.gz)"
check "with its mark, and no secret" "1 false" "$(read_plan generated_plan_result.json 'p=>p.struct8_generated_plan+" "+/hunter/.test(JSON.stringify(p))')"
check "the state is as it was" "$before_state" "$(cksum < "$work/state.json")"
rm -f .terraform.lock.hcl
check "and nothing of it stays in the folder" "main.tf manifest.json " "$(ls -A "$repo/$state" | tr '\n' ' ')"

# Against the state, the import blocks are the question.
new_case
publish_code_plans "$state" "$(generated yes "$OURS" "$MOVED" 'resource "terraform_data" "late" {}
import {
  to = terraform_data.late
  id = "late"
}')" "$repo" "[st]" > "$work/log" 2>&1
check "an import of the generated code is in the plan against the state" "late" \
  "$(read_plan generated_plan_result.json 'p=>p.resource_changes.find(r=>r.address==="terraform_data.late").change.importing?.id')"

# ------------------------------------------------------------ the apply
cd "$repo/$state" || exit 1
hash=$(node -e 'console.log(require("crypto").createHash("sha256").update(require("fs").readFileSync("main.tf")).digest("hex"))')
new_case
refuse_unchecked_code "$state" apply "{\"files\":{\"main.tf\":\"$hash\"}}" "[st]" > "$work/log" 2>&1
check "the code that was checked applies" "0" "$?"
refuse_unchecked_code "$state" apply "" "[st]" > "$work/log" 2>&1
check "a push that brings no list is not stopped" "0" "$?"
echo '# edited' >> main.tf
refuse_unchecked_code "$state" apply "{\"files\":{\"main.tf\":\"$hash\"}}" "[st]" > "$work/log" 2>&1
check "edited code does not" "1" "$?"
check "and the panel gets the reason" "apply refused" "$(cat "$published/refused" 2>/dev/null)"

if [ "$failures" -eq 0 ]; then echo "ALL PASS"; else echo "$failures FAIL"; exit 1; fi
