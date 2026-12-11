#!/usr/bin/env bash
#
# Proves which action reaches which branch of PASSO 3.
#
# WHY THIS EXISTS. The dispatch used to have no `else`, so an action the engine
# did not know ran init and target auth, matched nothing, and the run finished
# GREEN having done nothing -- while the app waited for a file that was never
# going to arrive. That failure is invisible in every log; the only thing that
# catches it is asserting the routing itself.
#
# HOW. It lifts the top-level `if/elif/else/fi` keywords out of pipeline.sh and
# rebuilds the chain with one marker per branch. So the CONDITIONS under test are
# the real ones, copied from the file, while the bodies are not executed -- which
# is what lets this run with no AWS, no Terraform and no jq.
#
# WHAT IT DOES NOT COVER. What each branch does once reached. That is the job of
# scan-account.test.mjs for the scan, and of a real run for the rest.
#
# Usage:
#   bash scripts/pipeline-dispatch.test.sh

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PIPELINE="$HERE/pipeline.sh"
failures=0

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

# ---------------------------------------------------------------- the chain
#
# From the PASSO 3 marker to the `)` that closes the subshell, keeping only the
# branch keywords at exactly eight spaces of indent. Inner conditionals sit at
# ten or more, so they are left behind with the bodies.
chain_file="$(mktemp)"
trap 'rm -f "$chain_file"' EXIT

awk '/PASSO 3: EXECU/{f=1} f && /^    \)$/{exit} f' "$PIPELINE" \
  | grep -E '^        (if|elif|else|fi)' > "$chain_file"

branch_count=$(grep -cE '^        (if|elif)' "$chain_file")
has_else=$(grep -cE '^        else$' "$chain_file")

check "the chain still ends in an else, so no action falls through in silence" "1" "$has_else"

# Rebuild: every branch keyword kept verbatim, every body replaced by a marker.
runner="$(mktemp)"
trap 'rm -f "$chain_file" "$runner"' EXIT
{
  echo 'action="$1"'
  n=0
  while IFS= read -r line; do
    case "$line" in
      *fi) echo "$line" ;;
      *)
        n=$((n + 1))
        echo "$line"
        echo "  echo BRANCH_$n"
        ;;
    esac
  done < "$chain_file"
} > "$runner"

fired() { bash "$runner" "$1" 2>/dev/null; }

# --------------------------------------------------------------- the routing
check "plan reaches the plan branch"        "BRANCH_1" "$(fired plan)"
check "drift shares it, as -refresh-only"   "BRANCH_1" "$(fired drift)"
check "code_import starts as a plan"        "BRANCH_1" "$(fired code_import)"
check "apply reaches the apply branch"      "BRANCH_2" "$(fired apply)"
check "import reaches the draft branch"     "BRANCH_3" "$(fired import)"
check "read reaches THE SAME branch"        "BRANCH_3" "$(fired read)"
check "scan reaches the scan branch"        "BRANCH_4" "$(fired scan)"
check "scan_cluster reaches its own branch" "BRANCH_5" "$(fired scan_cluster)"
check "compare_chart reaches its own branch" "BRANCH_6" "$(fired compare_chart)"
check "destroy reaches the destroy branch"  "BRANCH_7" "$(fired destroy)"

# The one that used to pass in silence.
check "an unknown action reaches the else"  "BRANCH_8" "$(fired quietly-wrong)"
check "an empty action reaches it too"      "BRANCH_8" "$(fired '')"
check "scan-cluster, with a hyphen, is not the cluster scan" "BRANCH_8" "$(fired scan-cluster)"
check "compare-chart, with a hyphen, is not the comparison" "BRANCH_8" "$(fired compare-chart)"

# Seven conditions plus the else, which is the eighth marker but not an `elif`.
# Here so that a branch added without a case above fails this instead of being
# routed by an expectation nobody wrote.
check "and the chain has exactly the seven conditions this test knows about" "7" "$branch_count"

