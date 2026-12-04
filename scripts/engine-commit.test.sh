#!/usr/bin/env bash
# Which engine a run accepts, and what happens to a checkout it refuses. Run:
#   bash scripts/engine-commit.test.sh
#
# WHY. A published app names the engine commit it was tested with
# (docs/engine-no-release.md in the app repository). GitHub serves any commit of
# this repository's fork network by its SHA, so the step "Verify Engine Commit"
# is what keeps a commit from a fork, or from an unreviewed branch, from running
# with the customer's credentials. It is three copies of one script: engine.yml,
# the engine-run action and lambda-sync.yml. This test runs each copy, as the
# workflow has it, against a local repository with a `devlocal` branch and a
# commit off it.
#
# The manifest half ("Analyze Manifest Requirements" accepting a full commit)
# needs jq. Without jq it is skipped on a workstation and fails under CI.
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
ENGINE_YML="$ROOT/.github/workflows/engine.yml"
ENGINE_ACTION="$ROOT/.github/actions/engine-run/action.yml"
LAMBDA_SYNC="$ROOT/.github/workflows/lambda-sync.yml"

pass=0
fail=0
ok() { pass=$((pass + 1)); echo "  ok   $1"; }
bad() { fail=$((fail + 1)); echo "  FAIL $1${2:+
       $2}"; }

# The `run: |` script of the step named $2 in file $1, dedented, without CR.
step_script() {
	awk -v name="- name: $2" '
		{ sub(/\r$/, "") }
		!found && index($0, name) { found = 1; next }
		found && !inrun && match($0, /^ *run: \|$/) { inrun = 1; ind = RLENGTH - length("run: |"); next }
		inrun {
			if ($0 ~ /^[ \t]*$/) { print ""; next }
			match($0, /^ */)
			if (RLENGTH <= ind) exit
			print substr($0, ind + 3)
		}
	' "$1"
}

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

g() { git -c user.name=test -c user.email=test@example.com -c init.defaultBranch=devlocal "$@"; }

# The engine repository: two commits on devlocal, one on a branch off the first.
g init -q "$T/src"
g -C "$T/src" commit -q --allow-empty -m one
C1=$(git -C "$T/src" rev-parse HEAD)
g -C "$T/src" commit -q --allow-empty -m two
C2=$(git -C "$T/src" rev-parse HEAD)
g -C "$T/src" checkout -q -b elsewhere "$C1"
g -C "$T/src" commit -q --allow-empty -m three
C3=$(git -C "$T/src" rev-parse HEAD)
g -C "$T/src" checkout -q devlocal

# Runs the verify script of $1 with the engine checked out at $3 in folder $2,
# requesting $4. Sets OUT and RC; DIR_LEFT says whether the checkout survived.
run_verify() {
	local script=$1 dir=$2 head=$3 requested=$4 work
	work=$(mktemp -d "$T/work.XXXX")
	git clone -q "$T/src" "$work/$dir"
	git -C "$work/$dir" checkout -q --detach "$head"
	OUT=$(cd "$work" && ENGINE_DIR="$dir" ENGINE_REF_REQUESTED="$requested" bash -eo pipefail -c "$script" 2>&1)
	RC=$?
	if [ -d "$work/$dir" ]; then DIR_LEFT=yes; else DIR_LEFT=no; fi
}

expect_accept() {
	local label=$1; shift
	run_verify "$@"
	if [ "$RC" -eq 0 ] && [ "$DIR_LEFT" = yes ] && [[ "$OUT" == *"commit $3"* ]]; then ok "$label"; else bad "$label" "rc=$RC dir=$DIR_LEFT: $OUT"; fi
}

expect_refuse() {
	local label=$1; shift
	run_verify "$@"
	if [ "$RC" -ne 0 ] && [ "$DIR_LEFT" = no ]; then ok "$label"; else bad "$label" "rc=$RC dir=$DIR_LEFT: $OUT"; fi
}

VERIFY_ENGINE=$(step_script "$ENGINE_YML" '🔒 Verify Engine Commit')
VERIFY_ACTION=$(step_script "$ENGINE_ACTION" '🔒 Verify Engine Commit')
VERIFY_SYNC=$(step_script "$LAMBDA_SYNC" '🔒 Verify Engine Commit')

echo 'the three copies are one script'
for pair in "the engine-run action:$VERIFY_ACTION" "lambda-sync.yml:$VERIFY_SYNC"; do
	label=${pair%%:*}
	body=${pair#*:}
	if [ -n "$VERIFY_ENGINE" ] && [ "$body" = "$VERIFY_ENGINE" ]; then
		ok "$label has the script of engine.yml"
	else
		bad "$label has the script of engine.yml" "$(diff <(echo "$VERIFY_ENGINE") <(echo "$body") | head -5)"
	fi
done

for entry in "engine.yml:.struct8-engine:$VERIFY_ENGINE" "lambda-sync.yml:.engine:$VERIFY_SYNC"; do
	file=${entry%%:*}
	rest=${entry#*:}
	dir=${rest%%:*}
	script=${rest#*:}
	echo
	echo "$file, engine checked out in $dir"
	expect_accept "the tip of devlocal, by its commit" "$script" "$dir" "$C2" "$C2"
	expect_accept "an older commit of devlocal" "$script" "$dir" "$C1" "$C1"
	expect_accept "a channel name" "$script" "$dir" "$C2" devlocal
	expect_refuse "a commit off devlocal, and the checkout is deleted" "$script" "$dir" "$C3" "$C3"
	expect_refuse "a checkout other than the commit asked for" "$script" "$dir" "$C2" "$C1"
	expect_refuse "a branch that is not a channel" "$script" "$dir" "$C3" elsewhere
	expect_refuse "a short commit" "$script" "$dir" "$C1" "${C1:0:7}"
	expect_refuse "a commit in capitals" "$script" "$dir" "$C1" "$(echo "$C1" | tr 'a-f' 'A-F')"
done

echo
echo '"Analyze Manifest Requirements" with a commit in the manifest'
if ! command -v jq >/dev/null 2>&1; then
	if [ -n "${CI:-}" ]; then
		bad 'jq is installed' 'the manifest half needs jq'
	else
		echo '  skip no jq on this machine; CI runs this half'
	fi
else
	for file in "$ENGINE_YML" "$ENGINE_ACTION"; do
		analyze=$(step_script "$file" '🧐 Analyze Manifest Requirements')
		for case in "$C1:0" "abc1234:1" "elsewhere:1" "dev:0"; do
			ref=${case%%:*}
			want=${case#*:}
			client=$(mktemp -d "$T/client.XXXX")
			g init -q "$client"
			g -C "$client" commit -q --allow-empty -m base
			mkdir -p "$client/st"
			printf '{"engine_ref":"%s","action":"plan"}\n' "$ref" > "$client/st/manifest.json"
			g -C "$client" add st/manifest.json
			g -C "$client" commit -q -m manifest
			: > "$client/out"
			OUT=$(cd "$client" && GITHUB_OUTPUT="$client/out" GITHUB_TOKEN=unused ENGINE_REF_INPUT=main bash -eo pipefail -c "$analyze" 2>&1)
			RC=$?
			name="$(basename "$file"): engine_ref '$ref'"
			if [ "$want" = 0 ]; then
				if [ "$RC" -eq 0 ] && grep -qx "engine_ref=$ref" "$client/out"; then ok "$name is accepted"; else bad "$name is accepted" "rc=$RC: $OUT"; fi
			else
				if [ "$RC" -ne 0 ]; then ok "$name is refused"; else bad "$name is refused" "$OUT"; fi
			fi
		done
	done
fi

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
