#!/usr/bin/env bash
# Artifact verification. Sourced by bin/spec-run.
#
# The phase process reports its own outcome, and that report is NOT the authority.
# A process can exit 0 without having done the thing; a model can narrate success
# it did not achieve. So every phase is judged by the state of the file it exists
# to produce, read off disk after the process is gone.
#
# Each verifier prints "<status>\t<note>" and always exits 0.
#   ok           the artifact is present and coherent — advance
#   needs_input  the artifact exists but records an open question — stop, ask
#   failed       the artifact is absent or unusably thin — stop
#   unevaluated  the phase declares no artifact. NOT a pass. A check that never
#                ran and a check that passed are the pair this tool separates.

# This file needs file_sha() from common.sh. Declare the dependency loudly: with
# it absent, every hash compares empty-against-empty, the scope check reports the
# whole dirty tree, and two of this project's own tests passed on that — a check
# that cannot compute its comparison must fail, not accuse.
if ! declare -F file_sha >/dev/null 2>&1; then
  printf 'verify.sh: file_sha() is unavailable — source lib/common.sh first\n' >&2
  return 1 2>/dev/null || exit 1
fi

MIN_ARTIFACT_BYTES=${MIN_ARTIFACT_BYTES:-400}

_bytes() { [ -f "$1" ] && wc -c < "$1" | tr -d ' ' || echo 0; }

_clarification_markers() { # count unresolved template markers
  local n
  [ -f "$1" ] || { echo 0; return; }
  # The BRACKETED form only. spec-kit writes a real marker as
  # `[NEEDS CLARIFICATION: what is unclear]`, and matching the bare phrase is
  # defeated by prose ABOUT the phrase — which is not hypothetical: a real plan
  # wrote "Every \"NEEDS CLARIFICATION\" candidate was resolved by reading the
  # tree" above a table of resolutions, and the pipeline stopped the roadmap for
  # a question that did not exist. A guard whose target phrase can appear in a
  # sentence saying the target is absent has to match the SYNTAX, not the words.
  #
  # grep -c PRINTS 0 and EXITS 1 when there is no match, so `|| echo 0` emits
  # two lines and every later integer test on it errors out — while still
  # reaching the right branch, which is how that survived a passing suite too.
  n=$(grep -cE '\[NEEDS CLARIFICATION' "$1" 2>/dev/null || true)
  printf '%s\n' "${n:-0}"
}

