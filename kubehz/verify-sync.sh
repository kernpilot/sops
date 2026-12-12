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
# <commit> is the merge commit, as the test job reported it. <base commit>
# is the commit of kubehz/age-only that the state job read before the test
# job started. The state job runs no upstream code, so this commit is
# trusted; the test job merged into it.
#
# The checks:
#   1. The ref refs/heads/sync/<tag> of the bundle is <commit>.
#   2. <commit> has two parents. The first is <base commit> itself (an older
#      commit of the branch does not pass: that merge would miss the later
#      changes of the fork), and <base commit> is a commit of BASE_REF. The
#      second is the commit of the upstream tag <tag>, which the script
#      reads from upstream itself.
#   3. `git merge-tree` of the two parents: each path with a conflict is a
#      path that kubehz/sync-upstream.sh resolves: a path that the fork
#      removed (kubehz/trimmed-paths.sh), or go.mod or go.sum. The paths come
#      from the list of conflicted files and from each CONFLICT message. A
#      conflict on any other path fails, and so does a conflict that names
#      no path, or output that the script cannot read: the check fails
#      closed.
#   4. The tree of <commit> differs from the tree of that merge only by what
#      sync-upstream.sh does after the merge: it deletes the paths that the
#      fork removed, and it changes go.mod and go.sum (the side of upstream,
#      then go mod tidy). Any other change fails.
#   5. No file that the merge changed has a conflict marker line (<<<<<<<,
#      ||||||| or >>>>>>> at the start of a line) that the same file in
#      upstream does not have. So a conflict cannot stay in go.mod or go.sum.
#   6. go.mod has the module line of <base commit>, and each replace
#      directive in it is in the go.mod of a parent: go mod tidy adds no
#      replace directive. The script cannot check the rest of go.mod and
#      go.sum. The pull request says so.
#   7. No removed path is in the tree, and the files of the fork (kubehz/,
#      the kubehz-* workflows) are the same as in <base commit>.
#
# The output names paths of the merged tree, which come from upstream. Each
# line is escaped as in kubehz/open-issue.sh (%, CR and LF as %25, %0D and
# %0A), so a path cannot start a workflow command or a new line in an issue.
# The commit is then in refs/kubehz-sync/tested, and the tag commit in
# refs/kubehz-sync/tag.
# Exit 0: all checks pass. Exit 1: a check failed, or an error. The script
#         prints the reason.
# Environment:
#   BASE_REF  the branch of the merge, as a full ref (default:
#             refs/remotes/origin/kubehz/age-only; a full ref, so that a
#             tag or a branch with a similar name cannot shadow it)
#   UPSTREAM  the upstream repository URL (default: getsops/sops)
set -euo pipefail
# sort and comm below must agree on the order.
export LC_ALL=C

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=kubehz/trimmed-paths.sh
source "$HERE/trimmed-paths.sh"
esc() {
  local s="$1"
  s="${s//'%'/%25}"
  s="${s//$'\r'/%0D}"
  s="${s//$'\n'/%0A}"
  printf '%s' "$s"
}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail() {
  echo "verify-sync: FAILED: $(esc "$*")" >&2
  exit 1
}
# gitout: the first lines of the error output of the last git command.
gitout() { head -c 500 "$tmp/err" 2>/dev/null || true; }
# say_list <title> <entry...>: the title, then each entry escaped (at most 50).
say_list() {
  echo "verify-sync: $1" >&2
  shift
  local e
  for e in "${@:1:50}"; do echo "  $(esc "$e")" >&2; done
}
# allowed <path>: sync-upstream.sh resolves a conflict on the path.
allowed() { [[ "$1" == go.mod || "$1" == go.sum ]] || is_trimmed "$1"; }

