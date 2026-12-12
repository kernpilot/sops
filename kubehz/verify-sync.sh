#!/usr/bin/env bash
# verify-sync.sh: check the merge commit that the test job of the
# kubehz-upstream-sync workflow made, before the publish job pushes it.
# The test job ran upstream code (go mod tidy and the gates), so the publish
# job does not trust what it got from it. The publish job has the write
# token, so it must not run code of the merged tree either: this script
# reads git objects only. It does not check out the merge, it runs no file
# of it, and it does not run go.
#
#   kubehz/verify-sync.sh <tag> <bundle> <commit> <base commit>
#
# <bundle> is the git bundle of the test job, with refs/heads/sync/<tag>.
# <commit> is the merge commit, and <base commit> the commit of
# kubehz/age-only that the test job merged into: both as the test job
# reported them.
#
# The checks:
#   1. The ref refs/heads/sync/<tag> of the bundle is <commit>.
#   2. <commit> has two parents: first <base commit>, which must be a commit
#      of BASE_REF, then the commit of the upstream tag <tag>. The script
#      reads the tag from upstream itself.
#   3. The tree of <commit> differs from the tree that `git merge-tree`
#      makes from the two parents (with or without a conflict) only by what
#      kubehz/sync-upstream.sh does after the merge: it deletes the paths
#      that the fork removed (kubehz/trimmed-paths.sh), and it changes
#      go.mod and go.sum (the side of upstream, then go mod tidy). Any other
#      change fails.
#   4. go.mod has the module line of <base commit>, and each replace
#      directive in it is in the go.mod of a parent: go mod tidy adds no
#      replace directive. The script cannot check the rest of go.mod and
#      go.sum. The pull request says so.
#   5. No removed path is in the tree, and the files of the fork (kubehz/,
#      the kubehz-* workflows) are the same as in <base commit>.
#
# The commit is then in refs/kubehz-sync/tested, and the tag commit in
# refs/kubehz-sync/tag.
# Exit 0: all checks pass. Exit 1: a check failed, or an error. The script
#         prints the reason.
# Environment:
#   BASE_REF  the branch of the merge (default: origin/kubehz/age-only)
#   UPSTREAM  the upstream repository URL (default: getsops/sops)
set -euo pipefail
# sort and comm below must agree on the order.
export LC_ALL=C

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=kubehz/trimmed-paths.sh
source "$HERE/trimmed-paths.sh"
fail() {
  echo "verify-sync: FAILED: $*" >&2
  exit 1
}
tag="${1:-}"
bundle="${2:-}"
want="${3:-}"
base_commit="${4:-}"
[[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "give an upstream release tag vX.Y.Z, not '${tag}'"
[[ -r "$bundle" ]] || fail "cannot read the bundle '${bundle}'"
[[ "$want" =~ ^[0-9a-f]{40}$ ]] || fail "the commit of the test job is not a full commit id: '${want}'"
[[ "$base_commit" =~ ^[0-9a-f]{40}$ ]] || fail "the base commit of the test job is not a full commit id: '${base_commit}'"
cd "$(git rev-parse --show-toplevel)"
BASE_REF="${BASE_REF:-origin/kubehz/age-only}"
UPSTREAM="${UPSTREAM:-https://github.com/getsops/sops.git}"
git rev-parse -q --verify "${BASE_REF}^{commit}" >/dev/null || fail "no ${BASE_REF}; fetch it first"

# The tag, from upstream: not from the test job.
git fetch --quiet --no-tags "$UPSTREAM" "+refs/tags/${tag}:refs/kubehz-sync/tag" ||
  fail "cannot fetch the tag ${tag} from ${UPSTREAM}"
tag_commit=$(git rev-parse -q --verify "refs/kubehz-sync/tag^{commit}") || fail "the tag ${tag} is not a commit"

# 1. The bundle. Its prerequisites (the base commit and the tag commit) must
# be here. fsck rejects a malformed object.
git bundle verify -q "$bundle" >/dev/null 2>&1 || fail "the bundle is not valid here (a prerequisite commit is missing, or the file is broken)"
git -c fetch.fsckObjects=true fetch --quiet --no-tags "$bundle" "+refs/heads/sync/${tag}:refs/kubehz-sync/tested" ||
  fail "the bundle has no valid refs/heads/sync/${tag}"
got=$(git rev-parse refs/kubehz-sync/tested)
[[ "$got" == "$want" ]] || fail "the bundle has the commit ${got}, but the test job reported ${want}"
[[ "$(git cat-file -t "$got")" == commit ]] || fail "${got} is not a commit"

# 2. The parents.
read -r -a line <<<"$(git rev-list --parents -n 1 "$got")"
[[ ${#line[@]} -eq 3 ]] || fail "the commit has $((${#line[@]} - 1)) parents; the merge has 2"
p1="${line[1]}"
p2="${line[2]}"
[[ "$p1" == "$base_commit" ]] || fail "the first parent is ${p1}, but the test job reported the base commit ${base_commit}"
git merge-base --is-ancestor "$p1" "$BASE_REF" || fail "the first parent ${p1} is not a commit of ${BASE_REF}"
[[ "$p2" == "$tag_commit" ]] || fail "the second parent is ${p2}, but upstream ${tag} is ${tag_commit}"

# 3. The tree. Exit 1 of merge-tree is a conflict: its tree has the
# conflicted files with markers, and the script resolves only removed paths
# and go.mod and go.sum.
mrc=0
expected=$(git merge-tree --write-tree --no-messages "$p1" "$p2" 2>/dev/null) || mrc=$?
[[ $mrc -le 1 ]] || fail "git merge-tree of the two parents failed (exit ${mrc})"
expected="${expected%%$'\n'*}"
tree=$(git rev-parse "${got}^{tree}")
other=()
while IFS= read -r -d '' st && IFS= read -r -d '' path; do
  case "$path" in
    go.mod | go.sum) continue ;;
  esac
  if [[ "$st" == D ]] && is_trimmed "$path"; then continue; fi
  other+=("${st} ${path}")
done < <(git diff --no-renames --name-status -z "$expected" "$tree")
if [[ ${#other[@]} -gt 0 ]]; then
  echo "verify-sync: the changes that the sync does not make, against the merge of the two parents:" >&2
  printf '  %s\n' "${other[@]:0:50}" >&2
  fail "the tree of the commit has ${#other[@]} changes other than the removed paths and go.mod and go.sum"
fi

# 4. go.mod: the module line, and no new replace directive.
# gomod_show <commit>: the go.mod of the commit (empty when it has none).
gomod_show() { git cat-file -p "$1:go.mod" 2>/dev/null || true; }
# replaces: the replace directives of a go.mod on stdin, one per line,
# without comments and with single spaces.
replaces() {
  awk '
    /^[[:space:]]*replace[[:space:]]*\(/ { block = 1; next }
    block && /^[[:space:]]*\)/ { block = 0; next }
    block { print; next }
    /^[[:space:]]*replace[[:space:]]/ { sub(/^[[:space:]]*replace[[:space:]]+/, ""); print }
  ' | sed -E 's#[[:space:]]*//.*$##; s/^[[:space:]]+//; s/[[:space:]]+$//; s/[[:space:]]+/ /g' | grep -v '^$' | sort -u || true
}
module_of() { grep -m1 -E '^[[:space:]]*module[[:space:]]' | sed -E 's/[[:space:]]+/ /g; s/^ //; s/ $//' || true; }
[[ "$(gomod_show "$got" | module_of)" == "$(gomod_show "$p1" | module_of)" ]] ||
  fail "the module line of go.mod is not the one of ${BASE_REF}"
mapfile -t new_replaces < <(comm -23 <(gomod_show "$got" | replaces) \
  <({ gomod_show "$p1" | replaces; gomod_show "$p2" | replaces; } | sort -u))
[[ ${#new_replaces[@]} -eq 0 ]] || fail "go.mod has a replace directive that no parent has: ${new_replaces[*]}"

# 5. No removed path, and the files of the fork.
left=()
while IFS= read -r -d '' path; do
  if is_trimmed "$path"; then left+=("$path"); fi
done < <(git ls-tree -r -z --name-only "$tree")
[[ ${#left[@]} -eq 0 ]] || fail "the tree has paths that the fork removed: ${left[*]:0:20}"
mapfile -t changed < <(git diff --name-only "$p1" "$got" -- kubehz '.github/workflows/kubehz-*')
[[ ${#changed[@]} -eq 0 ]] || fail "the merge changes files of the fork: ${changed[*]}"

echo "verify-sync: OK: ${got} is the merge of ${p1:0:12} (${BASE_REF}) and ${p2:0:12} (upstream ${tag}); the other changes are the removed paths and go.mod and go.sum only; the files of the fork are the same"
