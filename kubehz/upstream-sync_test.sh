#!/usr/bin/env bash
# upstream-sync_test.sh: tests for kubehz/sync-upstream.sh,
# kubehz/verify-sync.sh, kubehz/open-pr.sh and the run: blocks of
# .github/workflows/kubehz-upstream-sync.yml. The test reads each block from
# the workflow file and runs it as the runner does (bash -e), against a fake
# origin (a bare repository), a fake upstream and a local stub of the GitHub
# API. No network. Needs python3 with PyYAML, curl and jq.
#
#   kubehz/upstream-sync_test.sh
#
# Go and gofmt are stubs: `go mod tidy` drops each go.mod line with "cloud",
# `go test` fails when the tree has the file fail-test, and `go list -deps`
# lists a cloud package when the tree has the file cloud-dep.
#
# The fake upstream tags, all on v1.0.0:
#   v1.0.1  changes paths that the fork removed (kms/, cmd/sops/main.go, a
#           workflow), adds new ones there, changes go.mod and a kept file:
#           the script resolves it all (exit 0)
#   v1.0.2  changes line 2 of s.txt, which the fork changes: a conflict (exit 2)
#   v1.0.3  adds fail-test: go test fails (exit 3)
#   v1.0.4  adds cloud-dep: the dependency gate fails (exit 3)
#   v1.0.5-rc.1 (not a release tag) and, on origin, v1.0.0-age.1 (a fork tag)
#
# The backticks in single quotes are markdown code spans, not expansions.
# shellcheck disable=SC2016
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
WORKFLOW="${WORKFLOW:-$ROOT/.github/workflows/kubehz-upstream-sync.yml}"
WORK=$(mktemp -d)
server_pid=""
cleanup() {
  if [[ -n "$server_pid" ]]; then kill "$server_pid" 2>/dev/null || true; fi
  rm -rf "$WORK"
}
trap cleanup EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=author GIT_AUTHOR_EMAIL=author@example.com
export GIT_COMMITTER_NAME=committer GIT_COMMITTER_EMAIL=committer@example.com
fails=0
pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*"; fails=$((fails + 1)); }
commit() { git add -A && git commit -q -m "$1"; }
MARK='<!-- kubehz-upstream-sync -->'
TITLE="upstream-sync: the weekly sync needs a hand"

# The stub API: each request goes to requests.jsonl; scenario.json answers.
cat >"$WORK/stub.py" <<'EOF'
import json, sys, http.server
work = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def handle_one(self, method):
        n = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(n).decode() if n else ""
        path = self.path.split("?")[0]
        with open(f"{work}/requests.jsonl", "a") as f:
            f.write(json.dumps({"method": method, "path": path, "query": self.path.partition("?")[2],
                                "body": json.loads(body) if body else None}) + "\n")
        scenario = json.load(open(f"{work}/scenario.json"))
        status, payload = scenario.get(f"{method} {path}", [404, {"message": "Not Found"}])
        out = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)
    def do_GET(self): self.handle_one("GET")
    def do_POST(self): self.handle_one("POST")
s = http.server.HTTPServer(("127.0.0.1", 0), H)
open(f"{work}/port", "w").write(str(s.server_address[1]))
s.serve_forever()
EOF
python3 "$WORK/stub.py" "$WORK" &
server_pid=$!
for _ in $(seq 50); do [[ -s "$WORK/port" ]] && break; sleep 0.1; done
[[ -s "$WORK/port" ]] || { echo "the stub server did not start"; exit 1; }
API="http://127.0.0.1:$(cat "$WORK/port")"
# scenario <extra json entries>: the base answers plus the extra ones.
scenario() {
  jq -n --argjson extra "${1:-{\}}" '{
    "GET /repos/o/r/labels/ci-red%3Aupstream-sync": [200, {"name": "ci-red:upstream-sync"}],
    "GET /repos/o/r/issues": [200, []],
    "POST /repos/o/r/issues": [201, {"number": 1, "html_url": "https://example.test/o/r/issues/1"}],
    "GET /repos/o/r/pulls": [200, []],
    "POST /repos/o/r/pulls": [201, {"number": 42, "html_url": "https://example.test/o/r/pull/42"}]
  } + $extra' >"$WORK/scenario.json"
}
issue_posts() { jq -c 'select(.method == "POST" and (.path | startswith("/repos/o/r/issues")))' "$WORK/requests.jsonl"; }
issue_titles() { jq -r 'select(.method == "POST" and .path == "/repos/o/r/issues") | .body.title' "$WORK/requests.jsonl"; }
issue_body() { jq -r 'select(.method == "POST" and .path == "/repos/o/r/issues") | .body.body' "$WORK/requests.jsonl"; }
issue_labels() { jq -c 'select(.method == "POST" and .path == "/repos/o/r/issues") | .body.labels' "$WORK/requests.jsonl"; }
pr_posts() { jq -c 'select(.method == "POST" and .path == "/repos/o/r/pulls") | .body' "$WORK/requests.jsonl"; }
# itext <job>: the issue text that the job wrote for the report job.
itext() { cat "$WORK/rt/issue/$1.md" 2>/dev/null || true; }

# The stubs of go and gofmt.
mkdir -p "$WORK/bin"
cat >"$WORK/bin/go" <<'EOF'
#!/bin/sh
case "$1 $2" in
  "mod tidy") sed -i '/cloud/d' go.mod; exit 0 ;;
  "vet ./...") exit 0 ;;
  "test ./...") if [ -e fail-test ]; then echo "--- FAIL: TestFake"; exit 1; fi; exit 0 ;;
  "list -deps") echo github.com/getsops/sops/v3; if [ -e cloud-dep ]; then echo cloud.google.com/go/kms; fi; exit 0 ;;
esac
echo "go stub: unknown command: $*" >&2
exit 2
EOF
printf '#!/bin/sh\nexit 0\n' >"$WORK/bin/gofmt"
chmod +x "$WORK/bin/go" "$WORK/bin/gofmt"

