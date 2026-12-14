#!/usr/bin/env bash
# A declared merge plan: an entry that ships as several pull requests, in
# several repositories, merged in a fixed order with deploy waits between.
# Design and the decisions behind it: docs/design/merge-plan.md.
#
# Sourced by bin/spec-roadmap after lib/common.sh, lib/ci.sh and lib/roadmap.sh.
#
# The rule the whole file is built around:
#
#   The runner executes a merge plan a HUMAN approved. It never executes one a
#   phase wrote, or one changed after approval.
#
# The gate this extends was written so that merging is decided by fixed
# conditions in code, never by a model. A plan that a phase authored would bring
# that judgement back, because the plan IS the decision. So the plan's sha256 is
# recorded by `spec-roadmap approve-merge-plan`, which refuses without an
# interactive terminal and wants the entry's slug typed back, and it is compared
# before every step.

if ! declare -F gh_try >/dev/null 2>&1 || ! declare -F _am_pick_method >/dev/null 2>&1; then
  printf 'mergeplan.sh: needs lib/common.sh, lib/ci.sh and lib/roadmap.sh sourced first\n' >&2
  return 1 2>/dev/null || exit 1
fi

# Seconds between looks at a deploy run. Read at call time, for the suite.
_mp_poll() { printf '%s\n' "${SPEC_ROADMAP_DEPLOY_POLL:-30}"; }

# Where a repository's git objects are fetched from and pushed to, for a restack.
# A printf template with one %s, the owner/repo. Overridable for the suite, which
# points it at local bare repositories.
_mp_git_url() { # <owner/repo>
  # shellcheck disable=SC2059 # the template is the format, on purpose
  printf "${SPEC_ROADMAP_GIT_URL:-https://github.com/%s.git}\n" "$1"
}

_mp_sha256() { # stdin -> hex
  if command -v sha256sum >/dev/null 2>&1; then sha256sum | cut -d' ' -f1
  else shasum -a 256 | cut -d' ' -f1; fi
}

# ------------------------------------------------------------- the plan -------

# The entry's plan as compact JSON, or nothing.
merge_plan_get() { # <roadmap_file> <entry_slug>
  jq -c --arg s "$2" '.entries[] | select(.slug == $s) | .merge_plan // empty' "$1" 2>/dev/null
}

# Canonical (sorted keys, compact), so whitespace and key order in the
# hand-edited roadmap file do not count as a change.
merge_plan_hash() { # <plan_json>
  jq -cS . <<<"$1" | _mp_sha256
}

