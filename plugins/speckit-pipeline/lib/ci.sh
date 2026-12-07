#!/usr/bin/env bash
# The CI_* and GH_* variables are this file's results, read by its callers.
# shellcheck disable=SC2034
# CI: reading a pull request's checks, and turning a red run into a digest a pass
# can act on.
#
# Sourced by bin/spec-run (implement waits on CI between passes) and by
# bin/spec-roadmap (the merge gate waits on it before merging). Needs lib/common.sh.
#
# ONE waiter for both, on purpose. Two loops that each decide what "green" means
# will eventually disagree, and the disagreement surfaces as an entry implement
# called green that the merge gate then refused, or the other way round.

if ! declare -F die >/dev/null 2>&1; then
  printf 'ci.sh: needs lib/common.sh sourced first\n' >&2
  return 1 2>/dev/null || exit 1
fi

# Timings, read at CALL time rather than defaulted at source time, so the test
# suite can set and unset them between sections. The names predate this file
# (they were the merge gate's alone) and are kept so existing settings still work.
#   SPEC_ROADMAP_CHECKS_POLL     seconds between looks at the checks     (30)
#   SPEC_ROADMAP_CHECKS_GRACE    how long "no checks yet" may last       (180)
#   SPEC_ROADMAP_CHECKS_TIMEOUT  how long checks may stay pending        (7200)
# The timeout was 3600. Measured on a field run: one repository's suite takes
# ~55 minutes before queue time, so an hour declined green-in-waiting runs as
# "still pending". Nothing runs while the runner waits, so a longer ceiling costs
# nothing but wall clock.
_ci_poll()    { printf '%s\n' "${SPEC_ROADMAP_CHECKS_POLL:-30}"; }
_ci_grace()   { printf '%s\n' "${SPEC_ROADMAP_CHECKS_GRACE:-180}"; }
_ci_timeout() { printf '%s\n' "${SPEC_ROADMAP_CHECKS_TIMEOUT:-7200}"; }

# A network failure is not an answer. "error connecting to api.github.com" was
# reported at the merge gate as "gh cannot read this repository" (field report,
# spec 550), which reads as a permissions problem and is not one; and inside the
# CI wait an unreachable GitHub looked like a PR with no checks.
_gh_conn_error() { # _gh_conn_error <stderr text>
  grep -qiE 'error connecting to|connection (reset|refused)|i/o timeout|TLS handshake|could not resolve host|no such host|unexpected EOF|HTTP 50[234]|Bad Gateway|Service Unavailable|Gateway Timeout|timed out' <<<"${1:-}"
}

# Run gh in a repository, retrying connection errors only. Sets GH_OUT (stdout),
# GH_ERR (stderr), GH_RC, and GH_CONN=1 when the last failure was a connection
# error. Any other failure is returned at once: retrying a 404 or a refusal
# asks the same question and gets the same answer.
#   SPEC_GH_RETRIES      attempts in all (4)
#   SPEC_GH_RETRY_DELAY  seconds before the first retry, doubling (5)
GH_OUT=""; GH_ERR=""; GH_RC=0; GH_CONN=0
gh_try() { # gh_try <repo> <gh args...>
  local repo="$1" errf tries delay i=1; shift
  tries="${SPEC_GH_RETRIES:-4}"; delay="${SPEC_GH_RETRY_DELAY:-5}"
  errf=$(mktemp "${TMPDIR:-/tmp}/gh-err.XXXXXX" 2>/dev/null) || errf=/dev/null
  while :; do
    GH_OUT=$(cd "$repo" && gh "$@" 2>"$errf"); GH_RC=$?
    GH_ERR=$( [ "$errf" = /dev/null ] || cat "$errf")
    GH_CONN=0
    [ "$GH_RC" -eq 0 ] && break
    _gh_conn_error "$GH_ERR" || break
    GH_CONN=1
    [ "$i" -ge "$tries" ] && break
    sleep "$delay"; delay=$((delay * 2)); i=$((i + 1))
  done
  [ "$errf" = /dev/null ] || rm -f "$errf"
  return "$GH_RC"
}