# The fake upstream.
git init -q -b main "$WORK/up"
(
  cd "$WORK/up"
  mkdir -p kms cmd/sops/common .github/workflows
  printf 'line1\nline2\nline3\n' >s.txt
  printf 'module m\n\nrequire (\n\ta v1\n\tcloud v1\n)\n' >go.mod
  printf 'package kms\n' >kms/a.go
  printf 'package main\n' >cmd/sops/main.go
  printf 'package common\n' >cmd/sops/common/c.go
  printf 'name: cli\n' >.github/workflows/cli.yml
  commit "upstream base" && git tag v1.0.0
  git checkout -q -b r1 v1.0.0
  printf 'package kms // v1.0.1\n' >kms/a.go && printf 'package kms\n' >kms/new.go
  printf 'package main // v1.0.1\n' >cmd/sops/main.go
  printf 'package common // v1.0.1\n' >cmd/sops/common/c.go
  printf 'name: cli v1.0.1\n' >.github/workflows/cli.yml && printf 'name: new\n' >.github/workflows/new.yml
  mkdir -p functional-tests && printf 'x\n' >functional-tests/x
  printf 'module m\n\nrequire (\n\ta v2\n\tcloud v2\n)\n' >go.mod
  commit "upstream: v1.0.1" && git tag v1.0.1
  git checkout -q -b r2 v1.0.0 && sed -i 's/^line2$/line2 upstream/' s.txt && commit "upstream: line2" && git tag v1.0.2
  git checkout -q -b r3 v1.0.0 && printf 'x\n' >fail-test && commit "upstream: fail-test" && git tag v1.0.3
  git checkout -q -b r4 v1.0.0 && printf 'x\n' >cloud-dep && commit "upstream: cloud-dep" && git tag v1.0.4
  git checkout -q -b r5 v1.0.4 && printf 'rc\n' >rc.txt && commit "upstream: rc" && git tag v1.0.5-rc.1
)

# The fake origin: main = v1.0.0 (the mirror). kubehz/age-only = v1.0.0 minus
# the removed paths, with the fork patch on s.txt, go.mod without the cloud
# line, the contract tests, the scripts under test and the kubehz workflow.
git init -q --bare -b kubehz/age-only "$WORK/origin.git"
git clone -q "$WORK/up" "$WORK/seed"
(
  cd "$WORK/seed"
  git checkout -q -b kubehz/age-only v1.0.0
  git rm -q -r kms cmd/sops/main.go .github/workflows/cli.yml
  sed -i 's/^line2$/line2 kubehz/' s.txt
  sed -i '/cloud/d' go.mod
  printf 'package sops\n\nfunc TestExtractMetadataRejectsUnsupportedKeyTypes(t *T) {}\nfunc TestCreationRuleRejectsUnsupportedKeyTypes(t *T) {}\nfunc TestServerRejectsUnsupportedKeyType(t *T) {}\n' >contract_test.go
  mkdir -p kubehz .github/workflows
  cp "$HERE/sync-upstream.sh" "$HERE/trimmed-paths.sh" "$HERE/verify-sync.sh" "$HERE/open-issue.sh" "$HERE/open-pr.sh" kubehz/
  cp "$WORKFLOW" .github/workflows/kubehz-upstream-sync.yml
  commit "age-only build and the sync scripts"
  git tag v1.0.0-age.1
  git push -q "$WORK/origin.git" kubehz/age-only v1.0.0-age.1
  git push -q "$WORK/origin.git" "$(git rev-parse 'v1.0.0^{commit}'):refs/heads/main"
)
BASE0=$(git -C "$WORK/origin.git" rev-parse kubehz/age-only)
# A pre-receive hook refuses each ref named in reject-refs, as GitHub refuses
# a push without the workflows permission.
: >"$WORK/reject-refs"
cat >"$WORK/origin.git/hooks/pre-receive" <<EOF
#!/bin/sh
while read -r old new ref; do
  if grep -qxF "\$ref" "$WORK/reject-refs"; then
    echo "refusing to allow a GitHub App to create or update workflow without workflows permission (\$ref)" >&2
    exit 1
  fi
done
exit 0
EOF
chmod +x "$WORK/origin.git/hooks/pre-receive"

# fresh <dir>: what actions/checkout leaves on a new runner (all branches and
# tags of origin, no upstream remote). checkout <dir>: the same, plus the
# upstream remote that the state job adds (here the fake upstream).
fresh() {
  rm -rf "$1"
  git clone -q "$WORK/origin.git" "$1"
}
checkout() {
  fresh "$1"
  git -C "$1" remote add upstream "$WORK/up"
}

# step <name> <dir> [VAR=value...]: run one run: block of the workflow in <dir>.
# Sets rc, OUT (stdout + stderr) and OUTPUTS (the GITHUB_OUTPUT of the step).
# RUNNER_TEMP is $WORK/rt for every job, so a test can hand the bundle of
# the test job to the publish job.
step() {
  local name=$1 dir=$2
  shift 2
  python3 - "$WORKFLOW" "$name" >"$WORK/step.sh" <<'EOF'
import sys, yaml
jobs = yaml.safe_load(open(sys.argv[1]))["jobs"]
match = [s for j in jobs.values() for s in j["steps"] if s.get("name") == sys.argv[2]]
assert len(match) == 1, f"no single step named {sys.argv[2]!r}"
print(match[0]["run"])
EOF
  mkdir -p "$WORK/rt"
  : >"$WORK/output"
  rc=0
  OUT=$(cd "$dir" && env PATH="$WORK/bin:$PATH" RUNNER_TEMP="$WORK/rt" GITHUB_OUTPUT="$WORK/output" \
    GITHUB_STEP_SUMMARY="$WORK/summary" GITHUB_API_URL="$API" GITHUB_REPOSITORY=o/r \
    RUN_URL=https://example.test/run PREFIX="" ISSUE_LABEL=ci-red:upstream-sync ISSUE_MARKER="$MARK" \
    STUCK_DAYS=14 TARGET_BRANCH=kubehz/age-only UPSTREAM="$WORK/up" "$@" \
    bash --noprofile --norc -e "$WORK/step.sh" 2>&1) || rc=$?
  OUTPUTS=$(cat "$WORK/output")
}
output() { sed -n "s/^$1=//p" <<<"$OUTPUTS" | tail -n1; }
# reset_api: a new scenario, no requests, and no issue texts of other cases.
reset_api() { : >"$WORK/requests.jsonl"; scenario "${1:-}"; rm -rf "$WORK/rt/issue"; }
short() { tail -n "${2:-3}" <<<"$1" | tr '\n' ' '; }
at() { git -C "$1" cat-file -e "HEAD:$2" 2>/dev/null; }