# Prints the reason and returns 1 when the plan cannot be run. Checked by
# roadmap_validate, so a bad plan is refused before any phase is billed rather
# than at the gate an hour later.
merge_plan_validate() { # <plan_json>
  local plan="$1" why
  why=$(jq -r '
    def ref: test("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+#[0-9]+$");
    def repo: test("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$");
    if type != "array" then "merge_plan must be an array of steps"
    elif length == 0 then "merge_plan has no steps"
    else
      [ to_entries[] | .key as $i | .value as $s | ($i + 1 | tostring) as $n
        | if ($s | type) != "object" or ($s | length) != 1 then
            "step \($n) must be an object with exactly one of merge, await_deploy, pause"
          elif $s | has("merge") then
            if ($s.merge | type) == "string" and ($s.merge | ref) then empty
            else "step \($n): merge must be \"owner/repo#N\"" end
          elif $s | has("await_deploy") then
            ($s.await_deploy) as $d
            | if ($d | type) != "object" then "step \($n): await_deploy must be an object"
              elif (($d.repo // "") | repo | not) then "step \($n): await_deploy needs repo \"owner/repo\""
              elif (($d.workflow // "") == "") then "step \($n): await_deploy needs a workflow"
              elif ($d.timeout_minutes != null and (($d.timeout_minutes | type) != "number" or $d.timeout_minutes < 0)) then
                "step \($n): timeout_minutes must be a non-negative number"
              else empty end
          elif $s | has("pause") then
            if ($s.pause | type) == "string" and ($s.pause | length) > 0 then empty
            else "step \($n): pause must say what a human does" end
          elif $s | has("run") then
            "step \($n): run steps are not supported; use a pause for what a human runs"
          else "step \($n): unknown step \(($s | keys)[0])" end
      ] as $errs
      | if ($errs | length) > 0 then $errs[0]
        else
          # A deploy wait needs a merge before it in that repository: it waits on
          # THAT merge commit, so there must be one to wait on.
          ( [ to_entries[] | select(.value | has("await_deploy")) | {i: .key, r: .value.await_deploy.repo} ] ) as $waits
          | ( [ to_entries[] | select(.value | has("merge")) | {i: .key, r: (.value.merge | split("#")[0])} ] ) as $merges
          | ( [ $waits[] | . as $w | select([ $merges[] | select(.r == $w.r and .i < $w.i) ] | length == 0)
                | "step \($w.i + 1): await_deploy in \($w.r) has no merge before it in that repository" ] ) as $orph
          | ( [ to_entries[]| select(.value | has("merge")) | .value.merge ] | group_by(.) | map(select(length > 1) | .[0]) ) as $dup
          | if ($orph | length) > 0 then $orph[0]
            elif ($dup | length) > 0 then "\($dup[0]) appears twice in the plan"
            else "" end
        end
    end' <<<"$plan" 2>/dev/null) || why="merge_plan is not valid JSON"
  [ -z "$why" ] && return 0
  printf '%s\n' "$why"; return 1
}

# The plan as numbered lines, for approval and for `show`. With a repo, each
# merge step names the PR's title and base, read from GitHub; an unreadable PR
# says so rather than hiding the line.
merge_plan_describe() { # <repo> <plan_json> [offline]
  local repo="$1" plan="$2" offline="${3:-}" n i kind val slug prn line
  n=$(jq -r 'length' <<<"$plan")
  i=0
  while [ "$i" -lt "$n" ]; do
    kind=$(jq -r ".[$i] | keys[0]" <<<"$plan")
    case "$kind" in
      merge)
        val=$(jq -r ".[$i].merge" <<<"$plan"); slug=${val%%#*}; prn=${val##*#}
        line="merge $val"
        if [ -z "$offline" ] && gh_try "$repo" pr view "$prn" -R "$slug" --json title,baseRefName,state \
             --jq '"\(.title)  → \(.baseRefName)  [\(.state | ascii_downcase)]"'; then
          line="$line   $GH_OUT"
        elif [ -z "$offline" ]; then
          line="$line   (could not read it: $(head -1 <<<"${GH_ERR:-$GH_OUT}"))"
        fi;;
      await_deploy)
        line=$(jq -r ".[$i].await_deploy | \"wait for \(.workflow) in \(.repo)\(if .branch then \" on \" + .branch else \"\" end) to succeed (up to \(.timeout_minutes // 60) min)\"" <<<"$plan");;
      pause)
        line="pause: $(jq -r ".[$i].pause" <<<"$plan")";;
      *) line="$kind";;
    esac
    printf '  %2d. %s\n' "$((i + 1))" "$line"
    i=$((i + 1))
  done
}

# 0 when the plan in the roadmap file is the one approved; otherwise sets
# AUTO_MERGE_WHY and returns 2.
_mp_check_approved() { # <state_file> <entry_slug> <plan_json>
  local want have
  want=$(roadmap_entry_get "$1" "$2" merge_plan_sha256 "")
  if [ -z "$want" ]; then
    _am_decline "its merge plan has not been approved: run spec-roadmap approve-merge-plan $2 yourself, in a terminal"; return 2
  fi
  have=$(merge_plan_hash "$3")
  if [ "$have" != "$want" ]; then
    _am_decline "the merge plan changed since it was approved: re-read it, then run spec-roadmap approve-merge-plan $2"; return 2
  fi
  return 0
}

# -------------------------------------------------------------- GitHub -------

MP_PR="{}"
_mp_pr() { # <repo> <owner/repo> <n>  -> MP_PR, or 1 with AUTO_MERGE_WHY
  if ! gh_try "$1" pr view "$3" -R "$2" \
       --json number,title,state,isDraft,baseRefName,headRefName,headRefOid,mergeCommit,isCrossRepository; then
    if [ "$GH_CONN" -eq 1 ]; then
      _am_decline "could not reach GitHub to read $2#$3 ($(head -1 <<<"$GH_ERR")); re-run once it is back"
    else
      _am_decline "could not read $2#$3: $(head -1 <<<"${GH_ERR:-$GH_OUT}")"
    fi
    return 2
  fi
  MP_PR="$GH_OUT"
  return 0
}
_mp_f() { jq -r "$1 // empty" <<<"$MP_PR"; }

# ------------------------------------------------------------- restack -------
# After a stacked parent A is squash-merged, its child B still carries A's
# original commits, and GitHub reports B as conflicting (measured on spec 550:
# update-branch on B returned 422 CONFLICT). What resolved it, with no history
# rewritten, and what this does:
#
#   1. prove A's merge commit has exactly A's head tree (the squash landed A,
#      and only A);
#   2. prove A's head is an ancestor of B's head (B really is stacked on A);
#   3. make a merge commit on B whose parents are B's head and A's merge
#      commit, with B's own tree (what `git merge -s ours` makes);
#   4. push it as a fast-forward of B's branch. Never forced.
#
# The two proofs are what make "keep B's tree" correct: by 1, everything the
# merge commit brings in is already in A's head, and by 2, A's head is in B.
# It merges A's merge commit, NOT the base branch's tip: anything that landed on
# the base after A is someone else's work, and "ours" would silently drop it.
# If B is still behind the base after this, GitHub's own checks see that, and a
# real conflict stops at the gate as any conflict does.
#
# Returns 0 when B needs nothing or was restacked; 2 with AUTO_MERGE_WHY when it
# cannot be done safely. Sets MP_RESTACKED=1 when it pushed.
MP_RESTACKED=0
_mp_restack() { # <repo> <owner/repo> <A json> <B json>
  local repo="$1" slug="$2" a="$3" b="$4"
  local an am ah abase ahead bn bh bhead bbase url g new ta tm tb tn out name email
  MP_RESTACKED=0
  an=$(jq -r .number <<<"$a"); am=$(jq -r '.mergeCommit.oid // empty' <<<"$a")
  ah=$(jq -r .headRefOid <<<"$a"); abase=$(jq -r .baseRefName <<<"$a"); ahead=$(jq -r .headRefName <<<"$a")
  bn=$(jq -r .number <<<"$b"); bh=$(jq -r .headRefOid <<<"$b")
  bhead=$(jq -r .headRefName <<<"$b"); bbase=$(jq -r .baseRefName <<<"$b")
  [ -n "$am" ] || { _am_decline "$slug#$an reads as merged but GitHub gave no merge commit"; return 2; }

  url=$(_mp_git_url "$slug")
  g=$(mktmpd) || { _am_decline "could not make a scratch directory to restack $slug#$bn"; return 2; }
  git init -q --bare "$g" 2>/dev/null
  local -a GC=(git -C "$g")
  case "$url" in https://*) GC+=(-c credential.helper= -c "credential.helper=!gh auth git-credential");; esac
  if ! out=$("${GC[@]}" fetch -q "$url" "+refs/pull/$an/head:refs/mp/a" "+refs/heads/$bhead:refs/mp/b" \
               "+refs/heads/$abase:refs/mp/base" 2>&1); then
    rm -rf "$g"; _am_decline "could not fetch $slug to check whether #$bn is stacked on #$an: $(tail -1 <<<"$out")"; return 2
  fi
  if [ "$(git -C "$g" rev-parse refs/mp/b)" != "$bh" ]; then
    rm -rf "$g"; _am_decline "$slug#$bn's branch moved while it was being read; re-run"; return 2
  fi
  if [ "$(git -C "$g" rev-parse refs/mp/a)" != "$ah" ]; then
    rm -rf "$g"; _am_decline "$slug#$an's head on GitHub is not the commit it was merged at; restack #$bn yourself"; return 2
  fi
  # Already contains A's merge: restacked before (a re-run), or merged by hand.
  if git -C "$g" merge-base --is-ancestor "$am" refs/mp/b 2>/dev/null; then rm -rf "$g"; return 0; fi
  # Not stacked on A at all: nothing to do here.
  if ! git -C "$g" merge-base --is-ancestor "$ah" refs/mp/b 2>/dev/null; then rm -rf "$g"; return 0; fi

  if [ "$(jq -r .isCrossRepository <<<"$b")" = true ]; then
    rm -rf "$g"; _am_decline "$slug#$bn is stacked on #$an but comes from a fork, which the runner does not push to: restack it yourself"; return 2
  fi
  ta=$(git -C "$g" rev-parse "$ah^{tree}"); tm=$(git -C "$g" rev-parse "$am^{tree}" 2>/dev/null)
  if [ "$ta" != "$tm" ]; then
    rm -rf "$g"
    _am_decline "$slug#$bn is stacked on #$an, but #$an's merge commit does not have #$an's tree ($abase had other changes), so keeping #$bn's tree could drop them: restack #$bn yourself"
    return 2
  fi
  tb=$(git -C "$g" rev-parse "refs/mp/b^{tree}")
  name=$(git -C "$repo" config user.name 2>/dev/null || echo spec-roadmap)
  email=$(git -C "$repo" config user.email 2>/dev/null || echo spec-roadmap@localhost)
  new=$(GIT_AUTHOR_NAME="$name" GIT_AUTHOR_EMAIL="$email" GIT_COMMITTER_NAME="$name" GIT_COMMITTER_EMAIL="$email" \
        git -C "$g" commit-tree "$tb" -p refs/mp/b -p "$am" \
          -m "Restack onto #$an's merge commit" \
          -m "Made by spec-roadmap after #$an was merged. #$an's merge commit has exactly #$an's tree, and #$an's head is already in this branch, so this commit keeps this branch's tree unchanged.") || {
    rm -rf "$g"; _am_decline "could not make the restack commit for $slug#$bn"; return 2; }
  tn=$(git -C "$g" rev-parse "$new^{tree}")
  if [ "$tn" != "$tb" ]; then rm -rf "$g"; _am_decline "the restack commit for $slug#$bn changed its tree; not pushed"; return 2; fi
  if ! out=$("${GC[@]}" push -q "$url" "$new:refs/heads/$bhead" 2>&1); then
    rm -rf "$g"; _am_decline "pushing the restack of $slug#$bn was refused: $(tail -1 <<<"$out")"; return 2
  fi
  rm -rf "$g"
  MP_RESTACKED=1
  say "    restacked $slug#$bn onto #$an's merge commit (its files are unchanged)"
  # Stacked by base, too: B targets A's branch. Merging it there would land it
  # on A's branch, not on A's base. Retargeted only now, after the restack, so
  # its diff against the new base is B's own work and nothing of A's.
  if [ "$bbase" = "$ahead" ]; then
    if ! gh_try "$repo" pr edit "$bn" -R "$slug" --base "$abase"; then
      _am_decline "restacked $slug#$bn, but could not retarget it from $ahead to $abase: $(head -1 <<<"${GH_ERR:-$GH_OUT}")"; return 2
    fi
    say "    retargeted $slug#$bn from $ahead to $abase"
  fi
  return 0
}

# ---------------------------------------------------------------- steps -------

# The earlier merge steps in the same repository, as PR numbers, nearest first.
_mp_earlier_merges() { # <plan_json> <index> <owner/repo>
  jq -r --argjson k "$2" --arg r "$3" '
    [ to_entries[] | select(.key < $k and (.value | has("merge")))
      | .value.merge | select(split("#")[0] == $r) | split("#")[1] ] | reverse | .[]' <<<"$1"
}

_mp_merge_step() { # <repo> <plan_json> <index>
  local repo="$1" plan="$2" k="$3" ref slug prn state head base m pa info rules method out ahead
  ref=$(jq -r ".[$k].merge" <<<"$plan"); slug=${ref%%#*}; prn=${ref##*#}
  _mp_pr "$repo" "$slug" "$prn" || return 2
  state=$(_mp_f .state)
  case "$state" in
    MERGED) say "    $ref is merged"; return 0;;
    CLOSED) _am_decline "$ref was closed without being merged"; return 2;;
  esac
  if [ "$(_mp_f .isDraft)" = true ]; then
    gh_try "$repo" pr ready "$prn" -R "$slug" || {
      _am_decline "$ref is a draft and gh pr ready was refused: $(head -1 <<<"${GH_ERR:-$GH_OUT}")"; return 2; }
    say "    marked draft $ref ready for review"
  fi

  # Stacked on an earlier step that has merged? Restack before anything reads
  # its checks: GitHub runs none on a PR it calls conflicting.
  for m in $(_mp_earlier_merges "$plan" "$k" "$slug"); do
    local bjson="$MP_PR"
    _mp_pr "$repo" "$slug" "$m" || return 2
    pa="$MP_PR"; MP_PR="$bjson"
    [ "$(jq -r .state <<<"$pa")" = MERGED ] || continue
    _mp_restack "$repo" "$slug" "$pa" "$MP_PR" || return 2
    [ "$MP_RESTACKED" -eq 1 ] && { _mp_pr "$repo" "$slug" "$prn" || return 2; }
  done
  # Still aimed at an earlier step's branch: merging would land it there.
  base=$(_mp_f .baseRefName)
  for m in $(_mp_earlier_merges "$plan" "$k" "$slug"); do
    local bjson="$MP_PR"
    _mp_pr "$repo" "$slug" "$m" || return 2
    ahead=$(_mp_f .headRefName); MP_PR="$bjson"
    if [ "$base" = "$ahead" ]; then
      _am_decline "$ref targets $ahead, the branch of $slug#$m, so merging it would not land it on $slug's base; retarget it"; return 2
    fi
  done

  head=$(_mp_f .headRefOid)
  say "    waiting for the checks on $ref"
  ci_await_checks "$repo" "$ref" "$head" || case "$CI_RESULT" in
    conflict) _am_decline "$ref conflicts with $base: resolve it, push, and re-run"; return 2;;
    none)     _am_decline "$ref has no CI checks, so CI green cannot be established"; return 2;;
    red)      _am_decline "checks failed on $ref: $CI_FAILED"; return 2;;
    timeout)  _am_decline "checks on $ref were still pending after ${CI_WAITED}s"; return 2;;
    moved)    _am_decline "$ref's head moved while its checks were read; re-run"; return 2;;
    unreachable) _am_decline "could not reach GitHub to read the checks on $ref for ${CI_WAITED}s ($CI_FAILED); re-run once it is back"; return 2;;
    *)        _am_decline "checks on $ref could not be read ($CI_RESULT)"; return 2;;
  esac
  say "    all $CI_TOTAL check(s) green on $ref"

  # The method, from THAT repository's flags and its base branch's rules.
  if ! gh_try "$repo" repo view "$slug" --json squashMergeAllowed,mergeCommitAllowed,rebaseMergeAllowed; then
    _am_decline "could not read $slug's merge settings: $(head -1 <<<"${GH_ERR:-$GH_OUT}")"; return 2
  fi
  info="$GH_OUT"
  rules=$(cd "$repo" && gh api "repos/$slug/rules/branches/$base" 2>/dev/null) || rules='[]'
  jq -e 'type == "array"' <<<"$rules" >/dev/null 2>&1 || rules='[]'
  method=$(_am_pick_method "$info" "$rules" "${ROADMAP_MERGE_METHOD:-}")
  [ -n "$method" ] || { _am_decline "no merge method is allowed for $ref by both $slug's settings and its $base rules${ROADMAP_MERGE_METHOD:+ (the roadmap asks for $ROADMAP_MERGE_METHOD)}"; return 2; }

  # --match-head-commit: merge exactly the commit whose checks were read.
  # No --admin: protection that wants a human still gets one.
  if ! gh_try "$repo" pr merge "$prn" -R "$slug" "--$method" --match-head-commit "$head"; then
    _am_decline "gh pr merge $ref was refused: $(tail -1 <<<"${GH_ERR:-$GH_OUT}")"; return 2
  fi
  _mp_pr "$repo" "$slug" "$prn" || return 2
  if [ "$(_mp_f .state)" != MERGED ]; then
    _am_decline "$ref was accepted for merging but is not merged yet (a merge queue?); re-run once it is"; return 2
  fi
  say "    merged $ref ($method)"
  return 0
}