# The open pull request for the repository's current branch, and the commit it
# carries. Prints "<number>\t<head sha>", or nothing (and returns 1) when there is
# no remote, no branch, no open PR, or gh cannot say.
#
# No remote is checked FIRST and without gh: a repository with no remote cannot
# have a PR, and asking gh anyway reaches the network for a question git answers.
ci_pr_for_branch() { # ci_pr_for_branch <repo>
  local repo="$1" out
  [ -n "$(git -C "$repo" branch --show-current 2>/dev/null)" ] || return 1
  [ -n "$(git -C "$repo" remote 2>/dev/null)" ] || return 1
  command -v gh >/dev/null 2>&1 || return 1
  out=$(cd "$repo" && gh pr view --json number,headRefOid,state \
          --jq 'select(.state == "OPEN") | "\(.number)\t\(.headRefOid)"' 2>/dev/null) || return 1
  [ -n "$out" ] || return 1
  printf '%s\n' "$out"
}

# A pull request reference: a bare number (the repository's own) or
# owner/repo#N (another repository's). Sets CI_PRN and CI_SLUG.
CI_PRN=""; CI_SLUG=""
_ci_ref() { # _ci_ref <ref>
  case "$1" in
    */*'#'*) CI_SLUG="${1%%#*}"; CI_PRN="${1##*#}";;
    '#'*)    CI_SLUG="";         CI_PRN="${1#\#}";;
    *)       CI_SLUG="";         CI_PRN="$1";;
  esac
}

# Wait for every check on a pull request to finish, with no model running.
#
#   ci_await_checks <repo> <pr> [<sha>]
#
# <pr> is a number, or owner/repo#N for a pull request in another repository.
#
# Sets:
#   CI_RESULT   green | red | conflict | none | timeout | moved | unreachable
#   CI_FAILED   comma-separated names of the failed or cancelled checks
#   CI_TOTAL    how many checks there were
#   CI_CHECKS   the last `gh pr checks` JSON (name, bucket, link, completedAt)
#   CI_DONE_AT  epoch of the latest completedAt, or empty when gh did not say
#   CI_WAITED   seconds spent waiting
# Returns 0 for green, 1 for anything else.
#
# With a <sha>, a PR whose head moves off it while waiting is `moved`: the checks
# then describe someone else's commit, and reporting them as this one's is wrong.
#
# Polled rather than `--watch`ed so "no checks at all" and "checks not registered
# yet" can be told apart: a fresh push often has none for a minute, and a
# repository without CI has none forever.
CI_RESULT=""; CI_FAILED=""; CI_TOTAL=0; CI_CHECKS="[]"; CI_DONE_AT=""; CI_WAITED=0
ci_await_checks() {
  local repo="$1" pr sha="${3:-}" mstate head pending
  local poll grace timeout
  local -a R=()
  _ci_ref "$2"; pr="$CI_PRN"; [ -n "$CI_SLUG" ] && R=(-R "$CI_SLUG")
  poll=$(_ci_poll); grace=$(_ci_grace); timeout=$(_ci_timeout)
  CI_RESULT=""; CI_FAILED=""; CI_TOTAL=0; CI_CHECKS="[]"; CI_DONE_AT=""; CI_WAITED=0
  while :; do
    # Conflicts first, on every poll (#19). GitHub runs no pull_request
    # workflows on a PR that conflicts with its base, so a conflicted PR has no
    # checks, and that used to be reported as "no CI checks". Mergeability is
    # computed in the background and reads UNKNOWN at first, hence every poll.
    # An unreadable answer is not evidence either way.
    mstate=$(cd "$repo" && gh pr view "$pr" --json mergeable,mergeStateStatus \
               --jq '.mergeable + " " + .mergeStateStatus' ${R[@]+"${R[@]}"} 2>/dev/null) || mstate=""
    case "$mstate" in
      CONFLICTING*|*DIRTY) CI_RESULT=conflict; return 1;;
    esac
    if [ -n "$sha" ]; then
      head=$(cd "$repo" && gh pr view "$pr" --json headRefOid --jq '.headRefOid' ${R[@]+"${R[@]}"} 2>/dev/null) || head=""
      if [ -n "$head" ] && [ "$head" != "$sha" ]; then CI_RESULT=moved; return 1; fi
    fi
    # `gh pr checks` exits non-zero while checks are pending or failing and still
    # prints them, so the exit code alone says nothing. What matters is whether
    # GitHub answered: an unreachable GitHub is NOT "no checks", and does not
    # spend the grace period. It waits like a pending check, up to the timeout.
    gh_try "$repo" pr checks "$pr" --json name,bucket,link,completedAt ${R[@]+"${R[@]}"}; CI_CHECKS="$GH_OUT"
    if ! jq -e 'type == "array"' >/dev/null 2>&1 <<<"${CI_CHECKS:-}"; then
      CI_CHECKS="[]"
      if [ "$GH_CONN" -eq 1 ]; then
        [ "$CI_WAITED" -ge "$timeout" ] && { CI_RESULT=unreachable; CI_FAILED="$(head -1 <<<"$GH_ERR")"; return 1; }
        sleep "$poll"; CI_WAITED=$((CI_WAITED + poll)); continue
      fi
    fi
    CI_TOTAL=$(jq -r 'length' <<<"$CI_CHECKS")
    if [ "$CI_TOTAL" -eq 0 ]; then
      [ "$CI_WAITED" -ge "$grace" ] && { CI_RESULT=none; return 1; }
    else
      pending=$(jq -r '[.[] | select(.bucket == "pending")] | length' <<<"$CI_CHECKS")
      if [ "${pending:-0}" -eq 0 ]; then
        CI_FAILED=$(jq -r '[.[] | select(.bucket == "fail" or .bucket == "cancel") | .name] | join(", ")' <<<"$CI_CHECKS")
        # gh writes a zero time for a check that never completed; it is not a time.
        CI_DONE_AT=$(jq -r '[.[] | .completedAt // empty | select(startswith("0001") | not)
                             | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601] | max // empty' \
                       <<<"$CI_CHECKS" 2>/dev/null) || CI_DONE_AT=""
        if [ -n "$CI_FAILED" ]; then CI_RESULT=red; return 1; fi
        CI_RESULT=green; return 0
      fi
      [ "$CI_WAITED" -ge "$timeout" ] && { CI_RESULT=timeout; return 1; }
    fi
    sleep "$poll"
    CI_WAITED=$((CI_WAITED + poll))
  done
}

# Lines from a job log that name a failure, in one awk pass over the log with its
# GitHub timestamps and byte-order mark stripped.
#
# The FAILED/ERROR LINES are counted, never a summary line. Measured on a field
# log: a grep for pytest's "N failed in Xs" matched the workflow's echoed script
# source (`f"... failed or errored)"`) instead, and on that run pytest printed no
# such line at all.
#
# Recognised: pytest (FAILED/ERROR <path>.py...), jest and vitest (FAIL <file>),
# tsc (<file>(l,c): error TSnnnn), go (--- FAIL:), cargo (test ... FAILED), and
# GitHub's own `##[error]` annotations other than the generic exit-code one.
# A repository whose tool prints something else supplies .specify/ci-digest.
_ci_strip_log() { # stdin -> stdout
  LC_ALL=C sed -E $'1s/^\xEF\xBB\xBF//; s/^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z //'
}
_ci_failure_lines() { # stdin (stripped log) -> stdout
  LC_ALL=C awk '
    /^(FAILED|ERROR) [^ ]*\.py/                       { print; next }
    /^[[:space:]]*FAIL[[:space:]]+[^ ]+\.[cm]?[jt]sx?/ { sub(/^[[:space:]]+/, ""); print; next }
    /\.[cm]?tsx?\([0-9]+,[0-9]+\): error TS[0-9]+:/   { print; next }
    /^--- FAIL: /                                      { print; next }
    /^test .* \.\.\. FAILED$/                          { print; next }
    /^##\[error\]/ && !/Process completed with exit code/ { print; next }
  '
}

# The digest a pass is pointed at after a red run.
#
#   ci_failure_digest <repo> <out_file> <pr> <sha> <round>
#
# <pr> as for ci_await_checks: a number, or owner/repo#N.
#
# Reads CI_CHECKS (from ci_await_checks). Sets CI_FAIL_COUNT — unique failure
# lines, plus one for each failed check with none recognised — and CI_FAIL_HASH,
# a fingerprint of the failure set, so "the same failures came back" is a
# comparison rather than a judgement.
#
# A repository can replace the extractor: an executable .specify/ci-digest reads
# a stripped job log on stdin and prints one line per failure. That is the only
# plug-in point.
CI_FAIL_COUNT=0; CI_FAIL_HASH=""
ci_failure_digest() {
  local repo="$1" out="$2" pr="$3" sha="$4" round="$5"
  local tmp hook name link job lines n all="" unmatched="" api_repo="{owner}/{repo}"
  _ci_ref "$pr"; [ -n "$CI_SLUG" ] && api_repo="$CI_SLUG"
  case "$pr" in */*) ;; '#'*) ;; *) pr="#$pr";; esac
  tmp=$(mktemp "${TMPDIR:-/tmp}/ci-log.XXXXXX") || return 1
  hook="$repo/.specify/ci-digest"; [ -x "$hook" ] || hook=""
  CI_FAIL_COUNT=0
  while IFS=$'\t' read -r name link; do
    [ -n "$name" ] || continue
    job=$(printf '%s' "$link" | grep -oE '/job/[0-9]+' | tr -dc 0-9)
    if [ -z "$job" ]; then
      unmatched="$unmatched"$'\n'"### $name — not a GitHub Actions job, so there is no log to fetch"$'\n'"${link:-(no link)}"$'\n'
      CI_FAIL_COUNT=$((CI_FAIL_COUNT + 1)); all="$all"$'\n'"check:$name"
      continue
    fi
    if ! (cd "$repo" && gh api "repos/$api_repo/actions/jobs/$job/logs") 2>/dev/null | _ci_strip_log > "$tmp"; then
      : # an unreadable log is reported below as an empty one
    fi
    if [ -n "$hook" ]; then lines=$("$hook" < "$tmp" 2>/dev/null) || lines=""
    else lines=$(_ci_failure_lines < "$tmp"); fi
    lines=$(printf '%s\n' "$lines" | grep -v '^[[:space:]]*$' | LC_ALL=C sort -u)
    if [ -z "$lines" ]; then
      unmatched="$unmatched"$'\n'"### $name (job $job) — no failure lines recognised; the log's last 40 lines"$'\n''```'$'\n'"$(tail -n 40 "$tmp")"$'\n''```'$'\n'
      CI_FAIL_COUNT=$((CI_FAIL_COUNT + 1)); all="$all"$'\n'"check:$name"
    else
      n=$(printf '%s\n' "$lines" | wc -l | tr -d ' ')
      CI_FAIL_COUNT=$((CI_FAIL_COUNT + n)); all="$all"$'\n'"$lines"
    fi
  done < <(jq -r '.[] | select(.bucket == "fail" or .bucket == "cancel") | [.name, (.link // "")] | @tsv' <<<"$CI_CHECKS")
  rm -f "$tmp"
  all=$(printf '%s\n' "$all" | grep -v '^[[:space:]]*$' | LC_ALL=C sort -u)
  CI_FAIL_HASH=$(printf '%s\n' "$all" | cksum | awk '{print $1}')
  {
    printf '# CI report — red\n\n'
    printf 'pull request: %s\ncommit:       %s\nround:        %s\nchecks failed: %s\nfailures:     %s\n\n' \
      "$pr" "$sha" "$round" "$CI_FAILED" "$CI_FAIL_COUNT"
    printf 'Written by the runner after CI finished on that commit. Fix these, push, and\n'
    printf 'end the pass: the runner waits on the next CI run and writes this file again.\n'
    if [ -n "$(printf '%s\n' "$all" | grep -v '^check:')" ]; then
      printf '\n## By file\n\n```\n'
      printf '%s\n' "$all" | grep -v '^check:' | _ci_file_of | LC_ALL=C sort | uniq -c | sort -rn | head -40
      printf '```\n\n## By error\n\n```\n'
      printf '%s\n' "$all" | grep -v '^check:' | _ci_error_of | LC_ALL=C sort | uniq -c | sort -rn | head -20
      printf '```\n\n## Every failure line\n\n```\n'
      printf '%s\n' "$all" | grep -v '^check:' | head -300 | cut -c1-400
      printf '```\n'
    fi
    [ -n "$unmatched" ] && printf '\n## Checks without recognised failure lines\n%s' "$unmatched"
  } > "$out"
}
_ci_file_of() { # stdin failure lines -> one file per line
  LC_ALL=C awk '{
    l = $0
    if (l ~ /^(FAILED|ERROR) /)   { f = $2; sub(/::.*/, "", f); sub(/\[.*/, "", f); print f; next }
    if (l ~ /^FAIL[[:space:]]/)   { print $2; next }
    if (l ~ /\): error TS/)        { f = l; sub(/\(.*/, "", f); print f; next }
    print "(other)"
  }'
}
_ci_error_of() { # stdin failure lines -> one error summary per line
  LC_ALL=C awk '{
    l = $0
    # A parametrised node id can hold spaces and " - " inside its [brackets], so
    # the message starts after "] - " when there is one, else after the first " - ".
    if (l ~ /^(FAILED|ERROR) .* - /) {
      i = index(l, "] - "); if (i > 0) l = substr(l, i + 4); else sub(/^[^ ]+ [^ ]+ - /, "", l)
      print substr(l, 1, 100); next }
    if (l ~ /error TS[0-9]+:/)      { sub(/.*error TS/, "TS", l); print substr(l, 1, 100); next }
    print "(no message on the line)"
  }'
}