# --- state ------------------------------------------------------------------
# Upstream has a tag named origin/kubehz/age-only (on v1.0.1). The state job
# fetches all upstream tags; the full ref keeps the tag from shadowing the
# base.
git -C "$WORK/up" tag origin/kubehz/age-only 'v1.0.1^{commit}'
reset_api
checkout "$WORK/c0"
step "Read the sync state" "$WORK/c0"
if [[ $rc -eq 0 && "$(output base)" == v1.0.0 && "$(output target)" == v1.0.4 && -z "$(output skip)" &&
  "$(output fork_sha)" == "$BASE0" ]]; then
  pass "state: base v1.0.0 on kubehz/age-only, target v1.0.4 (the rc tag and the fork tag do not count), the branch pinned"
else fail "state: rc=$rc outputs=[$(tr '\n' ' ' <<<"$OUTPUTS")] $(short "$OUT")"; fi
step "Read the sync state" "$WORK/c0" INPUT_TAG=v1.0.0
if [[ $rc -eq 0 && "$(output skip)" == true ]]; then pass "state: a tag that kubehz/age-only has is skipped"; else fail "state skip: rc=$rc"; fi
step "Read the sync state" "$WORK/c0" INPUT_TAG=v1.0.5-rc.1
if [[ $rc -ne 0 && "$OUT" == *"not a vX.Y.Z tag"* ]]; then pass "state: an rc tag is refused"; else fail "state rc tag: rc=$rc $(short "$OUT")"; fi
if [[ "$(git -C "$WORK/c0" rev-parse -q --verify refs/tags/origin/kubehz/age-only)" == "$(git -C "$WORK/up" rev-parse 'v1.0.1^{commit}')" ]]; then
  pass "state: the upstream tag origin/kubehz/age-only was fetched and did not shadow the base (pinned above)"
else fail "state: the tag was not fetched; the shadow case did not run"; fi
git -C "$WORK/up" tag -d origin/kubehz/age-only >/dev/null

ago() { date -u -d "$1 days ago" +%Y-%m-%dT%H:%M:%SZ; }
pr_json() {
  jq -cn --argjson n "$1" --arg h "$2" --arg repo "$3" --arg c "$(ago "$4")" \
    '{number: $n, head: {ref: $h, repo: {full_name: $repo}}, base: {ref: "kubehz/age-only"}, created_at: $c, html_url: ("https://example.test/o/r/pull/" + ($n | tostring))}'
}
reset_api "{\"GET /repos/o/r/pulls\": [200, [$(pr_json 5 sync/v1.0.1 o/r 3)]]}"
step "Check for an open sync PR" "$WORK/c0" GH_TOKEN=t TAG=v1.0.4
if [[ $rc -eq 0 && "$(output open)" == true && -z "$(itext state)" ]] &&
  jq -r 'select(.path == "/repos/o/r/pulls") | .query' "$WORK/requests.jsonl" | grep -q 'base=kubehz%2Fage-only'; then
  pass "open PR: a young sync PR into kubehz/age-only stops a new sync, with no issue text"
else fail "open PR young: rc=$rc text=[$(itext state)] $(short "$OUT")"; fi
reset_api "{\"GET /repos/o/r/pulls\": [200, [$(pr_json 5 sync/v1.0.1 o/r 15)]]}"
step "Check for an open sync PR" "$WORK/c0" GH_TOKEN=t TAG=v1.0.4
if [[ $rc -eq 1 && "$(itext state)" == *"The sync PR #5 (sync/v1.0.1) is open for 15 days"* && -z "$(issue_posts)" ]]; then
  pass "open PR: a sync PR open for 15 days: an issue text, a failed step, no issue call in the job"
else fail "open PR stuck: rc=$rc text=[$(itext state)] $(short "$OUT")"; fi
git -C "$WORK/seed" push -q "$WORK/origin.git" "kubehz/age-only:refs/heads/sync/v1.0.4"
checkout "$WORK/c0b"
reset_api
step "Check for an open sync PR" "$WORK/c0b" GH_TOKEN=t TAG=v1.0.4
if [[ $rc -eq 1 && "$(itext state)" == *"sync/v1.0.4 exists"* ]]; then
  pass "open PR: the branch of the target without an open PR writes an issue text"
else fail "open PR leftover branch: rc=$rc text=[$(itext state)]"; fi
git -C "$WORK/origin.git" update-ref -d refs/heads/sync/v1.0.4

# --- test: rule 1 and go.mod, resolved by the script, and the bundle ------------
reset_api
checkout "$WORK/c1"
# A local tag named origin/kubehz/age-only (on v1.0.1) must not shadow the
# base of the merge: with it, a short name would say that the branch has
# v1.0.1 already.
git -C "$WORK/c1" fetch -q "$WORK/up" 'refs/tags/v1.0.1:refs/tags/origin/kubehz/age-only'
step "Merge and test" "$WORK/c1" TAG=v1.0.1 FORK_SHA="$BASE0"
report="$WORK/rt/sync/report.md"
base_sha="$BASE0"
c1="$WORK/c1"
if [[ "$(output rc)" == 0 && "$(git -C "$c1" log -1 --format=%P HEAD | wc -w)" == 2 && "$base_sha" == "$BASE0" ]] &&
  ! at "$c1" kms/a.go && ! at "$c1" kms/new.go && ! at "$c1" cmd/sops/main.go && ! at "$c1" functional-tests/x &&
  ! at "$c1" .github/workflows/cli.yml && ! at "$c1" .github/workflows/new.yml &&
  at "$c1" .github/workflows/kubehz-upstream-sync.yml &&
  [[ "$(git -C "$c1" show HEAD:cmd/sops/common/c.go)" == "package common // v1.0.1" ]]; then
  pass "rule 1: the removed paths stay removed (also new files and workflows of upstream), kept files take upstream's change"