# ------------------------------------------------- the init skip, structurally
#
# Asserted by reading rather than by running: the init sits above PASSO 3, in the
# middle of credential handling that cannot be lifted out the way the chain can.
# A structural check is weaker, and it is here because the alternative is nothing.
init_guard=$(awk '/PASSO 1: TERRAFORM INIT/{f=1} f && /PASSO 2: PREPARA/{exit} f' "$PIPELINE" \
  | grep -c 'if \[ "$action" == "scan" \]; then')
check "a scan skips terraform init, which has nothing to initialise" "1" "$init_guard"

cluster_init=$(awk '/PASSO 1: TERRAFORM INIT/{f=1} f && /PASSO 2: PREPARA/{exit} f' "$PIPELINE" \
  | grep -c 'elif \[ "\$action" == "scan_cluster" \]; then')
check "the cluster scan skips it too -- its folder holds no Terraform either" "1" "$cluster_init"

compare_init=$(awk '/PASSO 1: TERRAFORM INIT/{f=1} f && /PASSO 2: PREPARA/{exit} f' "$PIPELINE" \
  | grep -c 'elif \[ "\$action" == "compare_chart" \]; then')
check "the chart comparison skips it too -- its folder holds manifests, not Terraform" "1" "$compare_init"

cluster_backend=$(grep -cE '^        scan\|scan_cluster\|compare_chart\|traffic\) return 0 ;;' "$PIPELINE")
check "and both run with no backend, like the account scan" "1" "$cluster_backend"

traffic_init=$(awk '/PASSO 1: TERRAFORM INIT/{f=1} f && /PASSO 2: PREPARA/{exit} f' "$PIPELINE" \
  | grep -c 'elif \[ "\$action" == "traffic" \]; then')
check "traffic skips it too -- the folder HAS Terraform, and the write does not use it" "1" "$traffic_init"

# ---------------------------------------------- traffic leaves before the chain
#
# It is NOT one of the branches above: it runs between the credentials and PASSO
# 3 and exits there, because writing a traffic split is not a Terraform
# operation. Asserted so that removing that exit shows up HERE -- without it,
# `traffic` falls through to the else and gets reported as an action the engine
# does not know, which is the opposite of true.
# Its own `exit 0`, inside its `if`: the move to another state exits in the
# same stretch, just above.
traffic_exit=$(awk '/PASSO 2: PREPARA/{f=1} f && /PASSO 3: EXECU/{exit} f' "$PIPELINE" | tr -d '\r' \
  | awk '/^        if \[ "\$action" == "traffic" \]; then$/{t=1; next} t && /^            exit 0$/{e=1} t && /^        fi$/{t=0} END{print e ? "yes" : "no"}')
check "traffic runs and exits before PASSO 3, so it never reaches the chain" "yes" "$traffic_exit"

# ------------------------------------------ state_rm leaves before the chain
#
# The same arrangement as traffic, one step earlier: right after init and
# BEFORE the credentials of PASSO 2, because removing from the state touches
# only the state, and the action exists for the runs where the state's own
# cloud is what fails. Removing the exit sends it to the else.
init_to_passo2=$(awk '/PASSO 1: TERRAFORM INIT/{f=1} f && /PASSO 2: PREPARA/{exit} f' "$PIPELINE" | tr -d '\r')
state_rm_exit=$(printf '%s\n' "$init_to_passo2" \
  | grep -cE '^        if \[ "\$action" == "state_rm" \] && ! is_state_move "\$state_mv_json"; then$|^            remove_from_state "\$path" "\$state_rm_addresses" "\$label" "" "\$repo_root" \|\| exit \$\?$|^            exit 0$')
check "state_rm without a move runs and exits before PASSO 2, so it signs in to nothing and never reaches the chain" "3" "$state_rm_exit"

state_rm_after_init=$(printf '%s\n' "$init_to_passo2" | awk '/INIT_STATUS -ne 0/{i=NR} /"\$action" == "state_rm" \] && ! is_state_move/ && /^        if/{s=NR} END{print (i && s && i < s) ? "yes" : "no"}')
check "and only after init has reached the state" "yes" "$state_rm_after_init"