_tasks_blocked() { # count unchecked tasks the SPEC marks as not-ours-to-do
  local f="${1:-}/tasks.md" c
  [ -f "$f" ] || { printf '0\n'; return 0; }
  # Only an UNCHECKED box whose text opens with the 🛑 BLOCKED marker counts. The
  # marker has to be explicit and at the front — a task that merely mentions the
  # word, or a ticked one, must not qualify, or the count becomes a place to hide
  # unfinished work.
  #
  # 🛑 …and a marker that has gone STALE does not count (#17). A pass marks
  # tasks BLOCKED on a prerequisite ("needs T001: the registry is unreachable").
  # Once that prerequisite task is ticked, the marker is no longer true, but it
  # still read as owed: the remainder counted as zero open work, no implement
  # pass ran to notice, and review reported 53 tasks undelivered. A blocked task
  # whose reason names other task IDs, ALL of them now ticked, is open work
  # again. A reason that names no task (a real device, a human eye) can't go
  # stale this way, and stays owed.
  c=$(awk '
    { lines[NR] = $0 }
    /^[[:space:]]*[-*][[:space:]]+\[[xX]\]/ {
      if (match($0, /T[0-9]+(\.[0-9]+)*[a-z]?/)) done[substr($0, RSTART, RLENGTH)] = 1
    }
    END {
      n = 0
      for (i = 1; i <= NR; i++) {
        l = lines[i]
        if (l !~ /^[[:space:]]*-[[:space:]]*\[[[:space:]]\][[:space:]]*(T[0-9]+(\.[0-9]+)*[a-z]?[[:space:]]+)?(\[[A-Za-z0-9]+\][[:space:]]*)*(\*\*|__)?🛑[[:space:]]*BLOCKED/) continue
        own = ""; if (match(l, /T[0-9]+(\.[0-9]+)*[a-z]?/)) own = substr(l, RSTART, RLENGTH)
        why = l; sub(/^.*BLOCKED/, "", why)
        named = 0; open_dep = 0
        while (match(why, /T[0-9]+(\.[0-9]+)*[a-z]?/)) {
          id = substr(why, RSTART, RLENGTH); why = substr(why, RSTART + RLENGTH)
          if (id == own) continue
          named++; if (!(id in done)) open_dep = 1
        }
        if (named > 0 && !open_dep) continue   # stale: every task it waits on is done
        n++
      }
      print n
    }' "$f" 2>/dev/null) || c=0
  printf '%s\n' "${c:-0}"
}

_template_placeholders() { # count UNFILLED template placeholders
  local n
  [ -f "$1" ] || { echo 0; return; }
  # Precision over recall, deliberately. The vendored templates carry dozens of
  # lowercase placeholders (`[name]`, `[endpoint]`, `[action]`) that a filled
  # document may legitimately still contain in a table or an example, and
  # `[US1]` is ordinary prose in a real tasks.md. These three cannot survive a
  # genuine fill: they are the title, the date, and an instruction addressed to
  # the author. Derived from assets/specify/templates/, not invented.
  #
  # Measured: a plan phase that ran out of turns left plan.md as the untouched
  # template — `# Implementation Plan: [FEATURE]` over three `[REMOVE IF UNUSED]`
  # option blocks — and it verified `ok` at 3,779 bytes with no open markers,
  # because a template is comfortably over the size floor and asks no questions.
  n=$(grep -cE '\[REMOVE IF UNUSED\]|\[FEATURE( NAME)?\]|\[DATE\]' "$1" 2>/dev/null || true)
  printf '%s\n' "${n:-0}"
}

# Unresolved blocking findings in review.md: an UNCHECKED box whose text opens
# with BLOCKER or MAJOR. Same shape as _tasks_blocked and for the same reason —
# the marker must be explicit and at the front, or the count becomes somewhere to
# hide work. A TICKED box is a finding someone has dealt with, and a NOTE has no
# box at all, so neither can gate.
_review_blockers() { # <review.md path>
  local c
  [ -f "$1" ] || { printf '0\n'; return 0; }
  c=$(grep -cE '^[[:space:]]*[-*][[:space:]]*\[[[:space:]]\][[:space:]]*(🛑[[:space:]]*)?(BLOCKER|MAJOR)' \
      "$1" 2>/dev/null) || c=0
  printf '%s\n' "${c:-0}"
}

# Citations of the form path/to/file.ext:123 — the evidence that this phase read
# code rather than paraphrasing the spec back at itself.
#
# This is the only anti-rubber-stamp check in the pipeline, and it is here
# because review is the one phase whose output is entirely PROSE. Every other
# artifact has structure that a phase which did nothing cannot fake: a tasks.md
# needs checkboxes, a plan.md fails on its own template markers. A review can be
# fluent, confident, well-organised and completely unfounded, and nothing about
# its shape would differ. A file:line that resolves to a real file is the
# cheapest thing to require that a phase cannot produce without having looked.
#
# Deliberately not verified to EXIST on disk: a review may legitimately cite a
# path the diff deleted, and resolving each one would make the verifier depend on
# the working tree's current state rather than on the artifact. The requirement
# is that specific locations were named, which is falsifiable here; whether each
# is right is what the human reading the review is for.
# Counts OCCURRENCES, not matching lines: `grep -c` counts lines even alongside
# -o, so a findings block listing three locations on one `where:` line would
# report 1. The number is quoted back to the reader as evidence of coverage, so
# it should be the number of places named.
_review_citations() { # <review.md path>
  local c
  [ -f "$1" ] || { printf '0\n'; return 0; }
  c=$(grep -oE '[A-Za-z0-9_./-]+\.[A-Za-z0-9]+:[0-9]+' "$1" 2>/dev/null | grep -c . ) || c=0
  printf '%s\n' "${c:-0}"
}

# The plan's invariant list, which review is checked against. Both read only an
# `## Invariants` heading at the front of a line, so a plan that predates the
# section — or a project whose own template override omits it — is not judged by
# a rule it was never given.
_plan_has_invariants() { # <plan.md path>
  [ -f "$1" ] && grep -qE '^##[[:space:]]+Invariants' "$1" 2>/dev/null
}
# Every INV-### id the plan defines in its table (a row opening `| INV-`), one
# per line, deduplicated. Ids merely mentioned in prose are not definitions.
_plan_invariant_ids() { # <plan.md path>
  [ -f "$1" ] || return 0
  grep -oE '^\|[[:space:]]*INV-[0-9]+' "$1" 2>/dev/null | grep -oE 'INV-[0-9]+' | sort -u
}
# Plan ids the review never names. An invariant nobody reported on reads as held,
# which is the free-hunting review this list exists to replace.
_review_missing_invariants() { # <plan.md> <review.md>
  local id miss=""
  grep -qE '^##[[:space:]]+Invariants' "$2" 2>/dev/null || { printf 'section\n'; return 0; }
  # IFS is set HERE, never inherited: word-splitting obeys the caller's IFS, and
  # under a tab-only IFS every id arrived as one newline-joined word — which
  # grep -E reads as several alternative patterns, so ONE id present satisfied
  # them all. Measured: the suite's own fixture passed a ledger missing two ids.
  # (Not a heredoc: that needs a temp file, which a sandboxed caller may refuse.)
  local IFS='
'
  for id in $(_plan_invariant_ids "$1"); do
    grep -qE "(^|[^0-9A-Za-z])$id([^0-9]|\$)" "$2" 2>/dev/null || miss="${miss:+$miss }$id"
  done
  printf '%s\n' "$miss"
}

_task_counts() { # prints "<unchecked> <total>"
  local f="$1" unchecked total
  [ -f "$f" ] || { echo "0 0"; return; }
  unchecked=$(grep -cE '^[[:space:]]*[-*][[:space:]]+\[[[:space:]]\]' "$f" 2>/dev/null || true)
  total=$(grep -cE '^[[:space:]]*[-*][[:space:]]+\[[[:space:]xX]\]' "$f" 2>/dev/null || true)
  echo "${unchecked:-0} ${total:-0}"
}

verify_phase() { # verify_phase <phase_id> <feature_dir> <artifact_rel|""> [chunked]
  local phase="$1" fdir="$2" rel="$3" chunked="${4:-false}"
  local path="" markers bytes counts unchecked total

  if [ -z "$rel" ] || [ "$rel" = "null" ]; then
    printf 'unevaluated\tphase declares no artifact; nothing was checked\n'
    return 0
  fi

  # 🛑 "I looked in the wrong place" is NOT "the phase did not write it", so this
  # does not report `%s was not created` and accuse a phase that may have
  # succeeded — it names the directory, which is the fact the reader needs.
  #
  # But the VERDICT here must still stop the pipeline, and this is the one thing
  # that cannot be relaxed: before specify runs there IS no feature directory —
  # /speckit-specify is what creates it — so spec-run passes `/nonexistent` as
  # the sentinel for "not discovered yet" (see the verify_phase call site). A
  # specify phase that exits 0, is fully measured and writes NOTHING therefore
  # lands here on every new feature, and it is a total failure of the phase.
  #
  # Measured, with a runner that exits 0 and writes nothing: reporting
  # `unevaluated` here — which only warns — let specify, plan, tasks AND
  # implement all run to completion against a directory that never existed,
  # implement being a 1200-turn phase. `failed` halts, and the message above
  # still tells the reader it was a path, not the phase's work.
  #
  # So: honest MESSAGE, unchanged verdict. A missing directory means the
  # artifact is not there, whoever is at fault, and that is a stop either way.
  if [ ! -d "$fdir" ]; then
    printf 'failed\tfeature directory does not exist, so %s could not be checked: %s\n' \
      "$rel" "$fdir"
    return 0
  fi

  path="$fdir/$rel"

  if [ ! -f "$path" ]; then
    printf 'failed\t%s was not created\n' "$rel"
    return 0
  fi

  bytes=$(_bytes "$path")
  if [ "$bytes" -lt "$MIN_ARTIFACT_BYTES" ]; then
    printf 'failed\t%s is only %s bytes (min %s) — the phase did not finish writing it\n' \
      "$rel" "$bytes" "$MIN_ARTIFACT_BYTES"
    return 0
  fi

  # Before any per-phase judgement: an artifact that is still (partly) the
  # template was never written, however large it is and whatever phase produced
  # it. Checked here rather than per-branch so tasks.md gets the same guarantee
  # as plan.md.
  local placeholders
  placeholders=$(_template_placeholders "$path")
  if [ "$placeholders" -gt 0 ]; then
    printf 'failed\t%s is still the TEMPLATE — %s unfilled placeholder(s) (%s bytes); the phase did not write it\n' \
      "$rel" "$placeholders" "$bytes"
    return 0
  fi

  case "$phase" in
    specify|clarify|plan)
      markers=$(_clarification_markers "$path")
      # 🛑 An unfilled invariant row is a plan with nothing for review to check
      # against. It is a FAILURE rather than a question: nobody but the plan
      # phase can write it, and the review phase would otherwise free-hunt —
      # four rounds of it on spec 460, each finding defects in the last one's fixes.
      if [ "$phase" = plan ] && grep -q '\[INVARIANT\]' "$path" 2>/dev/null; then
        printf 'failed\t%s still carries the [INVARIANT] placeholder — the Invariants section was not filled, so review has nothing to check against\n' "$rel"
        return 0
      fi
      if [ "$markers" -gt 0 ]; then
        printf 'needs_input\t%s carries %s unresolved [NEEDS CLARIFICATION] marker(s)\n' \
          "$rel" "$markers"
        return 0
      fi
      printf 'ok\t%s written, %s bytes, no open markers\n' "$rel" "$bytes"
      ;;

    tasks)
      counts=$(_task_counts "$path"); unchecked=${counts% *}; total=${counts#* }
      if [ "$total" -eq 0 ]; then
        printf 'failed\t%s contains no task checkboxes — generation produced no work list\n' "$rel"
        return 0
      fi
      printf 'ok\t%s written with %s task(s)\n' "$rel" "$total"
      ;;

    implement)
      counts=$(_task_counts "$path"); unchecked=${counts% *}; total=${counts#* }
      if [ "$total" -eq 0 ]; then
        printf 'failed\t%s has no checkboxes to complete\n' "$rel"
        return 0
      fi
      if [ "$unchecked" -gt 0 ]; then
        # A CHUNKED pass is supposed to leave work behind — it does one group and
        # stops, and the loop in spec-run decides when the list is clear. Gating
        # here would end that loop on its first pass, which is exactly what
        # happened before this branch existed: pass 1 ticked a task, verification
        # called the leftovers `needs_input`, and the run stopped at a gate having
        # done a third of the work. Progress is the loop's business; this only
        # reports what remains.
        if [ "$chunked" = true ]; then
          printf 'ok\tpass done — %s of %s task(s) left for the next pass\n' \
            "$unchecked" "$total"
          return 0
        fi
        # 🛑 A task the spec itself marks BLOCKED is not unfinished work — it is
        # work that cannot be done here: a post-deploy read, a browser pass, a
        # measurement against a real dashboard. Every entry of one roadmap ended
        # at needs_input for this reason (T064, T057, T068–T071), each time
        # requiring a human to open tasks.md and confirm the remainder was all
        # post-deploy. That is a gate with nothing to decide.
        #
        # So: if EVERY remaining task is explicitly marked, the phase is ok and
        # says what is owed. If any unmarked task remains, it still gates — the
        # marked ones are reported alongside so the reader is not left counting.
        local blocked
        blocked=$(_tasks_blocked "$fdir")
        if [ "${blocked:-0}" -gt 0 ] && [ "${blocked:-0}" -eq "$unchecked" ]; then
          printf 'ok\t%s of %s task(s) remain, ALL marked BLOCKED — post-deploy or human-only work, owed not missing\n' \
            "$blocked" "$total"
          return 0
        fi
        if [ "${blocked:-0}" -gt 0 ]; then
          printf 'needs_input\t%s of %s task(s) still unchecked in %s (%s of them marked BLOCKED)\n' \
            "$unchecked" "$total" "$rel" "$blocked"
          return 0
        fi
        printf 'needs_input\t%s of %s task(s) still unchecked in %s\n' \
          "$unchecked" "$total" "$rel"
        return 0
      fi
      printf 'ok\tall %s task(s) checked off\n' "$total"
      ;;

    review)
      # Citations FIRST, before the findings count, because the order encodes
      # which failure is worse. A review with no locations has not established
      # that it read anything, so its verdict — including a clean one — carries no
      # weight, and "no blocking findings" from a phase that cannot show it looked
      # is the single most expensive thing this file could wave through. Checking
      # the findings first would let exactly that report as `ok`.
      local cites blockers
      cites=$(_review_citations "$path")
      if [ "${cites:-0}" -eq 0 ]; then
        printf 'failed\t%s cites no path:line anywhere (%s bytes) — nothing shows the code was read, so its verdict cannot be relied on\n' \
          "$rel" "$bytes"
        return 0
      fi
      # The ledger is checked BEFORE the findings count for the same reason the
      # citations are: a review that skipped an invariant has not established it
      # held, so a clean verdict from it must not advance the run.
      if _plan_has_invariants "$fdir/plan.md"; then
        local missing
        missing=$(_review_missing_invariants "$fdir/plan.md" "$path")
        if [ "$missing" = section ]; then
          printf 'failed\t%s has no ## Invariants section, but plan.md defines one — review must record every invariant held / violated / not checked\n' "$rel"
          return 0
        fi
        if [ -n "$missing" ]; then
          printf 'failed\t%s never reports on %s from plan.md — an invariant nobody checked reads as held\n' "$rel" "$missing"
          return 0
        fi
      fi
      blockers=$(_review_blockers "$path")
      if [ "${blockers:-0}" -gt 0 ]; then
        printf 'needs_input\t%s records %s unresolved BLOCKER/MAJOR finding(s) over %s citation(s) — read them before merging\n' \
          "$rel" "$blockers" "$cites"
        return 0
      fi
      printf 'ok\t%s written, %s bytes, %s citation(s), no blocking findings\n' \
        "$rel" "$bytes" "$cites"
      ;;

    *)
      printf 'ok\t%s present, %s bytes (no phase-specific rule)\n' "$rel" "$bytes"
      ;;
  esac
  return 0
}