else fail "rule 1: rc=$(output rc) tree=[$(git -C "$c1" ls-files | tr '\n' ' ')] $(short "$OUT" 6)"; fi
if git -C "$c1" show HEAD:go.mod | grep -q 'a v2' && ! git -C "$c1" show HEAD:go.mod | grep -q cloud &&
  grep -q 'the side of upstream, then go mod tidy' "$report" && grep -q 'Removed again (rule 1 of the merge guide): 6 paths' "$report"; then
  pass "go.mod: upstream's side, then go mod tidy; the report counts the removed paths"
else fail "go.mod: $(git -C "$c1" show HEAD:go.mod | tr '\n' ' ') report=$(tr '\n' ' ' <"$report")"; fi
step "Bundle the merge" "$WORK/c1" TAG=v1.0.1 FORK_SHA="$base_sha"
head=$(output head)
cp "$WORK/rt/sync/sync.bundle" "$WORK/good.bundle"
tag1=$(git -C "$WORK/up" rev-parse 'v1.0.1^{commit}')
# The prerequisites are the header lines "-<commit> ..." before the first empty line.
prereqs=$(sed -n '2,/^$/p' "$WORK/good.bundle" | grep -aoE '^-[0-9a-f]{40}' | cut -c2- | sort | tr '\n' ' ')
if [[ $rc -eq 0 && "$head" == "$(git -C "$c1" rev-parse HEAD)" &&
  "$(git bundle list-heads "$WORK/good.bundle" | awk '{print $2}')" == refs/heads/sync/v1.0.1 &&
  "$prereqs" == "$(printf '%s\n' "$BASE0" "$tag1" | sort | tr '\n' ' ')" ]]; then
  pass "bundle: one ref, the merge commit, with the base and the tag as prerequisites"
else fail "bundle: rc=$rc head=$head prereqs=$prereqs $(short "$OUT")"; fi

# --- publish: the check of the merge on a new runner ------------------------------
# verify <dir> <head> [base]: the bundle in $WORK/rt/sync, then the step.
verify() {
  reset_api
  step "Verify the merge" "$1" TAG="${TAG_V:-v1.0.1}" HEAD_SHA="$2" FORK_SHA="${3:-$base_sha}"
}
fresh "$WORK/p1"
# The same tag on the runner of the publish job: the check reads the full ref.
git -C "$WORK/p1" fetch -q "$WORK/up" 'refs/tags/v1.0.1:refs/tags/origin/kubehz/age-only'
verify "$WORK/p1" "$head"
if [[ $rc -eq 0 && "$(git -C "$WORK/p1" rev-parse refs/kubehz-sync/tested)" == "$head" && -z "$(itext publish)" &&
  "$OUT" == *"verify-sync: OK"* ]]; then
  pass "verify: the merge of the test job (removed paths, go.mod after tidy) passes on a new runner"
else fail "verify good: rc=$rc $(short "$OUT" 6)"; fi
if [[ "$(git -C "$WORK/p1" symbolic-ref --short HEAD)" == kubehz/age-only && -z "$(git -C "$WORK/p1" status --porcelain)" &&
  "$(cat "$WORK/p1/cmd/sops/common/c.go")" == "package common" ]]; then
  pass "verify: the merged tree is not checked out"
else fail "verify: the checkout changed"; fi

step "Push the branch and open the PR" "$WORK/p1" GH_TOKEN=t TAG=v1.0.1 BASE=v1.0.0 HEAD_SHA="$head" DRY_RUN=true
if [[ $rc -eq 0 && -z "$(pr_posts)" ]] && ! git -C "$WORK/origin.git" rev-parse -q --verify refs/heads/sync/v1.0.1 >/dev/null; then
  pass "dry run: nothing pushed, no PR"
else fail "dry run: rc=$rc $(short "$OUT")"; fi
step "Push the branch and open the PR" "$WORK/p1" GH_TOKEN=t TAG=v1.0.1 BASE=v1.0.0 HEAD_SHA="$head" DRY_RUN=false
pr=$(pr_posts)
if [[ $rc -eq 0 && "$(git -C "$WORK/origin.git" rev-parse refs/heads/sync/v1.0.1)" == "$head" &&
  "$(jq -r '.head + " " + .base' <<<"$pr")" == "sync/v1.0.1 kubehz/age-only" && "$(output pr)" == 42 ]] &&
  jq -r .body <<<"$pr" | grep -q 'v1.0.1-age.1' && jq -r .body <<<"$pr" | grep -q 'kernpilot/lok8s' &&
  jq -r .body <<<"$pr" | grep -q 'read their diff' && [[ -z "$(issue_posts)" ]]; then
  pass "clean: the checked commit is on origin, the PR into kubehz/age-only names the tag, the lok8s bump and the go.mod review"
else fail "clean push: rc=$rc pr=$pr $(short "$OUT")"; fi
reset_api '{"POST /repos/o/r/pulls": [403, {"message": "GitHub Actions is not permitted to create or approve pull requests."}]}'
step "Push the branch and open the PR" "$WORK/p1" GH_TOKEN=t TAG=v1.0.1 BASE=v1.0.0 HEAD_SHA="$head" DRY_RUN=false
if [[ $rc -eq 1 && "$(itext publish)" == *"not permitted to create or approve pull requests"* && -z "$(issue_posts)" ]]; then
  pass "refused PR: an issue text, and a failed step"
