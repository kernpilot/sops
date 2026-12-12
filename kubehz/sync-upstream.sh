#!/usr/bin/env bash
# sync-upstream.sh: merge a newer upstream sops release tag into
# kubehz/age-only, as kubehz/MERGE-GUIDE.md says (a merge commit, never a
# rebase).
#
#   kubehz/sync-upstream.sh v3.14.0             # makes sync/v3.14.0: kubehz/age-only + the merge
#   kubehz/sync-upstream.sh --no-test v3.14.0   # the merge and the checks, not the Go gates
#
# The test job of the kubehz-upstream-sync workflow runs it each week with
# the newest upstream release tag. The gates run upstream code, so that job
# has no write token. When the script exits 0, the job keeps the merge
# commit as a git bundle. The publish job checks it (kubehz/verify-sync.sh),
# then pushes sync/<tag> and opens a pull request into kubehz/age-only.
#
# The script resolves only the conflicts that the merge guide makes
# mechanical:
#   rule 1   a path that the fork removed comes back (a conflict, or a new
#            file from upstream): the script removes it again. The removed
#            paths are in kubehz/trimmed-paths.sh. Upstream's workflows are
#            removed too: GitHub would run them when Actions is on.
#   go.mod   go.mod and go.sum take upstream's side. Then `go mod tidy`
#            drops each module that only the removed code needed.
# Any other conflict stops the script for a person (rules 2 to 5).
#
# Checks after the merge (no Go): no removed path is in the tree, the files
# of the fork (kubehz/, the kubehz-* workflows) are the same as before, and
# the three tests of the behaviour contract exist.
# Gates (not with --no-test): gofmt, go vet, go test, and the dependency
# gate of the merge guide (no cloud, gRPC or protobuf package in
# `go list -deps ./...`).
#
# Exit 0: sync/<tag> exists locally, and the checks and the gates passed.
# Exit 2: a conflict that needs a person. The script stops the merge
#         (git merge --abort). The report lists the files.
# Exit 3: the merge is done, but a check or a gate failed (also: `go mod
#         tidy` failed). Do not push the branch.
# Other:  an error (git, a bad tag, a tag that the branch has already).
#
# Environment:
#   BASE_REF     the branch to merge into, as a full ref (default:
#                refs/remotes/origin/kubehz/age-only; a full ref, so that a
#                tag or a branch with a similar name cannot shadow it)
#   UPSTREAM     the upstream repository URL (default: getsops/sops)
#   SYNC_REPORT  a file. The script adds a markdown summary to it.
# The backticks in single quotes are markdown code spans for the report.
# shellcheck disable=SC2016
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
TEST=true
NEW_TAG=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-test) TEST=false ;;
    -h | --help) sed -n '6,7p' "$0" | sed 's/^#   //'; exit 0 ;;
    -*) echo "sync-upstream: unknown flag $1" >&2; exit 1 ;;
    *) NEW_TAG="$1" ;;
  esac
  shift
