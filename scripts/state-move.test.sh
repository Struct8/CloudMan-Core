#!/usr/bin/env bash
#
# Proves the move of resources from one state to another (`move_to_state`: the
# `state_rm` action with `move_to`) with the REAL Terraform, on two states of a
# local backend.
#
# WHY REAL. The move rests on what `terraform state mv -state -state-out` and
# `terraform state push` do: which serial each file ends with, what push
# refuses, and whether the plan of each side is clean afterwards. A stub would
# prove only what it was written to answer. The engine runs 1.5.7; point
# TERRAFORM at that binary to prove it on that version.
#
# WHAT IS NOT REAL. The backend is `local`, so `backend_init_args` and
# `remote_backend_names` are replaced by ones that accept it; S3 and Cloud
# Storage are opened by the same init the other actions use. The published
# file is not built here (it needs jq): the arrays it is built from are printed
# instead.
#
# Without Terraform the whole file says SKIP: a skip is not a pass.
#
# Usage:
#   TERRAFORM=/path/to/terraform-1.5.7 bash scripts/state-move.test.sh

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PIPELINE="$HERE/pipeline.sh"
TF="${TERRAFORM:-terraform}"
failures=0

if ! "$TF" version >/dev/null 2>&1; then
  echo "SKIP - this test needs Terraform (set TERRAFORM to the binary)"
  exit 0
