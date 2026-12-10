#!/usr/bin/env bash
# upstream-sync_test.sh: tests for kubehz/sync-upstream.sh, kubehz/open-pr.sh
# and the run: blocks of .github/workflows/kubehz-upstream-sync.yml. The test
# reads each block from the workflow file and runs it as the runner does
# (bash -e), against a fake origin (a bare repository), a fake upstream and a
# local stub of the GitHub API. No network. Needs python3 with PyYAML, curl
# and jq.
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
scenario() {
  jq -n --argjson extra "${1:-{\}}" '{
    "GET /repos/o/r/labels/ci-red%3Aupstream-sync": [200, {"name": "ci-red:upstream-sync"}],
    "GET /repos/o/r/issues": [200, []],
    "POST /repos/o/r/issues": [201, {"number": 1, "html_url": "https://example.test/o/r/issues/1"}],
    "GET /repos/o/r/pulls": [200, []],
    "POST /repos/o/r/pulls": [201, {"number": 42, "html_url": "https://example.test/o/r/pull/42"}]
  } + $extra' >"$WORK/scenario.json"
}
issue_titles() { jq -r 'select(.method == "POST" and .path == "/repos/o/r/issues") | .body.title' "$WORK/requests.jsonl"; }
issue_body() { jq -r 'select(.method == "POST" and .path == "/repos/o/r/issues") | .body.body' "$WORK/requests.jsonl"; }
issue_labels() { jq -c 'select(.method == "POST" and .path == "/repos/o/r/issues") | .body.labels' "$WORK/requests.jsonl"; }
pr_posts() { jq -c 'select(.method == "POST" and .path == "/repos/o/r/pulls") | .body' "$WORK/requests.jsonl"; }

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
  cp "$HERE/sync-upstream.sh" "$HERE/open-issue.sh" "$HERE/open-pr.sh" kubehz/
  cp "$WORKFLOW" .github/workflows/kubehz-upstream-sync.yml
  commit "age-only build and the sync scripts"
  git tag v1.0.0-age.1
  git push -q "$WORK/origin.git" kubehz/age-only v1.0.0-age.1
  git push -q "$WORK/origin.git" "$(git rev-parse 'v1.0.0^{commit}'):refs/heads/main"
)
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

checkout() {
  rm -rf "$1"
  git clone -q "$WORK/origin.git" "$1"
  git -C "$1" remote add upstream "$WORK/up"
}
step() {
  local name=$1 dir=$2
  shift 2
  python3 - "$WORKFLOW" "$name" >"$WORK/step.sh" <<'EOF'
import sys, yaml
steps = yaml.safe_load(open(sys.argv[1]))["jobs"]["sync"]["steps"]
match = [s for s in steps if s.get("name") == sys.argv[2]]
assert len(match) == 1, f"no single step named {sys.argv[2]!r}"
print(match[0]["run"])
EOF
  mkdir -p "$WORK/rt"
  : >"$WORK/output"
  rc=0
  OUT=$(cd "$dir" && env PATH="$WORK/bin:$PATH" RUNNER_TEMP="$WORK/rt" GITHUB_OUTPUT="$WORK/output" \
    GITHUB_STEP_SUMMARY="$WORK/summary" GITHUB_API_URL="$API" GITHUB_REPOSITORY=o/r \
    RUN_URL=https://example.test/run PREFIX="" ISSUE_LABEL=ci-red:upstream-sync STUCK_DAYS=14 \
    TARGET_BRANCH=kubehz/age-only "$@" \
    bash --noprofile --norc -e "$WORK/step.sh" 2>&1) || rc=$?
  OUTPUTS=$(cat "$WORK/output")
}
output() { sed -n "s/^$1=//p" <<<"$OUTPUTS" | tail -n1; }
# The helpers and the reports stay in $WORK/rt across the cases, as in one job.
reset_api() { : >"$WORK/requests.jsonl"; scenario "${1:-}"; }
prepare() { checkout "$1"; step "Keep the helpers" "$1"; }
short() { tail -n "${2:-3}" <<<"$1" | tr '\n' ' '; }
at() { git -C "$1" cat-file -e "HEAD:$2" 2>/dev/null; }

