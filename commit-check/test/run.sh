#!/usr/bin/env bash
# commit-check.sh's test: every branch against a stubbed curl (stub-curl), then a live leg against this repo's own
# GitHub API when LIVE_GH_TOKEN is set (check.yml sets it to the run's token). Runs the script with /bin/bash where
# there is one (bash 3.2 on a Mac). From any cwd: bash commit-check/test/run.sh. Exit 1 on any failure.
set -uo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
script=$here/../commit-check.sh
sh=bash
[ -x /bin/bash ] && sh=/bin/bash
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/bin"
cp "$here/stub-curl" "$tmp/bin/curl"
real_path=$PATH

passes=0 fails=0
pass() { passes=$((passes + 1)); printf 'ok    %s\n' "$1"; }
fail() {
  fails=$((fails + 1))
  printf 'FAIL: %s\n      rc=%s\n      out: %s\n' "$1" "${rc-}" "$(printf '%s' "${out-}" | head -c 1500)"
}
# ok <case>: pass if the commands before it succeeded (the whole && chain).
ok() { if [ $? -eq 0 ]; then pass "$1"; else fail "$1"; fi; }
has() { grep -qF -- "$2" <<<"$1"; }
lacks() { ! grep -qF -- "$2" <<<"$1"; }
calls() { wc -l <"$tmp/calls" | tr -d ' '; }

S=1111111111111111111111111111111111111111 # this run's commit
T=2222222222222222222222222222222222222222 # a newer tip
X=3333333333333333333333333333333333333333
Y=4444444444444444444444444444444444444444