# ------------------------------------------------------------ scope check -----
# A non-implement phase has no business editing source. Rather than bet on a
# path-scoped tool deny, the escape is DETECTED: whatever the phase touched is
# compared against its declared scope once the process has exited. Paired with
# the Bash deny list (no push, no merge, no deploy), a stray write cannot reach
# anything irreversible — it is reported, and the run stops.
#
# The comparison is against the tree AS IT WAS WHEN THE PHASE STARTED, never
# against a clean tree. The working tree is the user's: a dirty file that was
# already there is not this phase's doing, and reporting it as a violation is
# both wrong and the kind of wrong that trains people to pass --gate none.
# Measured on the first real run: comparing against clean attributed 14
# freshly-bootstrapped skill files and the caller's own log to the phase, and
# failed a specify that had in fact done everything right.

_out_of_scope_dirty() { # <root> <prefix...>  -> prints out-of-scope dirty paths
  local root="$1"; shift
  local -a prefixes=("$@")
  local line p path in_scope

  # -uall so an untracked new file counts; a phase that writes source outside
  # its scope usually creates rather than modifies.
  git -C "$root" status --porcelain -uall 2>/dev/null | while IFS= read -r line; do
    [ -n "$line" ] || continue
    path=${line:3}
    # rename/copy entries read "old -> new"; judge the destination
    case "$path" in *" -> "*) path=${path##* -> };; esac
    path=${path%\"}; path=${path#\"}
    in_scope=0
    for p in "${prefixes[@]}"; do
      case "$path" in "$p"*) in_scope=1; break;; esac
    done
    [ "$in_scope" -eq 0 ] && printf '%s\n' "$path"
  done
  return 0
}