# --- Read the sync state --------------------------------------------------
reset_api
prepare "$WORK/c0"
step "Read the sync state" "$WORK/c0"
if [[ $rc -eq 0 && "$(output base)" == v1.0.0 && "$(output target)" == v1.0.4 && -z "$(output skip)" ]]; then
  pass "state: base v1.0.0 on kubehz/age-only, target v1.0.4 (the rc tag and the fork tag do not count)"
else fail "state: rc=$rc outputs=[$(tr '\n' ' ' <<<"$OUTPUTS")] $(short "$OUT")"; fi
step "Read the sync state" "$WORK/c0" INPUT_TAG=v1.0.0
if [[ $rc -eq 0 && "$(output skip)" == true ]]; then pass "state: a tag that kubehz/age-only has is skipped"; else fail "state skip: rc=$rc"; fi
step "Read the sync state" "$WORK/c0" INPUT_TAG=v1.0.5-rc.1
if [[ $rc -ne 0 && "$OUT" == *"not a vX.Y.Z tag"* ]]; then pass "state: an rc tag is refused"; else fail "state rc tag: rc=$rc $(short "$OUT")"; fi

# --- Check for an open sync PR --------------------------------------------
ago() { date -u -d "$1 days ago" +%Y-%m-%dT%H:%M:%SZ; }
pr_json() {
  jq -cn --argjson n "$1" --arg h "$2" --arg repo "$3" --arg c "$(ago "$4")" \
    '{number: $n, head: {ref: $h, repo: {full_name: $repo}}, base: {ref: "kubehz/age-only"}, created_at: $c, html_url: ("https://example.test/o/r/pull/" + ($n | tostring))}'
}
reset_api "{\"GET /repos/o/r/pulls\": [200, [$(pr_json 5 sync/v1.0.1 o/r 3)]]}"
step "Check for an open sync PR" "$WORK/c0" GH_TOKEN=t TAG=v1.0.4
if [[ $rc -eq 0 && "$(output open)" == true && -z "$(issue_titles)" ]] &&
  jq -r 'select(.path == "/repos/o/r/pulls") | .query' "$WORK/requests.jsonl" | grep -q 'base=kubehz%2Fage-only'; then
  pass "open PR: a young sync PR into kubehz/age-only stops a new sync, with no issue"
else fail "open PR young: rc=$rc issues=[$(issue_titles)] $(short "$OUT")"; fi
reset_api "{\"GET /repos/o/r/pulls\": [200, [$(pr_json 5 sync/v1.0.1 o/r 15)]]}"
step "Check for an open sync PR" "$WORK/c0" GH_TOKEN=t TAG=v1.0.4
if [[ $rc -eq 1 && "$(issue_titles)" == "upstream-sync: the sync PR #5 waits for a merge" &&
  "$(issue_labels)" == '["ci-red:upstream-sync"]' && "$(output issued)" == true ]]; then
  pass "open PR: a sync PR open for 15 days: a labelled issue and a failed step"
else fail "open PR stuck: rc=$rc issues=[$(issue_titles)] $(short "$OUT")"; fi
git -C "$WORK/seed" push -q "$WORK/origin.git" "kubehz/age-only:refs/heads/sync/v1.0.4"
prepare "$WORK/c0b"
reset_api
step "Check for an open sync PR" "$WORK/c0b" GH_TOKEN=t TAG=v1.0.4
if [[ $rc -eq 1 && "$(issue_titles)" == "upstream-sync: the sync of v1.0.4 needs a hand" ]]; then
  pass "open PR: the branch of the target without an open PR opens an issue"
else fail "open PR leftover branch: rc=$rc issues=[$(issue_titles)] $(short "$OUT")"; fi
git -C "$WORK/origin.git" update-ref -d refs/heads/sync/v1.0.4