else fail "refused PR: rc=$rc text=[$(itext publish)] $(short "$OUT")"; fi
git -C "$WORK/origin.git" update-ref -d refs/heads/sync/v1.0.1
echo refs/heads/sync/v1.0.1 >"$WORK/reject-refs"
reset_api
step "Push the branch and open the PR" "$WORK/p1" GH_TOKEN=t TAG=v1.0.1 BASE=v1.0.0 HEAD_SHA="$head" DRY_RUN=false
if [[ $rc -eq 1 && "$(itext publish)" == *"workflows permission"* && -z "$(pr_posts)" ]] &&
  ! git -C "$WORK/origin.git" rev-parse -q --verify refs/heads/sync/v1.0.1 >/dev/null; then
  pass "refused push: no branch, no PR, an issue text that names the token limit"
else fail "refused push: rc=$rc text=[$(itext publish)] $(short "$OUT")"; fi
: >"$WORK/reject-refs"

# --- publish: merges that the check refuses ----------------------------------------
git clone -q "$WORK/c1" "$WORK/evil"
git -C "$WORK/evil" fetch -q "$WORK/up" 'refs/tags/*:refs/tags/*'
# bad_bundle <commit>: the bundle of the publish job, with refs/heads/sync/v1.0.1.
bad_bundle() {
  git -C "$WORK/evil" update-ref refs/heads/sync/v1.0.1 "$1"
  git -C "$WORK/evil" bundle create -q "$WORK/rt/sync/sync.bundle" refs/heads/sync/v1.0.1 "^$BASE0" "^$tag1" 2>/dev/null
}
# amend <message> <command...>: the merge commit of the test job, changed by
# the command, as a new merge commit with the same parents.
amend() {
  git -C "$WORK/evil" checkout -q -B evil "$head"
  (cd "$WORK/evil" && "${@:2}")
  git -C "$WORK/evil" add -A
  git -C "$WORK/evil" commit -q --amend -m "$1"
  git -C "$WORK/evil" rev-parse HEAD
}

cp "$WORK/good.bundle" "$WORK/rt/sync/sync.bundle"
fresh "$WORK/p2"
verify "$WORK/p2" "$BASE0"
if [[ $rc -eq 1 && "$OUT" == *"but the test job reported"* && "$(itext publish)" == *"did not accept the merge commit"* ]]; then
  pass "verify: a commit that is not the reported one fails, with an issue text"
else fail "verify reported: rc=$rc $(short "$OUT" 5)"; fi

evil=$(amend "a kept file changes" sh -c 'printf "line1\nevil\n" >s.txt')
bad_bundle "$evil"
fresh "$WORK/p3"
verify "$WORK/p3" "$evil"
if [[ $rc -eq 1 && "$OUT" == *"M s.txt"* && "$OUT" == *"changes other than the removed paths"* ]]; then
  pass "verify: a change to a kept file fails, and the log names it"
else fail "verify kept file: rc=$rc $(short "$OUT" 5)"; fi

evil=$(amend "a kept file goes" git rm -q cmd/sops/common/c.go)
bad_bundle "$evil"
fresh "$WORK/p4"
verify "$WORK/p4" "$evil"
if [[ $rc -eq 1 && "$OUT" == *"D cmd/sops/common/c.go"* ]]; then
  pass "verify: the removal of a path that the fork keeps fails"
else fail "verify kept removal: rc=$rc $(short "$OUT" 5)"; fi

evil=$(amend "a new replace" sh -c 'printf "\nreplace a => evil.example/a v9\n" >>go.mod')
bad_bundle "$evil"
fresh "$WORK/p5"
verify "$WORK/p5" "$evil"
if [[ $rc -eq 1 && "$OUT" == *"replace directive that no parent has: a => evil.example/a v9"* ]]; then
  pass "verify: a replace directive in go.mod that no parent has fails"
else fail "verify replace: rc=$rc $(short "$OUT" 5)"; fi

evil=$(amend "a removed path comes back" sh -c 'mkdir -p kms && printf "package kms\n" >kms/back.go')
bad_bundle "$evil"
fresh "$WORK/p6"
verify "$WORK/p6" "$evil"
if [[ $rc -eq 1 && "$OUT" == *"A kms/back.go"* ]]; then
  pass "verify: a path that the fork removed, in the tree, fails"
else fail "verify trimmed path: rc=$rc $(short "$OUT" 5)"; fi

one=$(git -C "$WORK/evil" commit-tree "${head}^{tree}" -p "$BASE0" -m "not a merge")
bad_bundle "$one"
fresh "$WORK/p7"
verify "$WORK/p7" "$one"
if [[ $rc -eq 1 && "$OUT" == *"has 1 parents"* ]]; then pass "verify: a commit that is not a merge fails"; else fail "verify one parent: rc=$rc $(short "$OUT" 5)"; fi

printf 'not a bundle\n' >"$WORK/rt/sync/sync.bundle"
fresh "$WORK/p8"
verify "$WORK/p8" "$head"
if [[ $rc -eq 1 && "$OUT" == *"the bundle is not valid here"* ]]; then pass "verify: a broken bundle fails"; else fail "verify broken: rc=$rc $(short "$OUT" 5)"; fi

# A conflict that the sync does not resolve (s.txt in v1.0.2), resolved by
# hand to the side of the fork: the check refuses it before the tree.
tag2=$(git -C "$WORK/up" rev-parse 'v1.0.2^{commit}')
git -C "$WORK/evil" checkout -q -B sync/v1.0.2 "$BASE0"
git -C "$WORK/evil" merge -q --no-ff --no-edit v1.0.2 >/dev/null 2>&1 || true
git -C "$WORK/evil" checkout -q --ours s.txt
git -C "$WORK/evil" add s.txt
git -C "$WORK/evil" commit -q --no-edit
ours=$(git -C "$WORK/evil" rev-parse HEAD)
git -C "$WORK/evil" bundle create -q "$WORK/rt/sync/sync.bundle" refs/heads/sync/v1.0.2 "^$BASE0" "^$tag2" 2>/dev/null
fresh "$WORK/p9"
TAG_V=v1.0.2 verify "$WORK/p9" "$ours"
if [[ $rc -eq 1 && "$OUT" == *"conflicts outside the removed paths and go.mod and go.sum"* && "$OUT" == *"  s.txt"* ]]; then
  pass "verify: a conflict on a path that the sync does not resolve fails"