fi
# The absolute path: the wrapper below is put first on PATH under the name
# `terraform`, and a bare name in it would run the wrapper again, without end.
TF="$(command -v "$TF")"
case "$TF" in
  /*|[A-Za-z]:*) ;;
  *) echo "FAIL - Terraform is not a file on PATH: $TF"; exit 1 ;;
esac
echo "Terraform: $("$TF" version | head -n1)"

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
export TF_IN_AUTOMATION=1 CHECKPOINT_DISABLE=1

# ------------------------------------------------------------ the functions
LIFTED="remove_from_state move_to_state _move_lines _open_state_for_move _put_source_back _move_to_state_steps _refuse_state_rm state_object_version"
for fn in $LIFTED; do
  awk "/^${fn}\\(\\) \\{/{f=1} f{print} f && /^\\}/{exit}" "$PIPELINE" | tr -d '\r' >> "$work/fns.sh"
done
for fn in $LIFTED; do
  check "$fn is defined in pipeline.sh" "1" "$(grep -c "^${fn}() {" "$work/fns.sh")"
done
check "the functions find state-move.mjs where pipeline.sh points" "1" \
  "$(grep -c '^STATE_MOVE="\$ENGINE_PATH/scripts/state-move.mjs"$' <(tr -d '\r' < "$PIPELINE"))"

# ------------------------------------------------------------ terraform
# The real binary, with every call logged, and two ways to make the world
# misbehave: TOUCH_DEST writes the destination state right after the move on
# the files (another run getting in between), and FAIL_PUSH_IN fails the push
# made from the folder it names.
cat > "$work/bin/terraform" <<SH
#!/usr/bin/env bash
echo "\$(basename "\$PWD"): \$*" >> "\$FAKE_TF_LOG"
if [ "\$1 \$2" == "state push" ] && [ -n "\${FAIL_PUSH_IN:-}" ] && [ "\$PWD" == "\$FAIL_PUSH_IN" ]; then
  echo "Error: Failed to persist state: AccessDenied (simulated)"
  exit 1
fi
status=0
"$TF" "\$@" || status=\$?
if [ "\$1 \$2" == "state mv" ] && [ -n "\${TOUCH_DEST:-}" ]; then
  ( cd "\$TOUCH_DEST" && "$TF" state rm terraform_data.y >/dev/null 2>&1 )
fi
exit \$status
SH
chmod +x "$work/bin/terraform"
export PATH="$work/bin:$PATH"
export FAKE_TF_LOG="$work/tf.log"

# ------------------------------------------------------------ repositories
# A repository with the source state in `src/` and the destination in `dst/`,
# each with a local backend in `states/`. `$1` is what the source declares,
# `$2` what the destination declares; each is applied, unless it is `-`.
new_repo() {
  local src="$1" dst="$2" repo
  # mktemp, and not a counter: this runs in `$(...)`, where a counter does not
  # survive to the next call.
  repo=$(mktemp -d "$work/repo.XXXXXX")
  mkdir -p "$repo/src" "$repo/dst" "$repo/states"
  for side in src dst; do
    {
      echo 'terraform {'
      echo "  backend \"local\" { path = \"../states/${side}.tfstate\" }"
      echo '}'
    } > "$repo/$side/main.tf"
  done
  for name in $src; do echo "resource \"terraform_data\" \"$name\" { input = \"$name\" }" >> "$repo/src/main.tf"; done
  ( cd "$repo/src" && "$TF" init -input=false >/dev/null && "$TF" apply -auto-approve -input=false >/dev/null )
  if [ "$dst" != "-" ]; then
    for name in $dst; do echo "resource \"terraform_data\" \"$name\" { input = \"$name\" }" >> "$repo/dst/main.tf"; done
    ( cd "$repo/dst" && "$TF" init -input=false >/dev/null && "$TF" apply -auto-approve -input=false >/dev/null )
  fi
  echo "$repo"
}

# What a state file holds: `serial:name,name`.
holds() {
  [ -f "$1" ] || { echo "none"; return; }
  node -e 'const s=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); console.log(s.serial+":"+s.resources.map(r=>r.type+"."+r.name).sort().join(","))' "$1"
}

# Runs the removal with a move, from the source's folder, as run_terraform_process does.
move() {
  local repo="$1" requested="$2" spec="$3"
  : > "$FAKE_TF_LOG"
  (
    set -eo pipefail
    cd "$repo/src"
    GREEN='' RED='' NC=''
    STATE_ENTRIES="$HERE/state-entries.mjs"
    STATE_MOVE="$HERE/state-move.mjs"
    # shellcheck source=/dev/null
    source "$work/fns.sh"
    remote_backend_names() {
      { grep -hoE '^[[:space:]]*backend[[:space:]]+"[A-Za-z0-9_]+"' -- *.tf 2>/dev/null || true; } \
        | sed -E 's/.*"([A-Za-z0-9_]+)".*/\1/'
    }
    backend_init_args() { BACKEND_INIT_ARGS=(); }
    publish_state_rm_failure() {
      echo "PUBLISHED_FAILURE stage=$2"
      echo "--- log"
      cat "$3"
      echo "---"
    }
    _publish_state_mv_result() {
      echo "PUBLISHED_RESULT"
      echo "MOVED ${moving_from[*]:-} -> ${moving_to[*]:-}"
      echo "SKIPPED ${skipped[*]:-}"
      echo "REMOVED $(cat "$work/removed.json")"
    }
    run_tf_with_stale_lock_recovery() {
      local status=0
      "$@" > ./.struct8-live.log 2>&1 || status=$?
      cat ./.struct8-live.log
      return $status
    }
    status=0
    remove_from_state "src" "$requested" "[src]" "$spec" "$repo" || status=$?
    echo "STATUS=$status"
    echo "LEFT_IN_SRC=$(ls -A | grep -vE '^(main\.tf|\.terraform|\.terraform\.lock\.hcl|\.struct8-live\.log)$' | paste -sd, -)"
  ) 2>&1
}

plan_is_clean() {
  local status=0
  ( cd "$1" && "$TF" plan -input=false -detailed-exitcode >/dev/null 2>&1 ) || status=$?
  [ $status -eq 0 ] && echo yes || echo "no ($status)"
}

