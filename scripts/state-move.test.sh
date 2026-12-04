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
# THE CODE MOVES WITH THE RESOURCES, as the push that starts a move carries it:
# `move` takes each moved resource out of the source's code and declares it in
# the destination's before the engine runs, so the check (`_check_moved_states`)
# plans what a real move plans. KEEP_CODE=1 leaves the code as it is.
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
LIFTED="is_state_move remove_from_state move_to_state _move_lines _pull_head _set_moved_serial _open_state_for_move _put_source_back _plan_moved_state _address_under _check_moved_states _move_to_state_steps _refuse_state_rm state_object_version"
for fn in $LIFTED; do
  awk "/^${fn}\\(\\) \\{/{f=1} f{print} f && /^\\}/{exit}" "$PIPELINE" | tr -d '\r' >> "$work/fns.sh"
done
for fn in $LIFTED; do
  check "$fn is defined in pipeline.sh" "1" "$(grep -c "^${fn}() {" "$work/fns.sh")"
done
grep '^PROVIDER_SET_CHANGED=' "$PIPELINE" | tr -d '\r' >> "$work/fns.sh"
check "PROVIDER_SET_CHANGED is defined in pipeline.sh" "1" "$(grep -c '^PROVIDER_SET_CHANGED="' "$work/fns.sh")"
check "the functions find state-move.mjs where pipeline.sh points" "1" \
  "$(grep -c '^STATE_MOVE="\$ENGINE_PATH/scripts/state-move.mjs"$' <(tr -d '\r' < "$PIPELINE"))"

# ------------------------------------------------------------ terraform
# The real binary, with every call logged, and ways to make the world
# misbehave:
#   TOUCH_DEST         writes the destination state right after the move on
#                      the files (another run getting in between);
#   FAIL_PUSH_IN       fails the push made from the folder it names, without
#                      writing;
#   TOUCH_SRC_ON_FAIL  with FAIL_PUSH_IN, first writes the source state (another
#                      run writing between the two pushes);
#   LAND_THEN_FAIL_IN  writes the push made from the folder it names, then
#                      fails, as the S3 backend does when the object is written
#                      and the digest is not.
cat > "$work/bin/terraform" <<SH
#!/usr/bin/env bash
echo "\$(basename "\$PWD"): \$*" >> "\$FAKE_TF_LOG"
if [ "\$1 \$2" == "state push" ]; then
  echo "\$(basename "\$PWD") \$(node -e 'console.log(JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).serial)' "\${@: -1}")" >> "\$FAKE_TF_LOG.serials"
fi
if [ "\$1 \$2" == "state push" ] && [ -n "\${FAIL_PUSH_IN:-}" ] && [ "\$PWD" == "\$FAIL_PUSH_IN" ]; then
  if [ -n "\${TOUCH_SRC_ON_FAIL:-}" ]; then
    ( cd "\$TOUCH_SRC_ON_FAIL" && "$TF" state rm terraform_data.z >/dev/null 2>&1 )
  fi
  echo "Error: Failed to persist state: AccessDenied (simulated)"
  exit 1
fi
status=0
"$TF" "\$@" || status=\$?
if [ "\$1 \$2" == "state mv" ] && [ -n "\${TOUCH_DEST:-}" ]; then
  ( cd "\$TOUCH_DEST" && "$TF" state rm terraform_data.y >/dev/null 2>&1 )
fi
if [ "\$1 \$2" == "state push" ] && [ \$status -eq 0 ] && [ -n "\${LAND_THEN_FAIL_IN:-}" ] && [ "\$PWD" == "\$LAND_THEN_FAIL_IN" ]; then
  echo "Error: failed to write the state digest (simulated, after the state was written)"
  exit 1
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

# Takes each `terraform_data.<from>` of a spec out of the source's code and
# declares it in the destination's as `<to>`, with the input it had: the code
# the push of a move carries.
move_code() {
  local repo="$1" spec="$2" from="" to=""
  while IFS=$'\t' read -r from to; do
    [ -n "$from" ] || continue
    from=${from#terraform_data.}
    to=${to#terraform_data.}
    sed -i "/\"terraform_data\" \"${from}\" /d" "$repo/src/main.tf"
    grep -q "\"terraform_data\" \"${to}\" " "$repo/dst/main.tf" \
      || echo "resource \"terraform_data\" \"${to}\" { input = \"${from}\" }" >> "$repo/dst/main.tf"
  done <<< "$(node "$HERE/state-move.mjs" spec "$spec" 2>/dev/null | sed -n '2,$p')"
}

# Runs the removal with a move, from the source's folder, as run_terraform_process does.
move() {
  local repo="$1" requested="$2" spec="$3"
  : > "$FAKE_TF_LOG"; : > "$FAKE_TF_LOG.serials"
  if [ "${KEEP_CODE:-0}" != "1" ] && [ -d "$repo/dst" ]; then move_code "$repo" "$spec"; fi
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
      echo "UPDATES $(cat "$work/updates.json" 2>/dev/null)"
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
check "src and dst saw only init and state commands, no plan, apply or refresh" "0" \
  "$(grep -v '^\.struct8-move-check\.' "$FAKE_TF_LOG" | grep -vcE ': (init|state (pull|push|mv))( |$)')"
check "the check planned both states, each in a copy of its folder" "2/2" \
  "$(grep -cE '^\.struct8-move-check\.[^:]*: plan ' "$FAKE_TF_LOG")/$(grep -cE '^\.struct8-move-check\.[^:]*: show -json ' "$FAKE_TF_LOG")"
check "and nothing anywhere applied or refreshed a state" "0" "$(grep -cE ': (apply|refresh|import)( |$)' "$FAKE_TF_LOG")"
check "the plans ran before the first write" "yes" \
  "$(awk '/: plan /{p=NR} /: state push/ && !s{s=NR} END{print (p && s && p < s) ? "yes" : "no"}' "$FAKE_TF_LOG")"
check "no copy of a folder is left in the repository" "" "$(ls -A "$repo" | grep '^\.struct8-move-check' | paste -sd, -)"
check "and the result lists no change in place" "yes" "$(printf '%s' "$r" | grep -qx 'UPDATES \[\]' && echo yes || echo no)"
check "the move runs on files, without a lock" "1" \
  "$(grep -c 'state mv -lock=false -state=../source.tfstate -state-out=../destination.tfstate -- terraform_data.x terraform_data.x' "$FAKE_TF_LOG")"
check "no file of the move is left in the source's folder" "yes" "$(printf '%s' "$r" | grep -qx 'LEFT_IN_SRC=' && echo yes || echo no)"
check "nor in the destination's" "main.tf" "$(ls -A "$repo/dst" | grep -vE '^\.terraform$' | paste -sd, -)"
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

# Each `state mv` adds one to the serial of both files; pushed at k above, a
# write by another run in between, below k, would be overwritten. Two moves
# must reach the backends at the serial one move reaches them with.
serial_steps() {
  # serial_steps <repo> -> how much each state's serial grew: `<src>/<dst>`
  echo "$(( $(holds "$1/states/src.tfstate" | cut -d: -f1) - $2 ))/$(( $(holds "$1/states/dst.tfstate" | cut -d: -f1) - $3 ))"
}
repo=$(new_repo "x keep" "y")
s=$(holds "$repo/states/src.tfstate" | cut -d: -f1); d=$(holds "$repo/states/dst.tfstate" | cut -d: -f1)
move "$repo" "" "$(spec dst terraform_data.x terraform_data.x)" > /dev/null
one=$(serial_steps "$repo" "$s" "$d")
repo=$(new_repo "x z keep" "y")
s=$(holds "$repo/states/src.tfstate" | cut -d: -f1); d=$(holds "$repo/states/dst.tfstate" | cut -d: -f1)
r=$(move "$repo" "" "$(spec dst terraform_data.x terraform_data.x terraform_data.z terraform_data.z)")
check "two moves reach the backends at the serial one move does" "yes/$one" \
  "$(contains 'STATUS=0' "$r")/$(serial_steps "$repo" "$s" "$d")"
check "and the file each push sends is one serial above the state read" "src $((s + 1)),dst $((d + 1))" \
  "$(paste -sd, - < "$FAKE_TF_LOG.serials")"
check "and both moved" "keep / x,y,z" \
  "$(holds "$repo/states/src.tfstate" | cut -d: -f2 | sed 's/terraform_data\.//g') / $(holds "$repo/states/dst.tfstate" | cut -d: -f2 | sed 's/terraform_data\.//g')"

# A destination whose code reads a file of an external repository. The run
# clones the repositories at the root and links `.external_modules` into the
# folder of the state it runs from, the source; the destination's plan in the
# check reads through a link of its own.
repo=$(new_repo "x keep" "y")
mkdir -p "$repo/.external_modules/lib"
echo "packaged" > "$repo/.external_modules/lib/code.txt"
echo 'resource "terraform_data" "ext" { input = file("${path.module}/.external_modules/lib/code.txt") }' >> "$repo/dst/main.tf"
ln -s "$repo/.external_modules" "$repo/dst/.external_modules"
( cd "$repo/dst" && "$TF" apply -auto-approve -input=false >/dev/null )
rm -rf "$repo/dst/.external_modules"
ln -s "$repo/.external_modules" "$repo/src/.external_modules"
r=$(move "$repo" "" "$(spec dst terraform_data.x terraform_data.x)")
check "a destination that reads an external repository plans through the clone" "yes" "$(contains 'STATUS=0' "$r")"
check "and holds what came" "ext,x,y" "$(holds "$repo/states/dst.tfstate" | cut -d: -f2 | sed 's/terraform_data\.//g')"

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

# jq -c writes a NUL as `\u0000`; bash would drop it and read `../../outside`.
r=$(move "$repo" "" '{"path":".\u0000./.\u0000./outside","moves":[{"from":"terraform_data.x","to":"terraform_data.x"}]}')
check "a destination that climbs out through NUL bytes is refused" "yes/0" \
  "$(contains 'PUBLISHED_FAILURE stage=request' "$r")/$(grep -c 'state' "$FAKE_TF_LOG")"

mkdir -p "$work/outside"
printf 'terraform {\n  backend "local" { path = "%s/outside.tfstate" }\n}\n' "$work" > "$work/outside/main.tf"
ln -s "$work/outside" "$repo/link" 2>/dev/null
if [ -L "$repo/link" ]; then
  r=$(move "$repo" "" "$(spec link terraform_data.x terraform_data.x)")
  check "a folder of the repository that leads outside it is refused" "yes/yes/0" \
    "$(contains 'PUBLISHED_FAILURE stage=request' "$r")/$(contains 'leads outside the repository' "$r")/$(grep -c 'state' "$FAKE_TF_LOG")"
else
  echo "SKIP - this machine makes no symbolic links, so a folder leading outside cannot be built"
fi

if command -v jq >/dev/null 2>&1; then
  printf '{"pipeline_stages":[{"states":[{"path":"src"}]},{"states":[{"path":"dst"}]}]}' > "$work/manifest.json"
  r=$(MANIFEST_PATH="$work/manifest.json" move "$repo" "" "$(spec dst terraform_data.x terraform_data.x)")
  check "a destination that is another state of the same run is refused" "yes/yes/0" \
    "$(contains 'PUBLISHED_FAILURE stage=request' "$r")/$(contains 'another state of this run' "$r")/$(grep -c 'state' "$FAKE_TF_LOG")"
else
  echo "SKIP - the run's manifest is read with jq, which this machine does not have"
fi

r=$(move "$repo" "terraform_data.x" "$(spec dst terraform_data.x terraform_data.x)")
check "a move that also names addresses to remove is refused" "yes/0" \
  "$(contains 'a move to another state also names resources to remove' "$r")/$(grep -c 'state' "$FAKE_TF_LOG")"

repo=$(new_repo "x" "y")
before_src=$(holds "$repo/states/src.tfstate")
r=$(TOUCH_DEST="$repo/dst" move "$repo" "" "$(spec dst terraform_data.x terraform_data.x)")
check "a state written while the move is prepared stops it" "yes/yes" \
  "$(contains 'STATUS=1' "$r")/$(contains 'PUBLISHED_FAILURE stage=push' "$r")"
check "with nothing pushed" "0/$before_src" "$(grep -c 'state push' "$FAKE_TF_LOG")/$(holds "$repo/states/src.tfstate")"

# ================================================================ the check
# Both states are planned over the moved files before either is written. A
# resource a plan creates, deletes or replaces stops the move; a change in
# place goes on, and the result lists it.
nothing_written() {
  # nothing_written <repo> <src before> <dst before>
  echo "$(grep -c 'state push' "$FAKE_TF_LOG")/$(holds "$1/states/src.tfstate") $(holds "$1/states/dst.tfstate")/$(ls -A "$1" | grep -c '^\.struct8-move-check')"
}

# `keep` leaves the source's code and goes nowhere: the next apply of the
# source would delete it.
repo=$(new_repo "x keep" "y")
before_src=$(holds "$repo/states/src.tfstate"); before_dst=$(holds "$repo/states/dst.tfstate")
sed -i '/"keep"/d' "$repo/src/main.tf"
r=$(move "$repo" "" "$(spec dst terraform_data.x terraform_data.x)")
check "a resource the source would delete stops the move" "yes/yes" \
  "$(contains 'STATUS=1' "$r")/$(contains 'PUBLISHED_FAILURE stage=check' "$r")"
check "and the refusal names it, its state and the change" "yes/yes" \
  "$(contains 'Error: the move would change resources in the cloud' "$r")/$(contains '  - terraform_data.keep would be deleted, in the state of src' "$r")"
check "with nothing written and no copy of a folder left" "0/$before_src $before_dst/0" "$(nothing_written "$repo")"

# An argument that forces a new resource in the destination's code.
repo=$(new_repo "x" "y")
before_src=$(holds "$repo/states/src.tfstate"); before_dst=$(holds "$repo/states/dst.tfstate")
sed -i '/"x"/d' "$repo/src/main.tf"
printf 'resource "terraform_data" "x" {\n  input            = "x"\n  triggers_replace = "elsewhere"\n}\n' >> "$repo/dst/main.tf"
r=$(KEEP_CODE=1 move "$repo" "" "$(spec dst terraform_data.x terraform_data.x)")
check "a resource the destination would replace stops the move" "yes/yes" \
  "$(contains 'STATUS=1' "$r")/$(contains '  - terraform_data.x would be replaced: deleted and created again, in the state of dst' "$r")"
check "with nothing written" "0/$before_src $before_dst/0" "$(nothing_written "$repo")"

# A resource the source declares and has not created yet: unrelated to the
# move, and the check cannot tell it apart.
repo=$(new_repo "x" "y")
echo 'resource "terraform_data" "pending" { input = "p" }' >> "$repo/src/main.tf"
r=$(move "$repo" "" "$(spec dst terraform_data.x terraform_data.x)")
check "a resource a plan would create stops the move too" "yes/yes" \
  "$(contains 'STATUS=1' "$r")/$(contains '  - terraform_data.pending would be created, in the state of src' "$r")"

# A change in place: the input of the moved resource changes in the
# destination's code.
repo=$(new_repo "x" "y")
sed -i '/"x"/d' "$repo/src/main.tf"
echo 'resource "terraform_data" "x" { input = "x-tagged" }' >> "$repo/dst/main.tf"
r=$(KEEP_CODE=1 move "$repo" "" "$(spec dst terraform_data.x terraform_data.x)")
check "a change in place lets the move go on" "yes/x,y" \
  "$(contains 'STATUS=0' "$r")/$(holds "$repo/states/dst.tfstate" | cut -d: -f2 | sed 's/terraform_data\.//g')"
check "and the result lists it, with its state" "yes" "$(contains '{"from":"dst","to":"terraform_data.x"}' "$r")"

# A plan that fails: the destination's code refers to a resource it does not
# declare.
repo=$(new_repo "x" "y")
before_src=$(holds "$repo/states/src.tfstate"); before_dst=$(holds "$repo/states/dst.tfstate")
echo 'resource "terraform_data" "reader" { input = terraform_data.nowhere.id }' >> "$repo/dst/main.tf"
r=$(move "$repo" "" "$(spec dst terraform_data.x terraform_data.x)")
check "a plan that fails stops the move" "yes/yes/yes" \
  "$(contains 'STATUS=1' "$r")/$(contains 'PUBLISHED_FAILURE stage=check' "$r")/$(contains 'Error: the plan of dst over the moved state failed' "$r")"
check "with Terraform's reason, and nothing written" "yes/0/$before_src $before_dst/0" \
  "$(contains 'nowhere' "$r")/$(nothing_written "$repo")"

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
# The app puts the components back, and the next push sends the code as it was.
echo 'resource "terraform_data" "x" { input = "x" }' >> "$repo/src/main.tf"
check "the source's plan is clean again, with its code as it was" "yes" "$(plan_is_clean "$repo/src")"

# The destination's push wrote the state and then failed: putting the source
# back would leave the resource in both states.
repo=$(new_repo "x keep" "y")
r=$(LAND_THEN_FAIL_IN="$repo/dst" move "$repo" "" "$(spec dst terraform_data.x terraform_data.x)")
check "a destination push that failed after writing counts as written" "yes/yes" \
  "$(contains 'STATUS=0' "$r")/$(contains "holds what it sent: the move went through" "$r")"
check "and the resource is in the destination only" "keep / x,y" \
  "$(holds "$repo/states/src.tfstate" | cut -d: -f2 | sed 's/terraform_data\.//g') / $(holds "$repo/states/dst.tfstate" | cut -d: -f2 | sed 's/terraform_data\.//g')"

repo=$(new_repo "x keep" "y")
r=$(LAND_THEN_FAIL_IN="$repo/src" move "$repo" "" "$(spec dst terraform_data.x terraform_data.x)")
check "a source push that failed after writing goes on to the destination" "yes/keep / x,y" \
  "$(contains 'STATUS=0' "$r")/$(holds "$repo/states/src.tfstate" | cut -d: -f2 | sed 's/terraform_data\.//g') / $(holds "$repo/states/dst.tfstate" | cut -d: -f2 | sed 's/terraform_data\.//g')"

# Another run writes the source between the two pushes: the source is not put
# back over it.
repo=$(new_repo "x z" "y")
before_dst=$(holds "$repo/states/dst.tfstate")
r=$(FAIL_PUSH_IN="$repo/dst" TOUCH_SRC_ON_FAIL="$repo/src" move "$repo" "" "$(spec dst terraform_data.x terraform_data.x)")
check "the source written by another run after the move is not written over" "yes/yes/" \
  "$(contains 'STATUS=1' "$r")/$(contains 'changed after the move wrote it' "$r")/$(holds "$repo/states/src.tfstate" | cut -d: -f2)"
check "the failure names the resource left in no state" "yes/yes" \
  "$(contains 'could not get its resources back' "$r")/$(contains '  - terraform_data.x' "$r")"
check "and the destination is untouched" "$before_dst" "$(holds "$repo/states/dst.tfstate")"

echo ""
if [ $failures -eq 0 ]; then
  echo "ALL CASES PASSED"
  exit 0
fi
echo "$failures CASE(S) FAILED"
exit 1