else fail "verify conflict path: rc=$rc $(short "$OUT" 5)"; fi

# go.mod keeps the conflict as git merge-tree wrote it: the tree equals the
# merge there, so only the marker check sees it.
# (merge-tree exits 1 on a conflict.)
conflicted=$(git -C "$WORK/evil" merge-tree --write-tree --no-messages "$BASE0" "$tag1" | head -n1) || true
evil=$(amend "go.mod keeps the conflict" sh -c "git cat-file blob '${conflicted}:go.mod' >go.mod")
bad_bundle "$evil"
fresh "$WORK/p10"
verify "$WORK/p10" "$evil"
if [[ $rc -eq 1 && "$OUT" == *"files of the merge have conflict markers"* && "$OUT" == *"  go.mod"* ]] &&
  git -C "$WORK/evil" show "$evil:go.mod" | grep -q '^<<<<<<<'; then
  pass "verify: a conflict marker left in go.mod fails"
else fail "verify markers: rc=$rc $(short "$OUT" 5)"; fi

# A path from upstream with an LF and a workflow command in its name, under a
# removed directory: upstream tag v1.0.6 adds it, the merge keeps it, so the
# check fails with the path in its message. The message is escaped. (The tag
# goes away after the case: it is not a release for the other cases.)
git -C "$WORK/up" checkout -q -b r6 v1.0.0
printf 'x\n' >"$WORK/up/kms/"$'evil\n::warning::injected 100%'
git -C "$WORK/up" add -A
git -C "$WORK/up" commit -q -m "upstream: a path in kms/"
git -C "$WORK/up" tag v1.0.6
git -C "$WORK/evil" fetch -q "$WORK/up" 'refs/tags/v1.0.6:refs/tags/v1.0.6'
git -C "$WORK/evil" checkout -q -B sync/v1.0.6 "$BASE0"
git -C "$WORK/evil" merge -q --no-ff --no-edit v1.0.6
inj=$(git -C "$WORK/evil" rev-parse HEAD)
git -C "$WORK/evil" bundle create -q "$WORK/rt/sync/sync.bundle" refs/heads/sync/v1.0.6 "^$BASE0" "^$(git -C "$WORK/up" rev-parse 'v1.0.6^{commit}')" 2>/dev/null
fresh "$WORK/p11"
TAG_V=v1.0.6 verify "$WORK/p11" "$inj"
if [[ $rc -eq 1 && "$(grep -c '^::warning' <<<"$OUT")" -eq 0 && "$OUT" == *"removed: kms/evil%0A::warning::injected 100%25"* &&
  "$(grep -c '^::' "$WORK/rt/issue/publish.md")" -eq 0 && "$(itext publish)" == *"evil%0A::warning::injected"* ]]; then
  pass "verify: a path with an LF and a command is escaped in the log and the issue text"
else fail "verify escape: rc=$rc $(grep -n '::' <<<"$OUT" | head -n 5 | tr '\n' ' ')"; fi
git -C "$WORK/up" tag -d v1.0.6 >/dev/null

# git merge-tree reports a conflict that the check cannot classify to a
# path. A git wrapper on PATH answers merge-tree with the real tree and a
# crafted rest, exit 1: (a) no conflicted file and no message, (b) a
# CONFLICT message with no path, (c) a message that is cut short. The good
# merge must fail in each case: the check fails closed.
REAL_GIT=$(command -v git)
mkdir -p "$WORK/bin-mt"
cat >"$WORK/bin-mt/git" <<EOF
#!/bin/bash
if [[ "\$1" == merge-tree ]]; then
  tree=\$("$REAL_GIT" merge-tree --write-tree --no-messages "\${@: -2}" | head -n1)
  case "\$MT_MODE" in
    a) printf '%s\\0\\0' "\$tree" ;;
    b) printf '%s\\0\\0%s\\0%s\\0%s\\0' "\$tree" 0 'CONFLICT (unknown)' 'CONFLICT (unknown): no path' ;;
    c) printf '%s\\0go.mod\\0\\0%s\\0%s\\0' "\$tree" 2 go.mod ;;
  esac
  exit 1
fi
exec "$REAL_GIT" "\$@"
EOF
chmod +x "$WORK/bin-mt/git"
for c in "a|names no path" "b|names no path (CONFLICT (unknown))" "c|a message that the check cannot read"; do
  cp "$WORK/good.bundle" "$WORK/rt/sync/sync.bundle"
  fresh "$WORK/pm"
  reset_api
  step "Verify the merge" "$WORK/pm" TAG=v1.0.1 HEAD_SHA="$head" FORK_SHA="$base_sha" MT_MODE="${c%%|*}" \
    PATH="$WORK/bin-mt:$WORK/bin:$PATH"
  if [[ $rc -eq 1 && "$OUT" == *"${c#*|}"* && "$(itext publish)" == *"did not accept the merge commit"* ]]; then
    pass "verify: an unclassified conflict fails closed (${c%%|*}: ${c#*|})"
  else fail "verify unclassified ${c%%|*}: rc=$rc $(short "$OUT" 4)"; fi
done
# The wrapper passes the real output through in no case above; the good
# merge without it still passes (checked at the top of this block).