# reset: no fixtures, no calls logged.
reset() {
  rm -rf "$tmp/fix" "$tmp/runner"
  mkdir "$tmp/fix" "$tmp/runner"
  : >"$tmp/calls"
  : >"$tmp/stdin"
}
# fix <name> <body> [exit]: serve body for that fixture name, then exit with that code.
fix() {
  printf '%s' "$2" >"$tmp/fix/$1"
  if [ $# -gt 2 ]; then printf '%s' "$3" >"$tmp/fix/$1.exit"; fi
}
tip() { fix "git_ref_heads_$1" "{\"ref\":\"refs/heads/$1\",\"object\":{\"sha\":\"$2\",\"type\":\"commit\"}}"; }
compare() { fix "compare_refs_heads_main...$S" "$1"; }
obj() { fix "contents_$(printf '%s' "$1" | tr '/' '_')_ref_$2" "{\"type\":\"dir\",\"sha\":\"$3\"}"; }
# check <ref> [paths]: run the script for this run's commit S on <ref>; sets rc and out. With no paths argument,
# COMMIT_CHECK_PATHS is unset.
check() {
  local p=()
  if [ $# -gt 1 ]; then p=("COMMIT_CHECK_PATHS=$2"); fi
  out=$(env -u COMMIT_CHECK_PATHS PATH="$tmp/bin:$real_path" CURL_CALLS="$tmp/calls" CURL_STDIN="$tmp/stdin" \
    CURL_FIX="$tmp/fix" GITHUB_API_URL=https://api.test GITHUB_REPOSITORY=o/r GITHUB_WORKFLOW=Deploy \
    RUNNER_TEMP="$tmp/runner" GH_TOKEN="${TOKEN-tok-SECRET-123}" GITHUB_REF="$1" GITHUB_SHA="$S" \
    ${p[@]+"${p[@]}"} "$sh" "$script" 2>&1)
  rc=$?
}
m8() { has "$out" "main is at $T now, not this run's $S" && has "$out" "Run workflow on main" &&
  has "$out" "Rolling prod back" && has "$out" "cancels the newest run" && lacks "$out" "newer than"; }

echo "== refs"
for ref in refs/heads/feature refs/tags/main refs/heads/main-x refs/pull/1/merge; do
  reset; tip main "$S"; check "$ref"
  [ "$rc" -eq 1 ] && has "$out" "Only main and prod deploy, and this run is for $ref" && [ "$(calls)" -eq 0 ]; ok "1: $ref is refused with no call"
done
reset; tip main "$S"; check refs/heads/main
[ "$rc" -eq 0 ] && has "$out" "is main's tip" && [ "$(calls)" -eq 1 ] && grep -q '/git/ref/heads/main$' "$tmp/calls" &&
  ! grep -q compare "$tmp/calls"; ok "1: main at its tip passes with one call and no compare"

echo "== prod's compare"
for s in behind identical; do
  reset; compare "{\"status\":\"$s\",\"ahead_by\":0}"; tip prod "$S"; check refs/heads/prod
  [ "$rc" -eq 0 ] && has "$out" "on main ($s)" && has "$out" "is prod's tip" && [ "$(calls)" -eq 2 ] &&
    grep -q "/compare/refs/heads/main\.\.\.$S\$" "$tmp/calls"; ok "2: $s passes, then the tip check"
done

echo "== prod not on main"
reset; compare '{"status":"ahead","ahead_by":2}'; tip prod "$S"; check refs/heads/prod
[ "$rc" -eq 1 ] && has "$out" "isn't on main: it has 2 commits main doesn't have" && has "$out" "If \`prod\` diverges" &&
  [ "$(calls)" -eq 1 ]; ok "3: ahead by 2 says 2 commits, with no tip call"
reset; compare '{"status":"diverged","ahead_by":1,"behind_by":5}'; check refs/heads/prod
[ "$rc" -eq 1 ] && has "$out" "it has 1 commit main doesn't have"; ok "3: diverged by 1 says 1 commit"
reset; compare '{"status":"diverged"}'; check refs/heads/prod
[ "$rc" -eq 1 ] && has "$out" "it has commits main doesn't have"; ok "3: diverged with no ahead_by"

echo "== unknown status"
reset; compare '{"status":"weird"}'; tip prod "$S"; check refs/heads/prod
[ "$rc" -eq 1 ] && has "$out" "'weird'" && has "$out" "needs updating" && has "$out" "won't help"; ok "4: an unknown status"

echo "== a failed compare"
reset; compare '{"message":"No common ancestor between main and x."}'; echo 22 >"$tmp/fix/compare_refs_heads_main...$S.exit"
check refs/heads/prod
[ "$rc" -eq 1 ] && has "$out" "No common ancestor" && has "$out" "curl exit 22" &&
  has "$out" "re-run that one only if it failed" && lacks "$out" "isn't on main"; ok "5: a 404 prints GitHub's answer"
reset; echo 28 >"$tmp/fix/compare_refs_heads_main...$S.nobody"; check refs/heads/prod
[ "$rc" -eq 1 ] && has "$out" "curl exit 28" && has "$out" "is on main is unknown" && lacks "$out" "head:" &&
  lacks "$out" "No such file"; ok "5: a failed call with no body"

echo "== compare bodies that don't parse"
for body in '' '{"status":"beh' '{"status":"behind"}{"status":"behind"}' '{"status":3}' '[]'; do
  reset; compare "$body"; tip prod "$S"; check refs/heads/prod
  [ "$rc" -eq 1 ] && has "$out" "is on main is unknown" && lacks "$out" "isn't on main" && lacks "$out" "doesn't know" &&
    has "$out" "If a newer Deploy run exists"; ok "6: compare body '$body'"
done

echo "== not the tip"
reset; tip main "$T"; check refs/heads/main
[ "$rc" -eq 1 ] && m8; ok "7: main not at its tip (M8)"
reset; compare '{"status":"behind"}'; tip prod "$T"; check refs/heads/prod
[ "$rc" -eq 1 ] && has "$out" "prod is at $T now, not this run's $S" && has "$out" "Run workflow on prod"; ok "7: prod on main but not its tip"

echo "== tip bodies that don't parse"
for body in '' "{\"object\":{\"sha\":\"$S\"}}{\"object\":{\"sha\":\"$S\"}}" '{"object":{}}'; do
  reset; fix git_ref_heads_main "$body"; check refs/heads/main
  [ "$rc" -eq 1 ] && has "$out" "is still main's tip is unknown" && has "$out" "If a newer Deploy run exists"; ok "8: tip body '$body'"
done
reset; fix git_ref_heads_main '{"message":"Bad credentials","status":"401"}' 22; check refs/heads/main
[ "$rc" -eq 1 ] && has "$out" "Bad credentials" && has "$out" "is still main's tip is unknown"; ok "8: a 401 prints its body"

echo "== paths"
two=$'backend\n.github/workflows/deploy.yml\n'
reset; tip main "$T"; obj backend "$S" "$X"; obj backend "$T" "$X"
obj .github/workflows/deploy.yml "$S" "$Y"; obj .github/workflows/deploy.yml "$T" "$Y"
check refs/heads/main "$two"
[ "$rc" -eq 0 ] && has "$out" "::notice title=commit check::" && has "$out" "goes on: backend, .github/workflows/deploy.yml" &&
  [ "$(grep -c /contents/ "$tmp/calls")" -eq 4 ] &&
  grep -q 'vnd.github.object+json.*contents/backend?ref=' "$tmp/calls"; ok "9: two paths on two lines, both the same: goes on"
reset; tip main "$T"; obj backend "$S" "$X"; obj backend "$T" "$Y"
obj .github/workflows/deploy.yml "$S" "$Y"; obj .github/workflows/deploy.yml "$T" "$Y"
check refs/heads/main "backend .github/workflows/deploy.yml"
[ "$rc" -eq 1 ] && has "$out" "these paths differ between the two: backend. So this run stops" && m8; ok "9: one path differs: M8 names only it"
reset; tip main "$T"; obj backend "$S" "$X"; check refs/heads/main "backend"
[ "$rc" -eq 1 ] && has "$out" "Whether backend changed between" && has "$out" "Not Found" &&
  has "$out" "If a newer Deploy run exists"; ok "9: a contents call that 404s (M7)"
for bad in 'backend/*' '/backend' 'a b?c' '../commits/main' 'a/./b' 'a/..' '.' 'backend/**/x' '**'; do
  reset; tip main "$S"; check refs/heads/main "$bad"
  [ "$rc" -eq 1 ] && has "$out" "isn't a repo path" && [ "$(calls)" -eq 0 ]; ok "9: path '$bad' is refused before any call"
done
reset; tip main "$S"; check refs/heads/main "backend"
[ "$rc" -eq 0 ] && ! grep -q /contents/ "$tmp/calls"; ok "9: with the tip equal, no contents call"
reset; tip main "$T"; obj backend "$S" "$X"; obj backend "$T" "$X"; obj .github "$S" "$Y"; obj .github "$T" "$Y"
check refs/heads/main "backend/** .github"
[ "$rc" -eq 0 ] && has "$out" "goes on: backend, .github" && grep -q 'contents/backend?ref=' "$tmp/calls" &&
  ! grep -qF '*' "$tmp/calls"; ok "9: a trigger's dir/** is read as the directory"
reset; tip main "$S"; check refs/heads/main ""
[ "$rc" -eq 0 ] && lacks "$out" "unbound"; ok "9: an empty paths input"
reset; tip main "$S"; check refs/heads/main
[ "$rc" -eq 0 ] && lacks "$out" "unbound"; ok "9: an unset paths input"

echo "== the token"
reset; compare '{"status":"behind"}'; tip prod "$T"; check refs/heads/prod
! grep -q tok-SECRET-123 "$tmp/calls" && grep -qx 'header = "Authorization: Bearer tok-SECRET-123"' "$tmp/stdin" &&
  [ "$(grep -c Authorization "$tmp/stdin")" -eq 2 ]; ok "10: the token is on stdin, never in argv"
reset; tip main "$S"; TOKEN='' check refs/heads/main
[ "$rc" -eq 1 ] && has "$out" "GH_TOKEN is empty" && [ "$(calls)" -eq 0 ]; ok "10: an empty token is refused with no call"

echo "== every call"
reset; compare '{"status":"behind"}'; tip prod "$S"; check refs/heads/prod
[ "$(calls)" -eq 2 ] && [ "$(grep -c -- '--fail-with-body --retry 3 --retry-all-errors --max-time 30' "$tmp/calls")" -eq 2 ] &&
  [ "$(grep -c 'X-GitHub-Api-Version: 2022-11-28' "$tmp/calls")" -eq 2 ]; ok "11: every call fails with its body and retries"
reset; tip main "$S"; check refs/heads/main
[ -z "$(ls -A "$tmp/runner")" ]; ok "11: leaves nothing in RUNNER_TEMP"

# The live leg: the real curl against this repo's API. Its commits are fixed, except main's tip in (a), which a push
# landing during the run can move: re-run then.
if [ -z "${LIVE_GH_TOKEN-}" ]; then
  echo "SKIPPED: live leg (set LIVE_GH_TOKEN)"
else
  echo "== live (tayl0r/vps-deploy)"
  V200=61ad38c841556dbd1c2d9e743d9659d6591a1d2f # v2.0.0, on main
  PR3=76d28cd05df153fe31562e11512f976ac2068d6c  # vps-deploy#3's head, never on main
  live() {
    local p=()
    if [ $# -gt 2 ]; then p=("COMMIT_CHECK_PATHS=$3"); fi
    out=$(env -u COMMIT_CHECK_PATHS GITHUB_API_URL=https://api.github.com GITHUB_REPOSITORY=tayl0r/vps-deploy \
      GITHUB_WORKFLOW=Deploy RUNNER_TEMP="$tmp/runner" GH_TOKEN="$LIVE_GH_TOKEN" GITHUB_REF="$1" GITHUB_SHA="$2" \
      ${p[@]+"${p[@]}"} "$sh" "$script" 2>&1)
    rc=$?
  }
  head_sha=$(printf 'header = "Authorization: Bearer %s"\n' "$LIVE_GH_TOKEN" |
    curl --config - -fsS https://api.github.com/repos/tayl0r/vps-deploy/git/ref/heads/main | jq -r .object.sha)
  live refs/heads/main "$head_sha"
  [ "$rc" -eq 0 ] && has "$out" "is main's tip"; ok "live a: main's tip passes"
  live refs/heads/prod "$V200"
  [ "$rc" -eq 1 ] && has "$out" "on main (behind)" && has "$out" "Not Found" && has "$out" "is still prod's tip is unknown" &&
    lacks "$out" "isn't on main"; ok "live b: v2.0.0 is on main; no prod branch, so the tip call 404s"
  live refs/heads/prod "$PR3"
  [ "$rc" -eq 1 ] && has "$out" "isn't on main: it has 1 commit main doesn't have"; ok "live c: a PR head that never landed"
  # Relies on known_hosts being unchanged on main since v2.0.0, and vps-deploy.sh changed: if the server's host keys
  # are ever re-pinned, pick another path unchanged since then.
  live refs/heads/main "$V200" known_hosts
  [ "$rc" -eq 0 ] && has "$out" "so this run goes on: known_hosts"; ok "live d: an unchanged path goes on"
  live refs/heads/main "$V200" "known_hosts vps-deploy.sh"
  [ "$rc" -eq 1 ] && has "$out" "these paths differ between the two: vps-deploy.sh. So"; ok "live d: a changed path stops"
fi

echo "passed $passes, failed $fails"
[ "$fails" -eq 0 ]