# --- Merge and test: rule 1 and go.mod, resolved by the script -------------
reset_api
prepare "$WORK/c1"
step "Merge and test" "$WORK/c1" TAG=v1.0.1
report=$(output report)
c1="$WORK/c1"
if [[ "$(output rc)" == 0 && "$(git -C "$c1" log -1 --format=%P HEAD | wc -w)" == 2 ]] &&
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
step "Push the branch and open the PR" "$WORK/c1" GH_TOKEN=t TAG=v1.0.1 BASE=v1.0.0 REPORT="$report" DRY_RUN=false
pr=$(pr_posts)
if [[ $rc -eq 0 && "$(git -C "$WORK/origin.git" rev-parse refs/heads/sync/v1.0.1)" == "$(git -C "$c1" rev-parse HEAD)" &&
  "$(jq -r '.head + " " + .base' <<<"$pr")" == "sync/v1.0.1 kubehz/age-only" && "$(output pr)" == 42 ]] &&
  jq -r .body <<<"$pr" | grep -q 'v1.0.1-age.1' && jq -r .body <<<"$pr" | grep -q 'kernpilot/lok8s'; then
  pass "clean: the branch is on origin, the PR goes into kubehz/age-only and names the tag and the lok8s bump"
else fail "clean push: rc=$rc pr=$pr $(short "$OUT")"; fi
reset_api '{"POST /repos/o/r/pulls": [403, {"message": "GitHub Actions is not permitted to create or approve pull requests."}]}'
step "Push the branch and open the PR" "$WORK/c1" GH_TOKEN=t TAG=v1.0.1 BASE=v1.0.0 REPORT="$report" DRY_RUN=false
if [[ $rc -eq 1 && "$(issue_titles)" == "upstream-sync: the sync of v1.0.1 needs a hand" && "$(output issued)" == true ]]; then
  pass "refused PR: a labelled issue and a failed step"
else fail "refused PR: rc=$rc issues=[$(issue_titles)] $(short "$OUT")"; fi
git -C "$WORK/origin.git" update-ref -d refs/heads/sync/v1.0.1
echo refs/heads/sync/v1.0.1 >"$WORK/reject-refs"
reset_api
step "Push the branch and open the PR" "$WORK/c1" GH_TOKEN=t TAG=v1.0.1 BASE=v1.0.0 REPORT="$report" DRY_RUN=false
if [[ $rc -eq 1 && "$(issue_titles)" == "upstream-sync: the sync of v1.0.1 needs a hand" && -z "$(pr_posts)" ]] &&
  issue_body | grep -q 'workflows permission'; then
  pass "refused push: no PR, a labelled issue that names the token limit"
else fail "refused push: rc=$rc issues=[$(issue_titles)] $(short "$OUT")"; fi
: >"$WORK/reject-refs"
reset_api
step "Push the branch and open the PR" "$WORK/c1" GH_TOKEN=t TAG=v1.0.1 BASE=v1.0.0 REPORT="$report" DRY_RUN=true
if [[ $rc -eq 0 && -z "$(pr_posts)" ]] && ! git -C "$WORK/origin.git" rev-parse -q --verify refs/heads/sync/v1.0.1 >/dev/null; then
  pass "dry run: nothing pushed, no PR"
else fail "dry run: rc=$rc $(short "$OUT")"; fi

# --- Merge and test: a conflict that needs a person -------------------------
reset_api
prepare "$WORK/c2"
step "Merge and test" "$WORK/c2" TAG=v1.0.2
apply_rc=$(output rc)
report=$(output report)
if [[ "$apply_rc" == 2 && ! -e "$WORK/c2/.git/MERGE_HEAD" && -z "$(git -C "$WORK/c2" status --porcelain)" ]] &&
  grep -qF -- '- `s.txt`' "$report"; then
  pass "conflict: exit 2, the merge is stopped, the report names s.txt"
else fail "conflict: rc=$apply_rc status=[$(git -C "$WORK/c2" status --porcelain | tr '\n' ' ')] $(short "$OUT" 5)"; fi
step "Open the issue for a sync that needs a hand" "$WORK/c2" GH_TOKEN=t TAG=v1.0.2 REPORT="$report" RC="$apply_rc"
if [[ $rc -eq 1 && "$(issue_titles)" == "upstream-sync: the sync of v1.0.2 needs a hand" &&
  "$(issue_labels)" == '["ci-red:upstream-sync"]' ]] && issue_body | grep -q 'needs a person (sync-upstream.sh exit 2)'; then
  pass "conflict: a labelled issue with the reason, and a failed step"