# The branch moved after the merge (a later change of the fork). A merge
# into the older commit misses it: the check refuses it, although the older
# commit is a commit of the branch, because the first parent must be the
# pinned base.
git -C "$WORK/seed" checkout -q kubehz/age-only
printf 'later\n' >"$WORK/seed/later.txt"
git -C "$WORK/seed" add later.txt
git -C "$WORK/seed" commit -q -m "a later change of the fork"
git -C "$WORK/seed" push -q "$WORK/origin.git" kubehz/age-only
BASE1=$(git -C "$WORK/origin.git" rev-parse kubehz/age-only)
cp "$WORK/good.bundle" "$WORK/rt/sync/sync.bundle"
fresh "$WORK/p12"
verify "$WORK/p12" "$head" "$BASE1"
if [[ $rc -eq 1 && "$OUT" == *"the first parent is ${BASE0}, but the base of this run is ${BASE1}"* ]]; then
  pass "verify: a merge into an older commit of the branch fails (the first parent must be the pinned base)"
else fail "verify stale base: rc=$rc $(short "$OUT" 5)"; fi
# The test job merges into the pinned base, also when the branch moved after
# the state job read it.
reset_api
checkout "$WORK/c5"
step "Merge and test" "$WORK/c5" TAG=v1.0.3 FORK_SHA="$BASE0"
if [[ "$(output rc)" == 3 && "$(git -C "$WORK/c5" rev-parse 'HEAD^1')" == "$BASE0" &&
  "$(git -C "$WORK/c5" rev-parse refs/remotes/origin/kubehz/age-only)" == "$BASE0" ]]; then
  pass "test: the merge goes into the pinned base, not into the newer branch"
else fail "test pinned: rc=$(output rc) $(short "$OUT" 5)"; fi

# --- test: a conflict that needs a person ------------------------------------------
reset_api
checkout "$WORK/c2"
step "Merge and test" "$WORK/c2" TAG=v1.0.2 FORK_SHA="$BASE0"
apply_rc=$(output rc)
if [[ "$apply_rc" == 2 && ! -e "$WORK/c2/.git/MERGE_HEAD" && -z "$(git -C "$WORK/c2" status --porcelain)" ]] &&
  grep -qF -- '- `s.txt`' "$report"; then
  pass "conflict: exit 2, the merge is stopped, the report names s.txt"
else fail "conflict: rc=$apply_rc status=[$(git -C "$WORK/c2" status --porcelain | tr '\n' ' ')] $(short "$OUT" 5)"; fi
step "Write the issue text for a sync that needs a hand" "$WORK/c2" TAG=v1.0.2 RC="$apply_rc"
if [[ $rc -eq 1 && "$(itext test)" == *"needs a person (sync-upstream.sh exit 2)"* && "$(itext test)" == *'- `s.txt`'* ]]; then
  pass "conflict: an issue text with the reason and the file, and a failed step"
else fail "conflict text: rc=$rc text=[$(itext test | head -n 6 | tr '\n' ' ')]"; fi

# --- test: the gates ------------------------------------------------------------------
reset_api
checkout "$WORK/c3"
step "Merge and test" "$WORK/c3" TAG=v1.0.3 FORK_SHA="$BASE0"
if [[ "$(output rc)" == 3 ]] && grep -qF '`go test ./...` failed' "$report"; then
  pass "gates: a failed go test is exit 3"
else fail "gates go test: rc=$(output rc) $(short "$OUT" 5)"; fi
reset_api
checkout "$WORK/c4"
step "Merge and test" "$WORK/c4" TAG=v1.0.4 FORK_SHA="$BASE0"
if [[ "$(output rc)" == 3 ]] && grep -q 'the dependency gate found 1 packages' "$report"; then
  pass "gates: a cloud package in go list -deps is exit 3"
else fail "gates deps: rc=$(output rc) $(short "$OUT" 5)"; fi

# --- report: the one issue of the workflow ------------------------------------------------
fresh "$WORK/r1"
reset_api
mkdir -p "$WORK/rt/issue"
printf '### The sync of v1.0.2 needs a hand\n\nconflict text\n' >"$WORK/rt/issue/test.md"
step "Open or update the issue" "$WORK/r1" GH_TOKEN=t TAG=v1.0.2 RESULTS="state=success test=failure publish=skipped"
if [[ $rc -eq 0 && "$(issue_titles)" == "$TITLE" && "$(issue_labels)" == '["ci-red:upstream-sync"]' &&
  "$(issue_body | head -n1)" == "$MARK" ]] && issue_body | grep -q 'conflict text'; then
  pass "report: one labelled issue with the constant title, the marker line and the text of the job"
else fail "report: rc=$rc titles=[$(issue_titles)] $(short "$OUT")"; fi
reset_api
step "Open or update the issue" "$WORK/r1" GH_TOKEN=t TAG=v1.0.4 RESULTS="state=success test=success publish=failure"
if [[ $rc -eq 0 && "$(issue_titles)" == "$TITLE" ]] && issue_body | grep -q 'The job publish ended with the result: failure'; then
  pass "report: a failed job without a text gets a line"
else fail "report failure: rc=$rc $(short "$OUT")"; fi
reset_api
step "Open or update the issue" "$WORK/r1" GH_TOKEN=t TAG=v1.0.4 RESULTS="state=success test=skipped publish=skipped"
if [[ $rc -eq 0 && ! -s "$WORK/requests.jsonl" ]]; then pass "report: no job needs a hand: no request"; else fail "report none: rc=$rc"; fi

# --- the structure ------------------------------------------------------------------------
if python3 - "$WORKFLOW" <<'EOF'; then pass "structure: permissions, tokens, upstream code, credentials, the check before the token, pins"; else fail "structure (see the lines above)"; fi
import re, sys, yaml
wf = yaml.safe_load(open(sys.argv[1]))
jobs = wf["jobs"]
errors = []
want = {
    "state": {"contents": "read", "pull-requests": "read"},
    "test": {"contents": "read"},
    "publish": {"contents": "write", "pull-requests": "write"},
    "report": {"contents": "read", "issues": "write"},
}
if wf.get("permissions") != {}:
    errors.append("the workflow gives permissions; each job states its own")
if set(jobs) != set(want):
    errors.append(f"jobs: {sorted(jobs)}")
