# Vendored spec-kit assets — provenance

Everything under this directory is **vendored**, not authored here, so a fresh
repository needs one `spec-bootstrap` and no separate spec-kit installation.

| | |
|---|---|
| Upstream | [github/spec-kit](https://github.com/github/spec-kit) |
| Pinned version | **v1.5.0** (2026-12-09), recorded as `metadata.speckit_version` |
| Integration | `claude` |
| Extensions | `git`, `agent-context` |
| Produced by | `specify init --here --integration claude` then `specify extension add git` and `specify extension add agent-context`, at that tag |
| Vendored | 2026-12-14 |

**Not everything here is upstream's.** Two skills are written here, and five
upstream files carry local changes (listed under *Local patches* below). A
refresh that copies a new render over this directory loses all of them.

| Skill | Origin |
|---|---|
| `speckit-review`, `speckit-remediate` | **written here**; upstream has no equivalent |
| `speckit-plan`, `speckit-tasks`, `speckit-implement` | upstream, **plus local rules** (anti-swirl, live-verification phase, PR recording) |
| every other `speckit-*` | upstream, unchanged |

## Why those two extensions

Post-0.7.x spec-kit moved both capabilities out of core into opt-in extensions,
and this pipeline needs them:

- **`git`** creates a feature branch per spec via the mandatory `before_specify`
  hook. Without it, `specify` creates a directory and leaves you on the branch
  you were already on — and `spec-roadmap`'s merge gate has nothing to gate,
  because each entry is meant to become its own pull request.
- **`agent-context`** maintains the agent context file (`CLAUDE.md` here) with
  the plan pointer. Without it nothing writes that file, which is *also* fine —
  the write-scope derivation returns an empty list and no phase is flagged. The
  extension is vendored because a maintained CLAUDE.md is worth having, not
  because the pipeline breaks without it.

Together they reproduce the behaviour set 0.7.x had in core, on current upstream.

## What is here

| Path | What it is |
|---|---|
| `claude-skills/speckit-*` | the 17 skills: upstream's 15 (the phase skills, the five `git-*`, and `agent-context-update`) and the two written here |
| `specify/scripts/bash/` | `create-new-feature.sh`, `check-prerequisites.sh`, `setup-plan.sh`, `setup-tasks.sh`, `resolve-template.sh`, `common.sh`, and `markdown_sections.py` (1.x, used by template section resolution) |
| `specify/templates/` | spec, plan, tasks, checklist and constitution templates, **pristine upstream** |
| `specify/extensions/` | `git` and `agent-context`, with their hook commands and scripts |
| `specify/extensions.yml` | hook registrations, as the extensions installed them |
| `specify/workflows/`, `integrations/` | 0.16.x additions, copied as-is |

## What is deliberately NOT here

- **`memory/constitution.md`.** A constitution is the project's own assertion
  about how it works. `spec-bootstrap` seeds it from
  `templates/constitution-template.md` only when absent, never overwrites it, and
  says out loud that a freshly-seeded one is a **template** — an unfilled
  constitution is not a neutral default, it is placeholder text shaping every
  artifact the pipeline produces.
- **`feature.json`.** A pointer to whichever feature the source project had open.

## Upgrade history, and the two lessons from it

**0.7.3 → 0.16.5 (2026-08-21).** The earlier pin was a 0.7.3-era scaffold copied
out of an existing project, which brought two problems that are worth recording
because both are easy to repeat.

**It carried that project's customisations.** `plan-template.md` had five concrete
Constitution Check gates written into it — one project's architecture principles,
naming an internal service, hardcoded into the template every other project would
inherit. Templates here are now pristine upstream: gates belong in a project's own
`memory/constitution.md`, and `.specify/templates/overrides/` exists for anyone who
wants them at template level. (A `Testing Strategy` section that the old scaffold
added to `spec-template.md` is also gone. It was generic and useful; add it back as
an override if you want it.)

**The bundle did not satisfy its own preflight, and nothing checked.** The vendored
`extensions.yml` hooked `speckit.agent-context.update` while that skill had not been
copied, so `spec-bootstrap` produced a project that failed `spec-run`'s skill check
immediately — and the remedy it printed was to run `spec-bootstrap` again, which
could not help. The suite now bootstraps a fresh repository and requires it to pass
preflight, and separately asserts that every command `extensions.yml` hooks has a
vendored skill.

**0.16.5 → 1.5.0 (2026-12-14).** Done as a three-way merge rather than a copy:
render both tags fresh, then `git merge-file <ours> <0.16.5 render> <1.5.0 render>`
for every file we patch. All but one merged cleanly; `common.sh` conflicted
where upstream rewrote the line our `mktemp` patch sits on. What it brought:

- the branch script can no longer hang on a git credential prompt
  (`GIT_TERMINAL_PROMPT=0`), which in a phase has nobody to answer it;
- `setup-plan.sh` refuses an empty plan template instead of writing an empty
  `plan.md`, and fills `[DATE]`;
- branch-name generation fixed for macOS `sed`; an unreadable `extensions.yml`
  is reported, not silently skipped (skipping it also skipped the branch hook);
- stricter analyze, converge and tasks skills.

It also **retired `speckit-taskstoissues`**, which upstream removed from core
in 1.3.0. Nothing in the pipeline invokes it. `spec-upgrade` lists it as retired
and leaves an existing project's copy in place unless asked to `--prune`. The
registry gained the `agent-context` entry that the 0.16.5 copy was missing.

## Local patches

Apart from the two skills written here, the vendored files are upstream's with
the deliberate changes below. Re-apply them after any refresh, by three-way merge
(see the 1.5.0 entry above); `tests/run.sh` fails until you do.

- **Every `mktemp` is rooted in `$TMPDIR`** (#20): `mktemp "${TMPDIR:-/tmp}/speckit.XXXXXX"`
  rather than a bare `mktemp`, in `scripts/bash/common.sh` (two places),
  `scripts/bash/setup-plan.sh` (new in 1.x) and
  `extensions/agent-context/scripts/bash/update-agent-context.sh`. Upstream adds
  new calls, so after a refresh grep the bash scripts for any bare `mktemp`. On macOS, bare
  `mktemp` ignores `TMPDIR` and writes under `/var/folders/…/T`, which Claude
  Code's sandbox denies. `setup-plan.sh` then failed inside the plan phase with
  "mkstemp failed … Operation not permitted", and some plan phases stopped at
  `needs_input`, stopping the roadmap. Claude Code points `TMPDIR` at a
  sandbox-writable directory, so rooting the call there is enough.
  `spec-upgrade` delivers the patch to existing projects: it compares every
  scaffold file, not only the version number.
- **The anti-swirl rules** (0.6.0): an `## Invariants — what must never happen`
  section and `### Blast-radius decisions` in `templates/plan-template.md`;
  invariant-probe and guards tasks in `templates/tasks-template.md`; a
  one-feature-per-spec note in `templates/spec-template.md`; and matching rules
  in the `speckit-plan`, `speckit-tasks` and `speckit-implement` skills. Measured
  on one real feature (spec 460): four review rounds, each finding BLOCKER/MAJOR
  defects inside the previous round's fixes, because no round had a list to check
  against. `lib/verify.sh` reads the plan section, so a refresh that drops it
  silently turns the review ledger check off — the suite's "anti-swirl rules"
  block pins every piece.
- **Later skill rules**, in `speckit-tasks` and `speckit-implement`: human-owned
  verification tasks and the final live-verification phase (tasks), and opening
  a draft PR at the first commit and recording every PR in
  `pull-requests.txt` (implement). The CI waiter and merge gate read that file.

## Refreshing again

```bash
cd "$(mktemp -d)" && git init -q -b main
uvx --native-tls --from git+https://github.com/github/spec-kit.git@vX.Y.Z \
  specify init --here --force --non-interactive --integration claude
uvx --native-tls --from git+https://github.com/github/spec-kit.git@vX.Y.Z specify extension add git
uvx --native-tls --from git+https://github.com/github/spec-kit.git@vX.Y.Z specify extension add agent-context
# Render the CURRENT pin the same way in a second directory. Then:
#  - copy .claude/skills/* -> assets/claude-skills/, keeping speckit-review and
#    speckit-remediate
#  - copy .specify/{scripts,templates,extensions,extensions.yml,workflows,
#    integrations,init-options.json,memory/.constitution-template.json}
#    -> assets/specify/   (never memory/constitution.md, feature.json,
#    integration.json or .gitignore)
#  - for each locally patched file:
#      git merge-file <our copy> <old-pin render> <new render>
```

Then update `metadata.speckit_version`, run `./tests/run.sh`, and **do a live
`specify` run** — the templates and scripts are what the phases actually execute,
so a green suite is necessary and not sufficient. Check in particular that the
`before_specify` hook still creates a branch and that `.specify/feature.json` is
still where feature discovery reads it; those two contracts are what the engine
and the roadmap rest on.