# A move plans both states before it writes them, and a plan reads the cloud:
# it leaves after the sign-in of PASSO 2, before the traffic split and the
# chain. Removing that exit sends it to the else.
passo2_to_passo3=$(awk '/PASSO 2: PREPARA/{f=1} f && /PASSO 3: EXECU/{exit} f' "$PIPELINE" | tr -d '\r')
move_exit=$(printf '%s\n' "$passo2_to_passo3" | awk '
  /^            sign_in_providers_left_in_state "\$label"$/ {s=NR}
  /^        if \[ "\$action" == "state_rm" \]; then$/ {m=NR}
  /^            remove_from_state "\$path" "\$state_rm_addresses" "\$label" "\$state_mv_json" "\$repo_root" \|\| exit \$\?$/ {r=NR}
  /^        if \[ "\$action" == "traffic" \]; then$/ {t=NR}
  END {print (s && m && r && t && s < m && m < r && r < t) ? "yes" : "no"}')
check "a move runs and exits after the sign-in of PASSO 2, before traffic and the chain" "yes" "$move_exit"

# ---------------------------------- the sign-in for providers left in the state
#
# In PASSO 2, after the manifest's own credentials (it never replaces them) and
# before the target sign-in. Placed after the target sign-in it would still
# work, but placed before `additional_auth` it would read the state for a token
# the manifest was about to bring.
passo2=$(awk '/PASSO 2: PREPARA/{f=1} f && /PASSO 3: EXECU/{exit} f' "$PIPELINE" | tr -d '\r')
order=$(printf '%s\n' "$passo2" | awk '
  /done < <\(echo "\$additional_auth"/ {a=NR}
  /^            sign_in_providers_left_in_state "\$label"$/ {s=NR}
  /local script_file="\$AUTH_SCRIPTS/ {t=NR}
  END {print (a && s && t && a < s && s < t) ? "yes" : "no"}')
check "the sign-in for providers left in the state sits between additional_auth and the target" "yes" "$order"

# The list a client reads when their engine is older than the action the app
# sent. Naming only what the chain serves would tell them the NAME is wrong,
# when what is old is the engine.
serves_traffic=$(grep -c "read, scan, scan_cluster, compare_chart, traffic, state_rm\." "$PIPELINE")
check "the unknown-action message names scan_cluster, compare_chart, traffic and state_rm among what is served" "1" "$serves_traffic"

# --------------------------------------------- the dependency lock retry
# A readonly init refuses two different changes, and only one of them was
# recognised. Changing a provider's VERSION says "does not match configured
# version constraint"; ADDING one says "Provider dependency changes detected"
# -- and that fell straight through to a plain failure. The effect was that a
# state holding only AWS could never take a Lambda whose code comes from a
# repository, because the archive_file brings hashicorp/archive with it.
#
# Measured on the runner on 2026-09-05: init installed BOTH providers and then
# died refusing to record the new one, so nothing was wrong with the
# configuration -- only with what the engine was willing to write down.
#
# The text lives in PROVIDER_SET_CHANGED, which the init of the move to
# another state reads too.
lock_retry=$(grep -c '^PROVIDER_SET_CHANGED=".*Provider dependency changes detected"$' "$PIPELINE")
check "the lock retry recognises a provider being ADDED, not only re-versioned" "1" "$lock_retry"
lock_retry_init=$(grep -c 'grep -qE "\$PROVIDER_SET_CHANGED" \./\.struct8-live\.log' "$PIPELINE")
check "the init of the stage reads that text in its own log" "1" "$lock_retry_init"

# The other half, and the reason this is a list of phrases instead of a
# catch-all: a package whose checksum does not match what the lock recorded has
# to fail the run. Re-running init with -upgrade on THAT would record the
# impostor and hand it the deploy role.
retry_line=$(grep 'grep -qE "does not match configured version constraint' "$PIPELINE" | head -1)
checksum_on_retry=$(printf '%s' "$retry_line" | grep -c 'checksum' || true)
check "a checksum mismatch stays OFF the retry path" "0" "$checksum_on_retry"

echo
if [ "$failures" -eq 0 ]; then
  echo "ALL CASES PASSED"
  exit 0
fi
echo "$failures CASE(S) FAILED"
exit 1