for name, perms in want.items():
    if jobs.get(name, {}).get("permissions") != perms:
        errors.append(f"the permissions of {name}: {jobs.get(name, {}).get('permissions')}")
if "secrets." in yaml.safe_dump(wf.get("env", {})):
    errors.append("a secret in the env of the workflow")
if wf["env"].get("TARGET_BRANCH") != "kubehz/age-only":
    errors.append("the target branch is not kubehz/age-only")
# The test job runs upstream code: no secret, no token, no cache.
test = jobs["test"]
dump = yaml.safe_dump(test)
for word in ("secrets.", "github.token", "GH_TOKEN", "GITHUB_TOKEN"):
    if word in dump:
        errors.append(f"{word} in the test job")
if wf.get("cache-mode") != "none" or test.get("cache-mode") != "none":
    errors.append("the workflow or the test job has access to the Actions cache")
if "base_sha" in (test.get("outputs") or {}) or "fork_sha" in (test.get("outputs") or {}):
    errors.append("the test job reports the base; the state job pins it")
if test.get("env", {}).get("FORK_SHA") != "${{ needs.state.outputs.fork_sha }}":
    errors.append("the test job does not merge into the base of the state job")
setup = [s for s in test["steps"] if str(s.get("uses", "")).startswith("actions/setup-go@")]
if len(setup) != 1 or setup[0].get("with", {}).get("cache") is not False:
    errors.append("setup-go in the test job saves a cache")
if not [s for s in test["steps"] if s.get("name") == "Merge and test"][0].get("timeout-minutes"):
    errors.append("the merge step has no timeout-minutes")
# No other job runs upstream code or go, and publish never changes the
# checkout. (A printf, an echo or a comment line only names a command.)
for name, job in jobs.items():
    for s in job["steps"]:
        run = s.get("run", "")
        code = "\n".join(l for l in run.splitlines() if not re.match(r"\s*(printf|echo|#)", l))
        if name != "test" and (re.search(r"sync-upstream\.sh|\bgo(fmt)? ", code)
                               or str(s.get("uses", "")).startswith("actions/setup-go@")):
            errors.append(f"upstream code can run in the job {name}")
        if name == "publish" and re.search(r"\bgit (checkout|switch|merge|reset|restore|worktree)\b", run):
            errors.append(f"the job {name} changes the checkout: {s.get('name')!r}")
pub = jobs["publish"]
if "test" not in pub["needs"] or "needs.test.outputs.rc == '0'" not in pub["if"] or "always()" in pub["if"]:
    errors.append(f"publish runs without a passed test job: {pub['if']}")
names = [s.get("name") for s in pub["steps"]]
verify = names.index("Verify the merge")
if "kubehz/verify-sync.sh" not in pub["steps"][verify]["run"]:
    errors.append("the check step does not run kubehz/verify-sync.sh")
if pub.get("env", {}).get("FORK_SHA") != "${{ needs.state.outputs.fork_sha }}":
    errors.append("the check does not take the base from the state job")
for word in ("secrets.", "github.token", "GH_TOKEN", "GITHUB_TOKEN"):
    if word in yaml.safe_dump(pub.get("env") or {}):
        errors.append(f"{word} in the env of the publish job")
first_token = min(i for i, s in enumerate(pub["steps"]) if "GH_TOKEN" in (s.get("env") or {}))
if first_token < verify:
    errors.append("a step with the token comes before the check of the merge")
allowed = {"Check for an open sync PR": "${{ github.token }}",
           "Push the branch and open the PR": "${{ secrets.UPSTREAM_SYNC_TOKEN || github.token }}",
           "Open or update the issue": "${{ github.token }}"}
seen = set()
for name, job in jobs.items():
    for s in job["steps"]:
        tok = (s.get("env") or {}).get("GH_TOKEN")
        if tok is not None:
            seen.add(s.get("name"))
            if allowed.get(s.get("name")) != tok:
                errors.append(f"GH_TOKEN in {s.get('name')!r}: {tok}")
if seen != set(allowed):
    errors.append(f"GH_TOKEN steps: {sorted(seen)}")
for name, job in jobs.items():
    for s in job["steps"]:
        for line in s.get("run", "").splitlines():
            if "open-issue.sh" in line and (name != "report" or
                    '"${PREFIX}upstream-sync: the weekly sync needs a hand"' not in line or '"$ISSUE_LABEL"' not in line):
                errors.append(f"an issue call in {name}: {line.strip()}")
for name, job in jobs.items():
    if job.get("runs-on") != "ubuntu-latest":
        errors.append(f"{name}: the job runs on GitHub-hosted runners only")
    for s in job["steps"]:
        u = s.get("uses", "")
        if u and not re.search(r"@[0-9a-f]{40}$", u):
            errors.append(f"not pinned by SHA: {u}")
        if u.startswith("actions/checkout@") and s.get("with", {}).get("persist-credentials") is not False:
            errors.append(f"a checkout in {name} keeps credentials")
        if "${{" in s.get("run", ""):
            errors.append(f"an expression in the run: block of {s.get('name')!r}")
    if name != "report":
        keep = [s for s in job["steps"] if s.get("with", {}).get("name") == f"issue-{name}"]
        if len(keep) != 1 or keep[0].get("if") != "always()":
            errors.append(f"{name} does not keep its issue text on each result")
rep = jobs["report"]
if set(rep["needs"]) != set(jobs) - {"report"} or "always()" not in rep["if"] or "cancelled" not in rep["if"]:
    errors.append("the report job does not run after every job, on a failure and on a cancel")
if "'<!-- kubehz-upstream-sync -->'" not in wf["env"]["ISSUE_MARKER"] or "dry-run" not in wf["env"]["ISSUE_MARKER"]:
    errors.append(f"ISSUE_MARKER: {wf['env']['ISSUE_MARKER']}")
for e in errors:
    print("  " + e)
sys.exit(1 if errors else 0)
EOF

if [[ $fails -gt 0 ]]; then
  echo "${fails} check(s) failed"
  exit 1
fi
echo "all checks passed"