spec() {
  # spec <dest> <from> <to> [<from> <to>...]
  local dest="$1" out="" first=1
  shift
  while [ $# -gt 0 ]; do
    [ $first -eq 1 ] || out+=","
    out+="{\"from\":\"$1\",\"to\":\"$2\"}"
    first=0
    shift 2
  done
  printf '{"path":"%s","moves":[%s]}' "$dest" "$out"
}

# ================================================================ the move
repo=$(new_repo "x keep" "y")
r=$(move "$repo" "" "$(spec dst terraform_data.x terraform_data.x)")
check "a move between two applied states succeeds" "yes" "$(contains 'STATUS=0' "$r")"
check "the source keeps only what stayed" "keep" "$(holds "$repo/states/src.tfstate" | cut -d: -f2 | sed 's/terraform_data\.//g')"
check "the destination holds what it had and what came" "x,y" "$(holds "$repo/states/dst.tfstate" | cut -d: -f2 | sed 's/terraform_data\.//g')"
check "the result names the move and nothing skipped" "yes/yes" \
  "$(contains 'MOVED terraform_data.x -> terraform_data.x' "$r")/$(printf '%s' "$r" | grep -qx 'SKIPPED ' && echo yes || echo no)"
check "and what left the source, with its id" "yes" "$(contains '"address":"terraform_data.x"' "$r")"
check "the source is written before the destination" "src/dst" \
  "$(grep -E ': state push' "$FAKE_TF_LOG" | sed -E 's/:.*//' | paste -sd/ -)"
check "terraform saw only init and state commands, no plan, apply or refresh" "0" \
  "$(grep -vcE ': (init|state (pull|push|mv))( |$)' "$FAKE_TF_LOG")"
check "the move runs on files, without a lock" "1" \
  "$(grep -c 'state mv -lock=false -state=../source.tfstate -state-out=../destination.tfstate -- terraform_data.x terraform_data.x' "$FAKE_TF_LOG")"
check "no file of the move is left in the source's folder" "yes" "$(printf '%s' "$r" | grep -qx 'LEFT_IN_SRC=' && echo yes || echo no)"
check "nor in the destination's" "main.tf" "$(ls -A "$repo/dst" | grep -vE '^\.terraform$' | paste -sd, -)"
sed -i '/"x"/d' "$repo/src/main.tf"
echo 'resource "terraform_data" "x" { input = "x" }' >> "$repo/dst/main.tf"
check "with the code moved too, the plan of the source has no changes" "yes" "$(plan_is_clean "$repo/src")"
check "and neither has the plan of the destination" "yes" "$(plan_is_clean "$repo/dst")"

repo=$(new_repo "x" "y")
r=$(move "$repo" "" "$(spec dst terraform_data.x terraform_data.x_moved)")
check "a move can give the resource another address in the destination" "yes/x_moved,y" \
  "$(contains 'STATUS=0' "$r")/$(holds "$repo/states/dst.tfstate" | cut -d: -f2 | sed 's/terraform_data\.//g')"

repo=$(new_repo "x" "-")
r=$(move "$repo" "" "$(spec dst terraform_data.x terraform_data.x)")
check "a destination never applied gets its first state" "yes/x" \
  "$(contains 'STATUS=0' "$r")/$(holds "$repo/states/dst.tfstate" | cut -d: -f2 | sed 's/terraform_data\.//g')"
check "and the source is left empty" "" "$(holds "$repo/states/src.tfstate" | cut -d: -f2)"

repo=$(new_repo "x" "y")
r=$(move "$repo" "" "$(spec dst terraform_data.x terraform_data.x terraform_data.never terraform_data.never)")
check "an address the source does not hold is skipped, and the rest moves" "yes/yes/x,y" \
  "$(contains 'STATUS=0' "$r")/$(contains 'SKIPPED terraform_data.never' "$r")/$(holds "$repo/states/dst.tfstate" | cut -d: -f2 | sed 's/terraform_data\.//g')"

repo=$(new_repo "x" "y")
r=$(move "$repo" "" "$(spec dst terraform_data.never terraform_data.never)")
check "nothing to move: the run succeeds and writes no state" "yes/0" \
  "$(contains 'STATUS=0' "$r")/$(grep -c 'state push' "$FAKE_TF_LOG")"

# ================================================================ refusals
repo=$(new_repo "x y" "y")
before_src=$(holds "$repo/states/src.tfstate"); before_dst=$(holds "$repo/states/dst.tfstate")
r=$(move "$repo" "" "$(spec dst terraform_data.x terraform_data.x terraform_data.y terraform_data.y)")
check "the destination already holds one of the addresses: the run fails" "yes/yes" \
  "$(contains 'STATUS=1' "$r")/$(contains 'PUBLISHED_FAILURE stage=request' "$r")"
check "and names it" "yes" "$(contains '  - terraform_data.y' "$r")"
check "and neither state is written, the free one included" "$before_src $before_dst" \
  "$(holds "$repo/states/src.tfstate") $(holds "$repo/states/dst.tfstate")"

repo=$(new_repo "x" "y")
r=$(move "$repo" "" "$(spec elsewhere terraform_data.x terraform_data.x)")
check "a destination with no code in the repository is refused" "yes/yes" \
  "$(contains 'PUBLISHED_FAILURE stage=destination' "$r")/$(contains 'Compile the destination state and run a plan' "$r")"
check "before any state is read" "0" "$(grep -c 'state' "$FAKE_TF_LOG")"

r=$(move "$repo" "" "$(spec src terraform_data.x terraform_data.x)")
check "a move into the state the resource is in is refused" "yes" "$(contains 'Both sides of the move are src' "$r")"

r=$(move "$repo" "" "$(spec ../outside terraform_data.x terraform_data.x)")
check "a destination outside the repository is refused" "yes/0" \
  "$(contains 'PUBLISHED_FAILURE stage=request' "$r")/$(grep -c 'state' "$FAKE_TF_LOG")"

r=$(move "$repo" "" "$(spec dst -state=/tmp/x terraform_data.x)")
check "an address shaped like a flag is refused before Terraform sees it" "yes/0" \
  "$(contains 'PUBLISHED_FAILURE stage=request' "$r")/$(grep -c 'state' "$FAKE_TF_LOG")"

r=$(move "$repo" "terraform_data.x" "$(spec dst terraform_data.x terraform_data.x)")
check "a move that also names addresses to remove is refused" "yes/0" \
  "$(contains 'a move to another state also names resources to remove' "$r")/$(grep -c 'state' "$FAKE_TF_LOG")"

repo=$(new_repo "x" "y")
before_src=$(holds "$repo/states/src.tfstate")
r=$(TOUCH_DEST="$repo/dst" move "$repo" "" "$(spec dst terraform_data.x terraform_data.x)")
check "a state written while the move is prepared stops it" "yes/yes" \
  "$(contains 'STATUS=1' "$r")/$(contains 'PUBLISHED_FAILURE stage=push' "$r")"
check "with nothing pushed" "0/$before_src" "$(grep -c 'state push' "$FAKE_TF_LOG")/$(holds "$repo/states/src.tfstate")"

# ================================================================ half-way
repo=$(new_repo "x keep" "y")
before_dst=$(holds "$repo/states/dst.tfstate")
r=$(FAIL_PUSH_IN="$repo/dst" move "$repo" "" "$(spec dst terraform_data.x terraform_data.x)")
check "the destination cannot be written: the run fails" "yes/yes" \
  "$(contains 'STATUS=1' "$r")/$(contains 'PUBLISHED_FAILURE stage=push' "$r")"
check "and the source gets its resources back" "keep,terraform_data.x" \
  "$(holds "$repo/states/src.tfstate" | cut -d: -f2 | sed 's/^terraform_data\.//')"
check "the failure says so, with Terraform's reason" "yes/yes" \
  "$(contains 'The resources went back to the state of src. Nothing moved.' "$r")/$(contains 'AccessDenied (simulated)' "$r")"
check "the destination is untouched" "$before_dst" "$(holds "$repo/states/dst.tfstate")"
check "the source's plan is clean again, with its code unchanged" "yes" "$(plan_is_clean "$repo/src")"

echo ""
if [ $failures -eq 0 ]; then
  echo "ALL CASES PASSED"
  exit 0
fi
echo "$failures CASE(S) FAILED"
exit 1