_mp_await_deploy_step() { # <repo> <plan_json> <index>
  local repo="$1" plan="$2" k="$3" slug wf branch tmo m sha waited=0 poll run st concl url
  slug=$(jq -r ".[$k].await_deploy.repo" <<<"$plan")
  wf=$(jq -r ".[$k].await_deploy.workflow" <<<"$plan")
  branch=$(jq -r ".[$k].await_deploy.branch // empty" <<<"$plan")
  tmo=$(jq -r ".[$k].await_deploy.timeout_minutes // 60" <<<"$plan")
  tmo=$(awk -v m="$tmo" 'BEGIN{printf "%d", m * 60}')
  poll=$(_mp_poll)
  m=$(_mp_earlier_merges "$plan" "$k" "$slug" | head -1)
  _mp_pr "$repo" "$slug" "$m" || return 2
  [ "$(_mp_f .state)" = MERGED ] || { _am_decline "the deploy wait follows $slug#$m, which is not merged"; return 2; }
  sha=$(_mp_f .mergeCommit.oid)
  [ -n "$branch" ] || branch=$(_mp_f .baseRefName)
  say "    waiting for $wf in $slug on ${sha:0:12} ($branch)"
  while :; do
    if gh_try "$repo" run list -R "$slug" --workflow "$wf" --branch "$branch" --commit "$sha" \
         --json databaseId,status,conclusion,url --limit 5; then
      run=$(jq -c '.[0] // empty' <<<"$GH_OUT" 2>/dev/null)
      if [ -n "$run" ]; then
        st=$(jq -r .status <<<"$run"); concl=$(jq -r '.conclusion // ""' <<<"$run"); url=$(jq -r '.url // ""' <<<"$run")
        if [ "$st" = completed ]; then
          if [ "$concl" = success ]; then say "    $wf succeeded${url:+: $url}"; return 0; fi
          _am_decline "$wf in $slug concluded ${concl:-without a conclusion} for ${sha:0:12}${url:+: $url}"; return 2
        fi
      fi
    elif [ "$GH_CONN" -ne 1 ]; then
      _am_decline "could not list $wf runs in $slug: $(head -1 <<<"${GH_ERR:-$GH_OUT}")"; return 2
    fi
    if [ "$waited" -ge "$tmo" ]; then
      if [ -n "${run:-}" ]; then _am_decline "$wf in $slug was still $st after $((waited / 60)) min"
      else _am_decline "no $wf run for ${sha:0:12} appeared in $slug within $((waited / 60)) min"; fi
      return 2
    fi
    sleep "$poll"; waited=$((waited + poll))
  done
}

