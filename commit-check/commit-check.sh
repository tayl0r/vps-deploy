#!/usr/bin/env bash
# The commit check: whether a deploy run's commit may go on to build and deploy. An app's deploy workflow runs it
# as guard's only step and as build's first, through action.yml. It checks, in this order:
#
# 1. Branch. Only main and prod deploy. guard's job-level if: already skips any other ref; this makes a workflow
#    that lost that if: stop here rather than build an image that would sit on the tag for the next deploy to ship.
# 2. On main (prod only). prod is promoted from main by fast-forward, so what it deploys has already been on main.
#    A commit that never was (a direct commit on prod, a merged PR with base prod) is refused before any of its code
#    runs. It catches a mistake, not a push meant to get around it: that commit's own workflow decides whether this
#    step runs at all. GitHub's compare of main...<commit> answers it with no clone: `behind` or `identical` exactly
#    when the commit is on main. That direction comes back with no commits and no files for a commit on main, so the
#    answer stays small however far prod is behind.
# 3. Tip. Only the branch's newest commit deploys. A re-run of an older run would rebuild that commit into the tag
#    and deploy it over everything since. "Re-run failed jobs" skips a guard that passed, so build runs this again
#    before the tag is pushed; in guard it spares an older run its tests. A push that lands after build's check lets
#    this run deploy, and the newer run deploys over it.
#    With COMMIT_CHECK_PATHS (a workflow with a `paths:` trigger, where the tip's push may not have started a run),
#    a run whose commit isn't the tip still goes on when each of those paths is the same at both commits.
#
# Every GitHub call takes the token on stdin, never argv; its answer goes to a file curl truncates on each retry, and
# a failed call prints GitHub's own answer. Only one well-formed answer counts: anything else reads as "unknown",
# never as a refusal that would send someone to a recovery they don't need.
#
# Inputs: GH_TOKEN (the run's token, contents: read), COMMIT_CHECK_PATHS (optional), and the runner's GITHUB_REF,
# GITHUB_SHA, GITHUB_REPOSITORY, GITHUB_API_URL, GITHUB_WORKFLOW and RUNNER_TEMP (else /tmp). Needs curl 7.76+ and jq.
# Exit 0: the run goes on. Exit 1: refused, or unknown, with an ::error saying which. bash-3.2-safe.
# Test: commit-check/test/run.sh.
set -euo pipefail

err() { echo "::error title=commit check::$*"; exit 1; }
# The last sentence of every "unknown" message: re-running this run would cancel a newer one waiting behind it.
retry="If a newer ${GITHUB_WORKFLOW-} run exists, it deploys: re-run that one only if it failed. Otherwise re-run this one."

# get <api path> <out file> [accept]: one GitHub API call for this repo. On failure, prints GitHub's answer.
get() {
  local rc=0
  rm -f "$2"
  printf 'header = "Authorization: Bearer %s"\n' "$GH_TOKEN" |
    curl --config - -sS --fail-with-body --retry 3 --retry-all-errors --max-time 30 \
      -H "Accept: ${3:-application/vnd.github+json}" -H "X-GitHub-Api-Version: 2022-11-28" \
      -o "$2" "$GITHUB_API_URL/repos/$GITHUB_REPOSITORY/$1" || rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "GET $1 failed (curl exit $rc). GitHub's answer:"
    head -c 2000 "$2" 2>/dev/null || true
    echo
    return 1
  fi
}

# field <file> <jq path>: prints the one string at that path, or fails (no answer, two answers, not a string).
field() { local v; v=$(jq -er "$2 | strings" "$1") && [[ $v != *$'\n'* ]] && printf '%s\n' "$v"; }

[ -n "${GH_TOKEN-}" ] || err "GH_TOKEN is empty, so the commit check can't ask GitHub about this run's commit."

# Split on spaces, tabs and newlines (a YAML block gives newlines), never glob, and check each path before any call,
# so a malformed list fails on every run, not only on a stale one. A trailing /** is dropped, so the list can hold
# the trigger's own entries (on.push.paths writes a directory as dir/**). No . or .. segment: curl would resolve it
# into another API path.
paths='' re='^[A-Za-z0-9._-][A-Za-z0-9._/-]*$' dots='(^|/)\.\.?(/|$)'
set -f
# shellcheck disable=SC2086  # split on purpose; globbing is off
for p in ${COMMIT_CHECK_PATHS-}; do
  q=${p%/\*\*}
  if ! [[ $q =~ $re ]] || [[ $q =~ $dots ]]; then
    err "The paths input holds '$p', which isn't a repo path: only letters, digits and . _ - /, not starting with /, with no . or .. segment, and no glob but a trailing /**."
  fi
  paths="$paths${paths:+ }$q"