done
[[ "$NEW_TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
  { echo "sync-upstream: give an upstream release tag vX.Y.Z, not '${NEW_TAG}'" >&2; exit 1; }
cd "$(git rev-parse --show-toplevel)"

REPORT="${SYNC_REPORT:-}"
STAGE="setup"
WORK=$(mktemp -d)
report() { if [[ -n "$REPORT" ]]; then printf '%s\n' "$@" >>"$REPORT"; fi; }
on_exit() {
  local rc=$?
  rm -rf "$WORK"
  if [[ $rc -ne 0 && $rc -ne 2 && $rc -ne 3 ]]; then
    report "" "The sync script failed with exit ${rc} in the stage: ${STAGE}. Read the job log."
  fi
}
trap on_exit EXIT

# is_trimmed <path>: the path is one that the fork removed (rule 1).
# shellcheck source=kubehz/trimmed-paths.sh
source "$HERE/trimmed-paths.sh"
# The tests of the behaviour contract (MERGE-GUIDE.md).
CONTRACT_TESTS=(TestExtractMetadataRejectsUnsupportedKeyTypes TestCreationRuleRejectsUnsupportedKeyTypes
  TestServerRejectsUnsupportedKeyType)
# The dependency gate of the merge guide.
DEP_PATTERN='aws|cloud.google|azure|vault|grpc|protobuf|envoyproxy|opentelemetry|mongo'

BASE_REF="${BASE_REF:-refs/remotes/origin/kubehz/age-only}"
UPSTREAM="${UPSTREAM:-https://github.com/getsops/sops.git}"
git remote get-url upstream >/dev/null 2>&1 || git remote add upstream "$UPSTREAM"
git fetch --quiet upstream "refs/tags/${NEW_TAG}:refs/tags/${NEW_TAG}"
git rev-parse -q --verify "${BASE_REF}^{commit}" >/dev/null ||
  { echo "sync-upstream: no ${BASE_REF}; run git fetch origin" >&2; exit 1; }
if git merge-base --is-ancestor "refs/tags/${NEW_TAG}" "$BASE_REF"; then
  echo "sync-upstream: ${BASE_REF} already has ${NEW_TAG}" >&2
  exit 1
fi
TAG_SHA=$(git rev-parse "refs/tags/${NEW_TAG}^{commit}")
BRANCH="sync/${NEW_TAG}"
TARGET_BRANCH="${BASE_REF#refs/remotes/}"
TARGET_BRANCH="${TARGET_BRANCH#origin/}"

STAGE="merge"
git checkout -q -B "$BRANCH" "$BASE_REF"
git -c rerere.enabled=false merge --quiet --no-ff --no-commit "refs/tags/${NEW_TAG}" >"$WORK/merge.log" 2>&1 || true
cat "$WORK/merge.log"
[[ -f "$(git rev-parse --git-dir)/MERGE_HEAD" ]] ||
  { echo "sync-upstream: git merge did not start a merge" >&2; exit 1; }

# Rule 1: remove each path that the fork removed, in a conflict or not.
removed=()
while IFS= read -r path; do
  if is_trimmed "$path"; then removed+=("$path"); fi
done < <(git ls-files | sort -u)
if [[ ${#removed[@]} -gt 0 ]]; then git rm -q -r -f -- "${removed[@]}"; fi
# go.mod and go.sum: upstream's side. `go mod tidy` below drops the modules
# of the removed code.
gomod_theirs=false
mapfile -t conflicted < <(git diff --name-only --diff-filter=U)
for path in go.mod go.sum; do
  if printf '%s\n' "${conflicted[@]}" | grep -qxF "$path"; then
    git checkout -q --theirs -- "$path"
    git add -- "$path"
    gomod_theirs=true
  fi
done
mapfile -t conflicted < <(git diff --name-only --diff-filter=U)
if [[ ${#conflicted[@]} -gt 0 ]]; then
  git merge --abort
  echo "CONFLICT: the merge of ${NEW_TAG} into ${TARGET_BRANCH} needs a person in:" >&2
  printf '  %s\n' "${conflicted[@]}" >&2
  report "The merge of upstream \`${NEW_TAG}\` (\`${TAG_SHA:0:12}\`) into \`${TARGET_BRANCH}\` has a conflict that the script does not resolve:" "" \
    "$(printf -- '- `%s`\n' "${conflicted[@]}")" "" \
    "The script resolves the removed paths (rule 1 of kubehz/MERGE-GUIDE.md) and go.mod and go.sum. Resolve these files with rules 2 to 5 of the guide:" "" \
    "1. \`git fetch origin && git fetch upstream --tags\`" \
    "2. \`git checkout -b ${BRANCH} origin/${TARGET_BRANCH} && git merge --no-ff ${NEW_TAG}\`" \
    "3. Resolve the files, then run the commands of the guide (go mod tidy, gofmt, go vet, go test, the dependency gate)." \
    "4. Open the pull request into \`${TARGET_BRANCH}\`. It lands as a merge commit."
  exit 2
fi

STAGE="tidy"
failed=()
if ! GOTOOLCHAIN="${GOTOOLCHAIN:-auto}" go mod tidy >"$WORK/tidy.log" 2>&1; then
  cat "$WORK/tidy.log" >&2
  failed+=("\`go mod tidy\` failed. A kept package can import a removed one (rule 3 of the guide). The job log has the error.")
fi
for path in go.mod go.sum; do
  if [[ -e "$path" ]]; then git add -- "$path"; fi
done

STAGE="commit"
{
  printf 'Merge upstream sops %s (%s) into %s\n\n' "$NEW_TAG" "${TAG_SHA:0:7}" "$TARGET_BRANCH"
  printf 'kubehz/sync-upstream.sh made this merge (kubehz/MERGE-GUIDE.md).\n'
  if [[ ${#removed[@]} -gt 0 ]]; then
    printf 'It removed %s paths again that the fork removed (rule 1).\n' "${#removed[@]}"
  fi
  if [[ "$gomod_theirs" == true ]]; then
    printf 'go.mod and go.sum had a conflict: they take the side of upstream.\n'
  fi
  printf 'Then go mod tidy. Land it as a merge commit, never as a squash.\n'
} >"$WORK/message"
git -c rerere.enabled=false commit -q --no-verify -F "$WORK/message"

STAGE="checks"
left=()
while IFS= read -r path; do
  if is_trimmed "$path"; then left+=("$path"); fi
done < <(git ls-files)
[[ ${#left[@]} -eq 0 ]] || failed+=("the tree has removed paths: $(printf '`%s` ' "${left[@]}")")
mapfile -t changed < <(git diff --name-only "$BASE_REF" HEAD -- kubehz '.github/workflows/kubehz-*')
[[ ${#changed[@]} -eq 0 ]] || failed+=("the merge changes files of the fork: $(printf '`%s` ' "${changed[@]}")")
for t in "${CONTRACT_TESTS[@]}"; do
  git grep -q -E "^func ${t}\(" HEAD -- '*_test.go' || failed+=("the contract test ${t} is missing")
done

if [[ ${#failed[@]} -eq 0 && "$TEST" == true ]]; then
  STAGE="gates"
  export GOTOOLCHAIN="${GOTOOLCHAIN:-auto}"
  mapfile -t unformatted < <(gofmt -l . 2>&1 || true)
  [[ ${#unformatted[@]} -eq 0 ]] || failed+=("gofmt lists files: $(printf '`%s` ' "${unformatted[@]}")")
  go vet ./... || failed+=("\`go vet ./...\` failed")
  go test ./... || failed+=("\`go test ./...\` failed")
  if go list -deps ./... >"$WORK/deps"; then
    mapfile -t deps < <(grep -E "$DEP_PATTERN" "$WORK/deps" || true)
    if [[ ${#deps[@]} -gt 0 ]]; then
      echo "sync-upstream: the dependency gate found:" >&2
      printf '  %s\n' "${deps[@]}" >&2
      failed+=("the dependency gate found ${#deps[@]} packages (the job log lists them)")
    fi
  else
    failed+=("\`go list -deps ./...\` failed")
  fi
fi

if [[ ${#failed[@]} -gt 0 ]]; then
  report "The merge of upstream \`${NEW_TAG}\` into \`${TARGET_BRANCH}\` is done, but a check failed. Nothing was pushed." "" \
    "$(printf -- '- %s\n' "${failed[@]}")" "" \
    "\`kubehz/sync-upstream.sh ${NEW_TAG}\` makes the same merge on a workstation. Fix it there with the rules of kubehz/MERGE-GUIDE.md."
  exit 3
fi

STAGE="done"
gates="the Go gates were not run (--no-test)"
[[ "$TEST" != true ]] || gates="the gates passed: gofmt, go vet, go test and the dependency gate"
report "kubehz/sync-upstream.sh merged upstream \`${NEW_TAG}\` (\`${TAG_SHA:0:12}\`) into \`${TARGET_BRANCH}\` on branch \`${BRANCH}\`." "" \
  "- Removed again (rule 1 of the merge guide): ${#removed[@]} paths." \
  "- go.mod and go.sum: $([[ "$gomod_theirs" == true ]] && echo "the side of upstream, then go mod tidy" || echo "no conflict, then go mod tidy")." \
  "- The files of the fork are the same, and the contract tests exist." \
  "- ${gates^}."
echo "OK: ${BRANCH} = ${TARGET_BRANCH} + the merge of ${NEW_TAG}; ${gates}"