# ----------------------------------------------------------------- run -------

# Execute the entry's approved plan from the first step not done. Every step asks
# GitHub whether it is done, not the state file, so a crash between a merge and
# its record is harmless. Only a pause, which GitHub cannot see, is recorded.
#
# 0 when every step is done; 2 with AUTO_MERGE_WHY when it stopped. It never
# skips a step and never reorders one.
merge_plan_run() { # <repo> <state_file> <roadmap_file> <entry_slug>
  local repo="$1" st="$2" rm="$3" slug="$4" plan n k kind text
  plan=$(merge_plan_get "$rm" "$slug")
  n=$(jq -r 'length' <<<"$plan")
  say "    merge plan: $n step(s)"
  k=0
  while [ "$k" -lt "$n" ]; do
    # Re-read and re-check before EVERY step: the roadmap file is hand-edited,
    # and a plan changed mid-run is not the plan that was approved.
    plan=$(merge_plan_get "$rm" "$slug")
    _mp_check_approved "$st" "$slug" "$plan" || return 2
    kind=$(jq -r ".[$k] | keys[0]" <<<"$plan")
    say "    step $((k + 1))/$n: $kind"
    case "$kind" in
      merge)        _mp_merge_step "$repo" "$plan" "$k" || { AUTO_MERGE_WHY="merge plan step $((k + 1)): $AUTO_MERGE_WHY"; return 2; };;
      await_deploy) _mp_await_deploy_step "$repo" "$plan" "$k" || { AUTO_MERGE_WHY="merge plan step $((k + 1)): $AUTO_MERGE_WHY"; return 2; };;
      pause)
        if jq -e --argjson k "$k" 'any((.merge_plan_pauses // [])[]; . == $k)' >/dev/null 2>&1 \
             <<<"$(jq -c --arg s "$slug" '.entries[$s] // {}' "$st")"; then
          say "    passed (a human was asked at an earlier run)"
        else
          text=$(jq -r ".[$k].pause" <<<"$plan")
          roadmap_entry_set "$st" "$slug" "$(jq -c --arg s "$slug" --argjson k "$k" \
            '(.entries[$s].merge_plan_pauses // []) + [$k] | {merge_plan_pauses: .}' "$st")"
          _am_decline "merge plan step $((k + 1)) is a pause: $text. Then re-run spec-roadmap run; the plan continues at step $((k + 2))"
          return 2
        fi;;
    esac
    k=$((k + 1))
  done
  return 0
}