# The report after a green run, so the pass can tick its "CI green" task from a
# file rather than by asking gh again.
ci_green_report() { # ci_green_report <out_file> <pr> <sha> <round>
  {
    printf '# CI report — green\n\n'
    local pr="$2"; case "$pr" in */*|'#'*) ;; *) pr="#$pr";; esac
    printf 'pull request: %s\ncommit:       %s\nround:        %s\nchecks:       %s, all passed or skipped\n\n' \
      "$pr" "$3" "$4" "$CI_TOTAL"
    printf 'Written by the runner after CI finished on that commit. A task that waits on\n'
    printf 'CI passing for this commit can be ticked on the strength of this file.\n\n```\n'
    jq -r '.[] | "\(.bucket)\t\(.name)"' <<<"$CI_CHECKS"
    printf '```\n'
  } > "$1"
}

# ----------------------------------------------------- an entry's PR set -----
# One entry can ship as several pull requests: a stack in one repository, and
# companions in others. Measured on spec 550: four stacked PRs in one
# repository and five in four others, every CI round of which needed a
# supervising agent to read and relaunch, because the runner watched only the
# checked-out branch's PR.
#
# The set is DATA, in FEATURE_DIR/pull-requests.txt: one owner/repo#N (or a
# bare #N for this repository) per line; blank lines and anything after a `#`
# that follows whitespace are ignored. Implement adds each PR it opens. A merged
# or closed PR in it is skipped: its CI no longer gates anything.
ci_pr_set() { # ci_pr_set <feature_dir>  -> one reference per line
  local f="${1:-}/pull-requests.txt"
  [ -f "$f" ] || return 0
  LC_ALL=C awk '{ sub(/[[:space:]]+#.*$/, ""); sub(/^[[:space:]]+/, ""); sub(/[[:space:]]+$/, "")
                  if ($0 ~ /^([A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+)?#[0-9]+$/) print }' "$f"
}

# The head commit of every OPEN pull request in the set, "<ref>\t<sha>" per line.
# An unreadable PR is left out; a set that reads as empty is no set.
ci_pr_set_heads() { # ci_pr_set_heads <repo> <feature_dir>
  local repo="$1" ref line
  local -a R
  while IFS= read -r ref; do
    _ci_ref "$ref"; R=(); [ -n "$CI_SLUG" ] && R=(-R "$CI_SLUG")
    line=$(cd "$repo" && gh pr view "$CI_PRN" --json state,headRefOid \
             --jq 'select(.state == "OPEN") | .headRefOid' ${R[@]+"${R[@]}"} 2>/dev/null) || continue
    [ -n "$line" ] && printf '%s\t%s\n' "$ref" "$line"
  done < <(ci_pr_set "$2")
  return 0
}

# Wait on every PR in a heads list (from ci_pr_set_heads), one after another.
# Sets CI_RESULT for the set: the first PR that is neither green nor red stops
# it (CI_SET_BAD names that PR); otherwise red if any is red (CI_SET_RED lists
# them), else green. CI_DONE_AT is the latest completion across the set and
# CI_WAITED the total wait. Each red PR's digest is written to <dir>/<i>.digest.
CI_SET_RED=""; CI_SET_BAD=""
ci_await_set() { # ci_await_set <repo> <heads> <digest_dir> <round>
  local repo="$1" heads="$2" dir="$3" round="$4" ref sha i=0 waited=0 done_at="" any_red=""
  CI_SET_RED=""; CI_SET_BAD=""
  while IFS=$'\t' read -r ref sha; do
    [ -n "$ref" ] || continue
    i=$((i + 1))
    ci_await_checks "$repo" "$ref" "$sha"
    waited=$((waited + CI_WAITED))
    if [ -n "$CI_DONE_AT" ] && { [ -z "$done_at" ] || [ "$CI_DONE_AT" -gt "$done_at" ]; }; then done_at="$CI_DONE_AT"; fi
    case "$CI_RESULT" in
      green) ;;
      red)   any_red=1; CI_SET_RED="${CI_SET_RED:+$CI_SET_RED, }$ref"
             ci_failure_digest "$repo" "$dir/$i.digest" "$ref" "$sha" "$round";;
      *)     CI_SET_BAD="$ref"; CI_WAITED=$waited; CI_DONE_AT="$done_at"; return 1;;
    esac
  done <<<"$heads"
  CI_WAITED=$waited; CI_DONE_AT="$done_at"
  if [ -n "$any_red" ]; then CI_RESULT=red; return 1; fi
  CI_RESULT=green; return 0
}

# One report for the whole set, in the shape of a single PR's, so the pass and
# ci_report_pointer read it the same way. Sets CI_FAIL_COUNT (summed over the
# set) and CI_FAIL_HASH (over every PR's failure set).
ci_set_report() { # ci_set_report <out_file> <green|red> <heads> <digest_dir> <round>
  local out="$1" verdict="$2" heads="$3" dir="$4" round="$5" f n h="" refs
  refs=$(cut -f1 <<<"$heads" | paste -sd ' ' -)
  CI_FAIL_COUNT=0
  for f in "$dir"/*.digest; do
    [ -f "$f" ] || continue
    n=$(awk '/^failures:/{print $2; exit}' "$f"); CI_FAIL_COUNT=$((CI_FAIL_COUNT + ${n:-0}))
    h="$h$(sed -n '/^## /,$p' "$f" | cksum | awk '{print $1}')"
  done
  CI_FAIL_HASH=$(printf '%s' "$h" | cksum | awk '{print $1}')
  {
    printf '# CI report — %s\n\n' "$verdict"
    printf 'pull request: %s\ncommit:       several, one per pull request below\nround:        %s\n' "$refs" "$round"
    [ "$verdict" = red ] && printf 'red on:       %s\nfailures:     %s\n' "$CI_SET_RED" "$CI_FAIL_COUNT"
    printf '\nWritten by the runner after CI finished on every pull request of this entry.\n'
    if [ "$verdict" = red ]; then
      printf 'Fix these, push, and end the pass: the runner waits on the next CI runs.\n'
    else
      printf 'A task waiting on CI passing for these commits can be ticked on the strength of it.\n'
    fi
    printf '\n## The set\n\n```\n%s\n```\n' "$heads"
    for f in "$dir"/*.digest; do
      [ -f "$f" ] || continue
      printf '\n## %s\n\n' "$(awk '/^pull request:/{print $3; exit}' "$f")"
      sed -n '/^commit:/,$p' "$f" | sed 's/^## /### /'
    done
  } > "$out"
}