# Snapshot the out-of-scope dirty paths and their contents, so that a file which
# was ALREADY dirty and is then changed again is still attributable. The
# candidate set is only the out-of-scope dirty paths, so hashing them is cheap.
scope_snapshot() { # scope_snapshot <root> <outfile> <prefix...>
  local root="$1" out="$2"; shift 2
  : > "$out"
  local path
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    printf '%s\t%s\n' "$(file_sha "$root/$path")" "$path" >> "$out"
  done < <(_out_of_scope_dirty "$root" "$@")
  return 0
}

# Paths that are newly out-of-scope-dirty, or whose contents changed, since the
# snapshot. A path present in the snapshot and unchanged is somebody else's.
# _phase_transcript <session_id> — the phase's own Claude Code transcript, if it
# is on disk. A custom runner may keep transcripts elsewhere, or none; callers
# treat "not found" as "no evidence either way".
_phase_transcript() {
  local base="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects" f
  [ -n "${1:-}" ] || return 1
  for f in "$base"/*/"$1".jsonl; do
    [ -f "$f" ] && { printf '%s\n' "$f"; return 0; }
  done
  return 1
}

# scope_attribute <transcript> <root> — reads out-of-scope paths on stdin and
# prints each as "own<TAB>path" or "foreign<TAB>path" (#16).
#
# The scope check compares the tree before and after a phase, so a change made
# by ANYONE while the phase ran counted against it. Measured: a clean review
# (0 findings) was failed for Dockerfile and docs/decisions.md, both edited by
# the supervising session mid-phase, and the entry had to be reviewed again.
#
# A path is the phase's own if its transcript shows a way it could have
# written it: a Write/Edit/MultiEdit/NotebookEdit naming it, or a Bash command
# naming it. When the phase did anything this cannot see through (a broad git
# command, a package install, a formatter, an in-place edit, a subagent), EVERY
# path is its own. Precision is given up whenever attribution would be a guess,
# because a false "foreign" lets a real scope breach through.
scope_attribute() {
  local tx="$1" root="$2" calls path base
  calls=$(jq -r 'select(.type == "assistant") | .message.content[]? | select(.type == "tool_use")
           | if (.name | test("^(Write|Edit|MultiEdit|NotebookEdit)$")) then
               "W\t" + (.input.file_path // .input.notebook_path // "")
             elif .name == "Bash" then "B\t" + ((.input.command // "") | gsub("\n"; " "))
             elif (.name | test("^(Task|Agent)$")) then "X\tsubagent"
             else empty end' "$tx" 2>/dev/null) || calls=""
  if printf '%s\n' "$calls" | grep -qE '^X	' || \
     printf '%s\n' "$calls" | grep '^B	' | grep -qE \
       'git[[:space:]]+(add|commit|checkout|switch|reset|stash|merge|rebase|pull|cherry-pick|restore|apply|am|mv|rm)([[:space:]]|$)|(^|[[:space:];&|(])(npm|pnpm|yarn|bun|npx|pip3?|uv|poetry|cargo|go|bundle|composer|make|prettier|eslint|black|ruff|gofmt)([[:space:]]|$)|sed[[:space:]]+(-[a-zA-Z]*i|--in-place)|perl[[:space:]]+-[a-zA-Z]*i|(^|[[:space:];&|(])(mv|cp|rsync|tee|touch|patch|tar|unzip|find)([[:space:]]|$)'; then
    while IFS= read -r path; do [ -n "$path" ] && printf 'own\t%s\n' "$path"; done
    return 0
  fi
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    base=$(basename "$path")
    if printf '%s\n' "$calls" | awk -F'\t' -v full="$root/$path" -v rel="$path" -v b="$base" '
         ($1 == "W" && ($2 == full || $2 == rel || substr($2, length($2) - length(rel)) == "/" rel)) ||
         ($1 == "B" && index($2, b) > 0) { found = 1 }
         END { exit !found }'; then
      printf 'own\t%s\n' "$path"
    else
      printf 'foreign\t%s\n' "$path"
    fi
  done
}

scope_violations_since() { # scope_violations_since <root> <snapshot> <prefix...>
  local root="$1" snap="$2"; shift 2
  local path before after
  {
    while IFS= read -r path; do
      [ -n "$path" ] || continue
      after=$(file_sha "$root/$path")
      before=$(awk -F'\t' -v p="$path" '$2==p {print $1; exit}' "$snap" 2>/dev/null)
      if [ -z "$before" ] || [ "$before" != "$after" ]; then
        printf '%s\n' "$path"
      fi
    done < <(_out_of_scope_dirty "$root" "$@")

    # A path the phase DELETED leaves the dirty list entirely if it was already
    # untracked, so check the snapshot's own paths for disappearance.
    while IFS=$'\t' read -r before path; do
      [ -n "$path" ] || continue
      after=$(file_sha "$root/$path")
      [ "$after" = "$before" ] || printf '%s\n' "$path"
    done < "$snap"
  } | sort -u
  return 0
}