done
set +f

case $GITHUB_REF in
  refs/heads/main | refs/heads/prod) ;;
  *) err "Only main and prod deploy, and this run is for $GITHUB_REF, so it stops here. guard's if: should have skipped it: check that this workflow's guard job still has the template's (vps's DEPLOY.md (tayl0r/vps) § Workflow template)." ;;
esac
branch=${GITHUB_REF#refs/heads/}
dir=$(mktemp -d "${RUNNER_TEMP:-/tmp}/commit-check.XXXXXX")
trap 'rm -rf "$dir"' EXIT
echo "commit check: $GITHUB_REF deploys"

if [ "$branch" = prod ]; then
  if ! get "compare/refs/heads/main...$GITHUB_SHA" "$dir/compare.json" || ! status=$(field "$dir/compare.json" .status); then
    err "Whether this run's commit $GITHUB_SHA is on main is unknown: GitHub's compare call failed or its answer didn't parse (above). $retry"
  fi
  case $status in
    behind | identical) echo "commit check: on main ($status)" ;;
    ahead | diverged)
      n=$(jq -er '.ahead_by | numbers' "$dir/compare.json") || n=''
      case $n in
        1) count='1 commit' ;;
        '') count='commits' ;;
        *) count="$n commits" ;;
      esac
      err "This run's commit $GITHUB_SHA isn't on main: it has $count main doesn't have. prod deploys only commits that were on main, promoted by fast-forward. Stop, and ask the repo owner: vps's DEPLOY.md (tayl0r/vps) § GitHub repo settings (every repo), \"If \`prod\` diverges from \`main\` anyway\", says what to do."
      ;;
    *) err "GitHub's compare answer for this run's commit was '$status', which the commit check doesn't know. The check needs updating in tayl0r/vps-deploy; re-running won't help." ;;
  esac
fi

if ! get "git/ref/heads/$branch" "$dir/tip.json" || ! tip=$(field "$dir/tip.json" .object.sha); then
  err "Whether this run's commit $GITHUB_SHA is still $branch's tip is unknown: GitHub's call for $branch failed or its answer didn't parse (above). $retry"
fi
if [ "$tip" = "$GITHUB_SHA" ]; then
  echo "commit check: this run's commit is $branch's tip"
  exit 0
fi

lead="$branch is at $tip now, not this run's $GITHUB_SHA, so this run stops here rather than deploy over the tip."
if [ -n "$paths" ]; then
  differ='' i=0 obj='application/vnd.github.object+json'
  set -f
  # shellcheck disable=SC2086  # paths holds only checked, space-joined paths
  for p in $paths; do
    i=$((i + 1))
    if ! get "contents/$p?ref=$GITHUB_SHA" "$dir/a$i.json" "$obj" || ! a=$(field "$dir/a$i.json" .sha) ||
      ! get "contents/$p?ref=$tip" "$dir/b$i.json" "$obj" || ! b=$(field "$dir/b$i.json" .sha); then
      err "Whether $p changed between this run's commit $GITHUB_SHA and $branch's tip $tip is unknown: GitHub's call for it failed or its answer didn't parse (above). $retry"
    fi
    [ "$a" = "$b" ] || differ="$differ${differ:+, }$p"
  done
  set +f
  if [ -z "$differ" ]; then
    echo "::notice title=commit check::$branch is at $tip now, not this run's $GITHUB_SHA, but these paths are the same at both, so this run goes on: ${paths// /, }"
    exit 0
  fi
  lead="$branch is at $tip now, not this run's $GITHUB_SHA, and these paths differ between the two: $differ. So this run stops here rather than deploy over the tip."
fi
err "$lead The newest ${GITHUB_WORKFLOW-} run deploys: if it failed, re-run that one. If the tip got no run (a [skip ci] in its message), start one with Run workflow on $branch. Re-running an older run like this one cancels the newest run while it waits. To roll back: vps's DEPLOY.md (tayl0r/vps) § GitHub repo settings (every repo), \"Rolling prod back\"."