else fail "conflict issue: rc=$rc issues=[$(issue_titles)] $(short "$OUT")"; fi

# --- Merge and test: the gates ------------------------------------------------
reset_api
prepare "$WORK/c3"
step "Merge and test" "$WORK/c3" TAG=v1.0.3
if [[ "$(output rc)" == 3 ]] && grep -qF '`go test ./...` failed' "$(output report)"; then
  pass "gates: a failed go test is exit 3"
else fail "gates go test: rc=$(output rc) $(short "$OUT" 5)"; fi
reset_api
prepare "$WORK/c4"
step "Merge and test" "$WORK/c4" TAG=v1.0.4
if [[ "$(output rc)" == 3 ]] && grep -q 'the dependency gate found 1 packages' "$(output report)"; then
  pass "gates: a cloud package in go list -deps is exit 3"
else fail "gates deps: rc=$(output rc) $(short "$OUT" 5)"; fi

# --- the last step, and the structure ---------------------------------------
reset_api
step "Open the issue for a failed step" "$WORK/c4" GH_TOKEN=t TAG=v1.0.4
if [[ $rc -eq 0 && "$(issue_titles)" == "upstream-sync: the job failed" && "$(issue_labels)" == '["ci-red:upstream-sync"]' ]]; then
  pass "failed step: a labelled issue"
else fail "failed step: rc=$rc issues=[$(issue_titles)]"; fi

if python3 - "$WORKFLOW" <<'EOF'; then pass "structure: tokens, credentials, labels, timeouts, the last step"; else fail "structure (see the lines above)"; fi
import re, sys, yaml
wf = yaml.safe_load(open(sys.argv[1]))
job = wf["jobs"]["sync"]
errors = []
if "GH_TOKEN" in job.get("env", {}):
    errors.append("GH_TOKEN is in the job env")
steps = {s.get("name") or s.get("uses"): s for s in job["steps"]}
need = {"Check for an open sync PR", "Push the branch and open the PR",
        "Open the issue for a sync that needs a hand", "Open the issue for a failed step"}
for name, s in steps.items():
    has = "GH_TOKEN" in (s.get("env") or {})
    if has != (name in need):
        errors.append(f"GH_TOKEN in {name!r}: {has}")
    run = s.get("run", "")
    if "${{" in run:
        errors.append(f"an expression in the run: block of {name!r}")
    for line in run.splitlines():
        if line.strip().startswith('"$RUNNER_TEMP/open-issue.sh"') and '"$ISSUE_LABEL"' not in line:
            errors.append(f"an issue without the label in {name!r}: {line.strip()}")
co = [s for s in job["steps"] if str(s.get("uses", "")).startswith("actions/checkout@")][0]
if co["with"].get("persist-credentials") is not False:
    errors.append("the checkout keeps credentials")
if not steps["Merge and test"].get("timeout-minutes"):
    errors.append("the merge step has no timeout-minutes")
last = steps["Open the issue for a failed step"]["if"]
if "cancelled()" not in last:
    errors.append("the last step does not run on a cancel")
for name, s in steps.items():
    if "issued=true" in s.get("run", "") and f"steps.{s['id']}.outputs.issued" not in last:
        errors.append(f"the last step does not skip after {name!r} opened an issue")
for s in job["steps"]:
    if "uses" in s and not re.search(r"@[0-9a-f]{40}$", s["uses"]):
        errors.append(f"not pinned by SHA: {s['uses']}")
if job.get("runs-on") != "ubuntu-latest":
    errors.append("a public fork runs on GitHub-hosted runners only")
if job["env"].get("TARGET_BRANCH") != "kubehz/age-only":
    errors.append("the target branch is not kubehz/age-only")
for e in errors:
    print("  " + e)
sys.exit(1 if errors else 0)
EOF

if [[ $fails -gt 0 ]]; then
  echo "${fails} check(s) failed"
  exit 1
fi
echo "all checks passed"