tag="${1:-}"
bundle="${2:-}"
want="${3:-}"
base_commit="${4:-}"
[[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "give an upstream release tag vX.Y.Z, not '${tag}'"
[[ -r "$bundle" ]] || fail "cannot read the bundle '${bundle}'"
[[ "$want" =~ ^[0-9a-f]{40}$ ]] || fail "the commit of the test job is not a full commit id: '${want}'"
[[ "$base_commit" =~ ^[0-9a-f]{40}$ ]] || fail "the base commit is not a full commit id: '${base_commit}'"
cd "$(git rev-parse --show-toplevel)"
BASE_REF="${BASE_REF:-refs/remotes/origin/kubehz/age-only}"
UPSTREAM="${UPSTREAM:-https://github.com/getsops/sops.git}"
git rev-parse -q --verify "${BASE_REF}^{commit}" >/dev/null || fail "no ${BASE_REF}; fetch it first"

# The tag, from upstream: not from the test job.
git fetch --quiet --no-tags "$UPSTREAM" "+refs/tags/${tag}:refs/kubehz-sync/tag" 2>"$tmp/err" ||
  fail "cannot fetch the tag ${tag} from ${UPSTREAM}: $(gitout)"
tag_commit=$(git rev-parse -q --verify "refs/kubehz-sync/tag^{commit}") || fail "the tag ${tag} is not a commit"

# 1. The bundle. Its prerequisites (the base commit and the tag commit) must
# be here. fsck rejects a malformed object.
git bundle verify -q "$bundle" >/dev/null 2>&1 || fail "the bundle is not valid here (a prerequisite commit is missing, or the file is broken)"
git -c fetch.fsckObjects=true fetch --quiet --no-tags "$bundle" "+refs/heads/sync/${tag}:refs/kubehz-sync/tested" 2>"$tmp/err" ||
  fail "the bundle has no valid refs/heads/sync/${tag}: $(gitout)"
got=$(git rev-parse refs/kubehz-sync/tested)
[[ "$got" == "$want" ]] || fail "the bundle has the commit ${got}, but the test job reported ${want}"
[[ "$(git cat-file -t "$got")" == commit ]] || fail "${got} is not a commit"

# 2. The parents.
read -r -a line <<<"$(git rev-list --parents -n 1 "$got")"
[[ ${#line[@]} -eq 3 ]] || fail "the commit has $((${#line[@]} - 1)) parents; the merge has 2"
p1="${line[1]}"
p2="${line[2]}"
[[ "$p1" == "$base_commit" ]] || fail "the first parent is ${p1}, but the base of this run is ${base_commit}"
git merge-base --is-ancestor "$p1" "$BASE_REF" || fail "the first parent ${p1} is not a commit of ${BASE_REF}"
[[ "$p2" == "$tag_commit" ]] || fail "the second parent is ${p2}, but upstream ${tag} is ${tag_commit}"

# 3. The merge of the two parents, and its conflicts. With --name-only
# --messages -z the output is: the tree, one name per conflicted file, an
# empty entry, then each message as <count of paths>, the paths, the type
# and the text. Exit 1 is a conflict.
mrc=0
git merge-tree --write-tree --name-only --messages -z "$p1" "$p2" >"$tmp/merge" 2>/dev/null || mrc=$?
[[ $mrc -le 1 ]] || fail "git merge-tree of the two parents failed (exit ${mrc})"
mapfile -d '' -t tok <"$tmp/merge"
expected="${tok[0]:-}"
[[ "$expected" =~ ^[0-9a-f]{40}$ ]] || fail "git merge-tree gave no tree"
conflicts=()
i=1
while [[ $i -lt ${#tok[@]} && -n "${tok[i]}" ]]; do
  conflicts+=("${tok[i]}")
  i=$((i + 1))
done
i=$((i + 1))
while [[ $i -lt ${#tok[@]} ]]; do
  n="${tok[i]}"
  [[ "$n" =~ ^[0-9]+$ && $((i + n + 2)) -lt ${#tok[@]} ]] || fail "git merge-tree gave a message that the check cannot read"
  type="${tok[i + n + 1]}"
  if [[ "$type" == *CONFLICT* ]]; then
    [[ $n -gt 0 ]] || fail "git merge-tree reports a conflict that names no path (${type})"
    conflicts+=("${tok[@]:i+1:n}")
  fi
  i=$((i + n + 3))
done
# A conflict (exit 1) must name at least one path: else the check cannot
# classify it.
[[ $mrc -eq 0 || ${#conflicts[@]} -gt 0 ]] || fail "git merge-tree reports a conflict that names no path"
other=()
for path in "${conflicts[@]}"; do
  allowed "$path" || other+=("$path")
done
if [[ ${#other[@]} -gt 0 ]]; then
  mapfile -t other < <(printf '%s\n' "${other[@]}" | sort -u)
  say_list "the conflicts that the sync does not resolve:" "${other[@]}"
  fail "the merge of the two parents has ${#other[@]} conflicts outside the removed paths and go.mod and go.sum"
fi

# 4. The tree against the merge.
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
  say_list "the changes that the sync does not make, against the merge of the two parents:" "${other[@]}"
  fail "the tree of the commit has ${#other[@]} changes other than the removed paths and go.mod and go.sum"
fi

# 5. No conflict marker in a file that the merge changed, unless upstream has
# the same line in that file.
markers() { grep -aE '^(<{7}|\|{7}|>{7})( |$)' || true; }
marked=()
while IFS= read -r -d '' path; do
  [[ "$(git cat-file -t "${got}:${path}" 2>/dev/null)" == blob ]] || continue
  new=$(git cat-file blob "${got}:${path}" | markers)
  [[ -n "$new" ]] || continue
  # Upstream can lack the path: then it has no marker line.
  old=$(git cat-file blob "${p2}:${path}" 2>/dev/null | markers) || old=""
  if [[ -n "$(comm -23 <(sort -u <<<"$new") <(sort -u <<<"$old"))" ]]; then marked+=("$path"); fi
done < <(git diff --no-renames --name-only -z "$p1" "$got")
if [[ ${#marked[@]} -gt 0 ]]; then
  say_list "the files with conflict markers:" "${marked[@]}"
  fail "${#marked[@]} files of the merge have conflict markers that upstream does not have"
fi

# 6. go.mod: the module line, and no new replace directive.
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

# 7. No removed path, and the files of the fork.
left=()
while IFS= read -r -d '' path; do
  if is_trimmed "$path"; then left+=("$path"); fi
done < <(git ls-tree -r -z --name-only "$tree")
[[ ${#left[@]} -eq 0 ]] || fail "the tree has paths that the fork removed: ${left[*]:0:20}"
changed=()
while IFS= read -r -d '' path; do changed+=("$path"); done < <(git diff --name-only -z "$p1" "$got" -- kubehz '.github/workflows/kubehz-*')
[[ ${#changed[@]} -eq 0 ]] || fail "the merge changes files of the fork: ${changed[*]:0:20}"

echo "verify-sync: OK: ${got} is the merge of ${p1:0:12} (the base of this run, ${BASE_REF}) and ${p2:0:12} (upstream ${tag}); the conflicts and the other changes are the removed paths and go.mod and go.sum only; the files of the fork are the same"
