# speckit-pipeline

Run the [spec-kit](https://github.com/github/spec-kit) phases as **separate
`claude -p` processes** — one model, effort level, tool allowance and turn
ceiling per phase — instead of one long conversation that does all of them.

```
specify  →  [clarify]  →  plan  →  tasks  →  [analyze]  →  [remediate]  →  [converge]  →  implement  →  review
 opus         opus         opus    sonnet      opus            opus            opus          sonnet       opus
 high         high         high    medium      high            high            high          medium       xhigh
```
Bracketed phases are opt-in (`--with clarify`). Every value there is data, not
code — see [Phases](#phases).

## Why processes rather than one session

Running the whole pipeline in one context has four problems that only a
per-process boundary fixes:

- **One model for four different jobs.** Writing a specification and ticking off
  47 mechanical tasks do not want the same model or the same reasoning effort.
  `--model` and `--effort` are per-process flags; there is no way to change them
  mid-conversation.
- **You keep paying for the transcript.** Every tool call, file dump and test
  run from the specify phase is still in the window during implementation. Here
  each phase's transcript dies with its process. The handoff is the files on
  disk, which is what spec-kit already writes.
- **No ceiling.** `--max-turns` bounds a phase by arithmetic — set on every
  phase, always. (`--max-budget-usd` is available and ships unset; see Phases.)
  Inside a session, a phase that goes wrong is bounded by you noticing.
- **"Please stop before implementing" is not a control.** Told exactly that in
  prose, an orchestrator agent once ran the full pipeline, merged two pull
  requests and deployed them. `--disallowed-tools` is enforced by the harness:
  for every phase but implementation, pushing and merging are simply not tools
  the process has.

What you give up is conversation. A headless phase cannot ask you anything — so
when a phase needs a human, the pipeline stops and hands you the session id to
pick that phase back up interactively. See [Gates](#gates).

## Install

### Step 0 — prerequisites

```bash
jq --version        # required
git --version       # required
bash --version      # 3.2 is the floor (that is what macOS ships)
claude --version    # or your wrapper — see "Using a different runner" below
```

`spec-run` checks all of these before the first phase is billed for anything, and
names whichever one is missing rather than failing later and vaguely.

**On Windows, the shell is Git Bash** (msys) and `jq` is the piece that is not
already there:

```bash
winget install jqlang.jq
```

⚠️ **Then restart the shell.** winget installs the binary behind a `Links` shim
directory that is not on Git Bash's `PATH` in an already-open session, so
`spec-run` goes on reporting `jq` missing until you open a new shell — or add the
package directory to `PATH` yourself. Everything else in the pipeline runs under
Git Bash once `jq` resolves.

`pkill` and `pgrep` are the other msys gap, and they are not yours to install:
nothing here calls them directly any more (see [`spec-reap`](#reaping-the-log-watchers)).

### Step 1 — get the tool

**Either** clone it:

```bash
git clone git@github.com:rv-jclark/speckit-pipeline.git ~/code/speckit-pipeline
~/code/speckit-pipeline/install.sh
spec-run --version   # the plugin version and the spec-kit version it vendors
spec-run --list      # the six phases and their models
```

`install.sh` links every command in `bin/` (`spec-run`, `spec-roadmap`,
`spec-status`, `spec-bootstrap`, `spec-upgrade`, `spec-reap`, `spec-dashboard`)
into the first writable directory among `~/.local/bin`, `/opt/homebrew/bin` and
`/usr/local/bin`. It never uses sudo. It checks the prerequisites, runs the
installed `spec-run` to prove the link works, and prints the `export PATH=…`
line if that directory is not on your `PATH`.

- They are links, so `git pull` upgrades them.
- Re-running is safe: it never overwrites a file it did not make.
- `--bin-dir DIR` installs somewhere else.
- `--uninstall` removes only its own links.

**Or** install it as a Claude Code plugin, for `/spec-run`, `/spec-roadmap`,
`/spec-status` and `/spec-upgrade` in a session:

```bash
claude plugin marketplace add rv-jclark/speckit-pipeline
claude plugin install speckit-pipeline@speckit-pipeline --scope user
claude plugin list        # confirm the scope you got
```

⚠️ **Mind the scope — the two install paths default differently.** Measured
2026-08-21: `/plugin install` **inside a session** installed at `project` scope,
bound to the directory that session started in, so the slash commands worked in
that one repository and nowhere else. The CLI defaults to `user`. `--scope` takes
`user`, `project` or `local`; switch with
`claude plugin uninstall … --scope project` after installing at user scope.

A project-scoped install also writes `enabledPlugins` into that repository's
`.claude/settings.json` — a tracked file in most projects, so worth knowing before
it appears in a diff. Uninstalling leaves `"enabledPlugins": {}` behind rather
than removing the key.

⚠️ **The plugin is a SEPARATE COPY**, cloned into `~/.claude/plugins/cache/…` at a
pinned commit. Editing your clone changes nothing until `/plugin update`. If you
want the tools to track your edits — including `lib/phases.json` — use the
clone-and-symlink path; the plugin only adds the in-session slash commands.

⚠️ **This repository is private.** The marketplace install resolves over git, so
it works for anyone with read access and fails for everyone else. To share it,
make the repository public or add the person as a collaborator. There is no third
option, and "it worked on my machine" here means "I am the owner".

### Step 2 — prepare each project (once per repo)

**You do not need to install spec-kit separately.** This tool vendors it: the
spec-kit skills and the `.specify` scaffold ship inside
`plugins/speckit-pipeline/assets/`. There is no `uvx specify init`, no separate
package, and no network access needed.

But installing the tool does not prepare a *project*. Run this once in each repo
you want to use it in:

```bash
cd ~/code/my-project
spec-bootstrap                    # or: ~/code/speckit-pipeline/bin/spec-bootstrap .
```

That copies in, without overwriting anything you have authored:

| Path | What it is |
|---|---|
| `.claude/skills/speckit-*` | the 14 spec-kit skills the phases invoke |
| `.specify/scripts/`, `templates/`, `extensions/`, `workflows/` | the scaffold those skills execute |
| `.specify/memory/constitution.md` | seeded from the template **only if absent** |
| `specs/` | where features land |

It is idempotent — run it again any time; a second run reports `0 installed`. If a
vendored file already exists and differs, it says so and **leaves yours alone**
unless you pass `--force`. A difference is not necessarily wrong: you may have
customised a template deliberately.

`--force` works **per file**: it only ever writes paths the bundle ships, so
anything else living under `.specify/` or `.claude/skills/` stays where it is.
That distinction was once a real defect — `--force` took whole directories and
`rm -rf`'d them before recopying, which deleted the
`.specify/templates/overrides/` files `spec-upgrade` had just written to protect
a project's customised templates, plus project-side extension scripts from an
older scaffold. `.specify/memory/`, `.specify/feature.json`,
`.specify/integration.json` and `.specify/templates/overrides/` are never
written at all.

#### If your project formats files on commit

A formatter that rewrites the vendored scaffold makes drift **permanent**.
`spec-upgrade` compares bytes (`cmp -s`), which is the honest comparison and the
one that cannot be argued out of a real difference — and the cost is that a
`prettier --write` over `*.{md,json,yml,yaml}` is indistinguishable from you
customising the files. Measured on a real project: lint-staged reformatted 30 of
the 35 scaffold files immediately after a clean upgrade, so every later
`spec-upgrade --check` reported `30 file(s) differ`, and the next `spec-upgrade`
would have counted the templates as customised (2 commits each) and filed pure
formatting noise into `overrides/` as if it were intent.

So exclude the scaffold from the formatter:

```
# .prettierignore
.specify
.claude/skills/speckit-*
```

`spec-bootstrap` detects a prettier or lint-staged config and prints this, once,
when the ignore is not already in place. It does not write the file: your
formatter config is yours, the same way it will not create a `.gitignore` that is
not there.

### Step 3 — write your constitution

`spec-bootstrap` says this out loud when it seeds one, and it is worth repeating:
a freshly-seeded `.specify/memory/constitution.md` is a **template**, not a
neutral default. Every phase reads it, so placeholder text shapes every artifact
the pipeline produces. Fill it in, or generate it:

```bash
claude "/speckit-constitution"
```

### Step 4 — first run

```bash
spec-run "add a CSV export to the metrics page"
```

You should see the specify phase start on opus, a feature branch appear, and
`specs/NNN-slug/spec.md` written. If specify verifies clean, plan follows on
opus, then tasks and implement on sonnet.

## Using a different runner (e.g. `claude-edits`)

If your organisation blocks permission bypass and you drive Claude through a
wrapper that answers the prompts, point the engine at it. Three ways, in
increasing order of how long the setting survives:

**One run** — a flag:

```bash
spec-run --claude-bin claude-edits "add a CSV export"
```

**Every run** — an environment variable, so put it in `~/.zshrc`:

```bash
export SPEC_RUN_CLAUDE_BIN=claude-edits
```

This is the one to use in plugin mode. The `/spec-run` command shells out to the
engine, which inherits your shell environment, so it applies to both the CLI and
the slash command.

> 🛑 **A wrapper that needs a terminal cannot be used for a backgrounded run,
> and this section used to recommend exactly that.** `claude-edits` and wrappers
> like it drive Claude through `pexpect` and call `child.interact()`, which does
> a `tcgetattr` on stdin. With no controlling terminal that raises
> `termios.error: (19, 'Operation not supported by device')` and the phase dies
> at once. So the export above works when you run `spec-run` yourself in a
> terminal, and fails for anything launched under `nohup`, from a scheduler, or
> by an agent on your behalf — while looking like a spec-run bug, because the
> only visible symptom is `exited non-zero on --help` followed by an immediate
> phase failure.
>
> Measured 2026-08-21: four consecutive launches lost this way. If you want the
> wrapper as your default, scope it to interactive shells —
>
> ```bash
> [[ -o interactive ]] && export SPEC_RUN_CLAUDE_BIN=claude-edits
> ```
>
> — or pass `--claude-bin` per run, and let a background run use plain `claude`.

**Committed with your tuning** — `claude_bin` in `phases.json`, alongside the
per-phase models:

```json
{ "defaults": { "claude_bin": "claude-edits", "permission_mode": "acceptEdits" } }
```

🛑 **In plugin mode, do not edit the bundled `phases.json` in place.** It lives
under `~/.claude/plugins/cache/…`, and a plugin update replaces that directory —
your tuning is a customisation with a deletion date. Keep your own copy and point
at it:

```bash
cp ~/.claude/plugins/cache/*/speckit-pipeline/*/lib/phases.json ~/.config/spec-run/phases.json
export SPEC_RUN_CONFIG=~/.config/spec-run/phases.json     # in ~/.zshrc
```

`--config <file>` beats `SPEC_RUN_CONFIG` for a one-off. A `SPEC_RUN_CONFIG` that
does not exist is a hard error naming the file — it does **not** fall back to the
bundled default, because that would silently run every phase on the model you
thought you had changed.

Whatever you name is checked for existence and runnability before the first phase
is billed. The check looks for **the runner you configured**, not for `claude` —
which was a real defect: `preflight()` once hardcoded `command -v claude` and so
blocked anyone whose only runner was a wrapper, exactly the case this option
exists to serve.

## Day-to-day usage

```bash
# start a feature (runs specify → plan → tasks → implement)
spec-run "add a CSV export to the metrics page"

# scope only — spec and plan, no code. The stop is structural, not a request.
spec-run --stop-after plan "rework the auth flow"

# ask me the ambiguous questions first
spec-run --with clarify "rework the auth flow"

# pick up where it stopped; phases already verified ok are skipped, so this is
# cheap and safe to repeat
spec-run --resume

# re-run one phase after editing its input
spec-run --only plan --force

# see the invocation without spending anything
spec-run --dry-run --only implement

# bigger than one spec? see Roadmaps below
spec-roadmap plan "the larger goal"
spec-roadmap run

# what has run, on what, for how much
spec-run --list                  # the configured phases
spec-status                      # inside Claude Code: /spec-status
cat specs/*/.pipeline/cost.log  # per-attempt cost, turns, duration, token split
```

Per-run overrides, when a phase deserves a different model than the config says:

```bash
spec-run --model plan=sonnet --effort tasks=low --mcp implement=inherit --budget 25 "..."
```

### When it stops

It stops for one of three reasons, and says which:

| It printed | What happened | What to do |
|---|---|---|
| `needs_input` | the artifact exists but records an open question | answer it, then `spec-run --resume` |
| `failed` | the artifact is absent, thin, or the phase did not complete | read the reason; fix the cause before retrying |
| `gate:` | a configured pause (`clarify`, or `--stop-after`) | review the artifact, then `spec-run --resume` |
| `limited` | the Claude usage limit cut the phase off; the work is not at fault | wait for the reset time it prints, then `spec-run --resume` (or `spec-roadmap run`) |

A usage-limit stop exits 2, like a gate, not 1. A roadmap keeps the entry
`in_progress`, so `spec-roadmap run` picks it up after the reset. It used to be
recorded as `failed`, which stopped the roadmap and marked the entry blocked.

In the first two cases it prints the phase's own account and two commands:

```
claude --resume 6f2c…     # pick that phase's thread back up, in conversation
spec-run --resume         # carry on
```

Resuming the phase's own session is usually what you want — your answers land in
the context that asked the question, with its full history. The engine cannot ask
you anything mid-run (see below), so this is the channel.

### Where everything is written

```
specs/NNN-my-feature/
├── spec.md, plan.md, tasks.md      the artifacts, written by the skills
├── research.md, data-model.md …    plan's supporting output
└── .pipeline/
    ├── state.json                  per-phase status, model, cost, tokens, session ids,
    │                               and the roadmap entry that owns it, if any
    ├── cost.log                    one tab-separated line per attempt
    ├── review.md                   review's findings, with path:line citations
    └── <phase>.result.json         that phase's stdout, stderr and exit code
```

`.pipeline/` is run state, not source. To keep it out of git:

```bash
echo 'specs/*/.pipeline/' >> .gitignore
```

## The dashboard — every pipeline, in every project

`spec-status` reports on one feature in one repo. `spec-dashboard` reports on all
of them at once. It serves a page on loopback that refreshes every five seconds
and groups pipelines and roadmaps by project.

With nothing installed, run it straight from the clone:

```bash
~/code/speckit-pipeline/dashboard.sh      # serves ~/code and opens the browser
```

Once `install.sh` has put it on your `PATH`:

```bash
spec-dashboard --open                     # http://127.0.0.1:8788, reading ~/code
spec-dashboard --root ~/code --root ~/work
spec-dashboard --json                     # the same data once, for scripting
```

`spec-dashboard --open` is safe to type any time. If a dashboard is already
running on that port, it opens the page and exits instead of failing on the
port. `dashboard.sh` behaves the same way and passes any option through, for
example `./dashboard.sh --root ~/work`.

It reads every repository up to two levels under each root, plus every
worktree those repositories have, wherever it is on disk. A worktree's pipelines
are grouped under the main checkout's project. Set `SPEC_DASHBOARD_ROOTS`
(colon-separated) to change the default roots.

**Completed work is hidden by default.** A pipeline is complete when implement
passed **and** no task in `tasks.md` is still open. An implement pass records
`ok` even when it leaves tasks for the next pass, so the status alone would
overcount. Open tasks marked `🛑 BLOCKED` are owed to a human and do not count,
the same rule `spec-run` uses. A roadmap is complete when every entry in its
roadmap file is `done`. The **Show completed** tick brings everything back, and
the filter box matches project, feature, branch and roadmap.

**A roadmap entry that is `done` makes its pipeline complete,** whatever the
pipeline last recorded. A `done` entry has landed on the base branch. Review
findings are often fixed and merged by hand without review being run again,
which leaves the pipeline's own record ending at `review: needs input` after
the work has shipped. The row's note keeps that last recorded state.

**Projects are listed alphabetically,** so the one you're watching stays in
place. Within a project, running work comes first, then whatever needs you. A
roadmap's current pipeline sits directly under the roadmap's card. Click a
project's name, or pick it from the header, to show only that project. The
choice is kept in the URL (`#project=docket`), so it survives a refresh and can
be bookmarked.

**Each pipeline records the roadmap entry that owns it.** `spec-roadmap` passes
the roadmap and entry to `spec-run`, which writes them into `state.json` as
`"roadmap": {"slug": …, "entry": …}` when it creates the pipeline. The roadmap's
own state names an entry's feature only after `spec-run` returns, so without
this an entry's first run had no link to its roadmap until it finished. Runs
from before this field are linked by inference instead: the first pipeline
created in the roadmap's checkout after the entry started.

| Status | Meaning |
|---|---|
| `running` | a phase is `running` and its `spec-run` process is alive |
| `crashed` | a phase is `running` but its runner is gone: killed, rebooted, OOM |
| `needs input` | the latest phase stopped to ask a question |
| `failed` / `interrupted` | the latest phase failed, or exited without an outcome |
| `paused` | nothing is wrong, but it stopped short: a gate, `--stop-after`, or tasks left open |
| `unknown` | the server cannot read the process table (a sandbox), so running and crashed look the same |
| `complete` | see above |

Rows have copy buttons:

- **Copy restart**, on unfinished pipelines, copies
  `cd <repo> && spec-run --resume --feature-dir specs/…`. If the pipeline is a
  roadmap's current entry, it copies `spec-roadmap run <slug>` instead, so the
  roadmap's merge gate still runs.
- **The session button**, on every row, shows the start of the latest phase's
  session ID and copies `cd <dir> && claude --resume <id>`. The directory comes
  from the session's own transcript, because `claude --resume` only finds a
  session from the directory it ran in. If Claude Code has pruned the
  transcript, the ID is struck through and nothing is copied.
- **Copy prompt** copies a prompt for Claude Code. It explains why the run
  stopped, asks Claude to find and fix the cause, resume the run, and watch it
  to the end.
- **Copy run** and **Copy show** on a roadmap copy `spec-roadmap run` and
  `spec-roadmap show`. A running roadmap offers only **show**, because a second
  `run` would start a second runner on it.

It is **read-only**. Unlike `spec-status`, it never rewrites a crashed `running`
phase to `interrupted`. The next `spec-run` or `spec-status` in that repository
does that. It binds `127.0.0.1` only and rejects requests whose `Host` header is
not that address. Without the check, any web page could use DNS rebinding to
read your repository paths and spec descriptions. It needs `python3`, which
comes with the Xcode command line tools.

## Upgrading a project's spec-kit

Upstream has no project-upgrade command. `specify self` upgrades the CLI, not a
project; the only way to refresh a scaffold is `specify init --here --force`,
which overwrites — no diff, no backup, and no notion of what you customised.

```bash
spec-upgrade --scan ~/code          # which projects are on what (read-only)
spec-upgrade --check                # is THIS project current? exit 2 if not
spec-upgrade --dry-run              # the exact plan, nothing touched
spec-upgrade                        # do it
```

### The distinction the whole tool rests on

"Differs from what we vendor" answers two different questions at once, and
conflating them breaks the upgrade in the quietest possible way. A template can
differ because **you edited it** or because **upstream changed it**. Preserving
everything that differs pins the project on its old templates forever — the
opposite of upgrading. Replacing everything that differs silently discards your
work.

git answers it exactly, offline: a scaffold file imported once and never touched
has **one commit**. Measured on two real projects — one unmodified (every template
1 commit) and one customised (`plan-template` 3, `spec-template` 2,
`tasks-template` 1, which is precisely which ones had been edited).

So an edited template is copied to `.specify/templates/overrides/` before the
pristine upstream file lands. Overrides are **Priority 1** in spec-kit's own
template resolution, so your version keeps winning while everything else
upgrades. A file it cannot classify — untracked, or no git — is treated as
customised, because keeping something somebody may have written beats replacing
it.

### What it will not do

- **Touch `.specify/memory/constitution.md`, `.specify/feature.json`, or `specs/`.**
  Your assertions and your state, not scaffold.
- **Run over uncommitted changes** in the paths it would rewrite. git is the undo
  here — `git diff` is the review, `git checkout` is the revert — and neither
  works on top of existing edits.
- **Delete anything it did not install.** Files the new version retired are
  reported and left; `--prune` removes them. A pre-skills command install is
  called out as superseded and left for you.
- **Revoke your extensions.** Extensions the project has that the bundle lacks
  stay.
- **Treat an unanswerable prompt as a "no".** Without `--yes`, the confirmation
  needs a terminal, and a host with no controlling terminal — CI, a Claude Code
  `Bash` call, Git Bash driven by an agent — cannot supply one. That used to fail
  the `read`, leave the reply empty, print `nothing changed` and exit 1: from a
  caller, indistinguishable from a refusal chosen for a reason, and identical to
  what a refused dirty tree exits. It is now a **usage error (exit 3)** naming
  `--yes` and `--dry-run`. `spec-bootstrap` and `spec-roadmap` never prompt, so
  they have nothing to fix here.

  ⚠️ `[ -r /dev/tty ]` is not the test, in case this ever needs rewriting.
  `test -r` asks `access(2)` about permission bits and the device node is
  world-readable; it is the `open(2)` that fails with `ENXIO` when there is no
  controlling terminal. The probe has to actually open it. (Relatedly, the
  original error leaked past its own `2>/dev/null`, because redirections apply
  left to right and `</dev/tty` failed before stderr had been redirected.)

It updates `.specify/integration.json`'s `version` field rather than replacing the
file — that record is the project's, and it *must* be updated or `--check`
reports drift forever. (The first dry-run of this tool offered to **prune** that
file, which would have left the project unversioned.)

Afterwards it runs the same skill check `spec-run` does, so a scaffold that cannot
drive the pipeline is reported there rather than at the start of your next
feature.

### The fleet view

`--scan` answers a question upstream cannot: which of my projects are on what.
It reports the **integration shape** as well as the version, because those are
different facts and only the first decides whether the pipeline can drive a
project at all:

```
  · agents          0.7.3    skills:14    259    → 1.5.0
  · ganttlet-web    0.11.3   skills:11    0      → 1.5.0
  · some-old-repo   unknown  commands:9   9      pre-skills — spec-run cannot drive it
  ✓ fresh-project   1.5.0    skills:17    0
```

Exit 2 when anything is behind, so it can gate CI. Read-only.

## Roadmaps — a series of specs that ship in order

When the work is bigger than one spec, a roadmap holds the ordered series and
runs them one at a time.

```bash
spec-roadmap plan "replace the CSV pipeline with a streaming importer"
spec-roadmap show                 # read the split before anything runs
spec-roadmap run                  # run the next entry, then stop
spec-roadmap list                 # roadmaps in this repo
```

`plan` writes one authored file — `.specify/roadmaps/<slug>.json` — with an entry
per spec: a slug, a title, the description handed verbatim to the specify phase,
and the rationale for its position. The prose lives *inside* the entries rather
than in a companion markdown doc, because two stores for one fact always drift.

**Read the split before you run it.** It is the expensive decision: a wrong entry
1 poisons everything above it, and finding out four specs deep costs four
pipelines and four review cycles. The file is plain JSON — edit it.

### Starting from a roadmap you already wrote

If the sequence already exists as a document — a `docs/proposals/*-roadmap.md`,
say — transcribe it rather than asking for a fresh decomposition:

```bash
spec-roadmap plan --from-doc docs/proposals/my-thing-roadmap.md
```

That is a different job from `plan "<goal>"`, and usually the better one. A
document a human wrote encodes decisions, constraints and prior lessons that no
from-scratch split reproduces. So the phase is told it is **not designing the
split**: one entry per spec in the document, in the document's order, nothing
merged, split, added or dropped, and where the document contradicts itself it says
so rather than choosing for the author.

Each entry's `description` is what the specify phase receives verbatim, and that
phase will not have read the rest of the document — so each one inlines the
entry's own substance and its testing requirements, names the sections that
constrain it, and states what the entry must **not** take on and which later entry
owns that. The document must live inside the repository, because the phase is told
to read it.

Measured on a real 345-line roadmap: 6 entries transcribed in the author's order
with their numbering preserved, $1.48 on opus/high.

**The transcription records the document in `source_doc`, and that pointer is
checked.** `spec-roadmap show` prints it, and a `run` warns before any phase is
billed if it no longer resolves. That check earns its place because those
`description` instructions are the *only* thing that puts the document in front of
a phase — nothing in the engine passes it. So a document that is renamed or moved
does not fail loudly; it quietly removes the grounding from every remaining entry
while each phase still reports success. It is a warning rather than a refusal,
because the transcription contract requires each description to stand on its own,
and refusing would wedge a roadmap over a document deliberately retired after its
entries were written.

**Keep the document and the entries from becoming two stores for one fact.** Once
transcribed, the entries are what runs — so the document is best left as the
*design* record (the reasoning, the constraints, the rejected alternatives) with
the per-entry briefs living only in the JSON. A document that keeps its own
parallel copy of the entry list, its order and its scope boundaries will drift
from the roadmap that actually executes, and nothing here detects that.

### Watching a phase work

By default each phase prints one line when it finishes, which for a long phase
means several silent minutes. `--stream` shows the steps as they happen:

```bash
spec-run --stream "..."        # or SPEC_RUN_STREAM=1, or spec-roadmap --stream
```

```
→ specify — opus/high, ≤$5, ≤60 turns
      · Bash cat .specify/feature.json 2>/dev/null; ls .specify
      · Bash git rev-parse --is-inside-work-tree; .specify/extensions/git/scripts/…
      · Bash mkdir -p specs/001-add-version-flag/checklists
      · Write /…/specs/001-add-version-flag/spec.md
      · done: 13 turns, $0.36
```

It switches the phase to `--output-format stream-json` and filters the event
stream, writing the condensed view to **stderr** and passing the stream through
unchanged — so cost, turns, denials and the artifact verdict are all still parsed
from the same result event. Redirect stderr away if you want the quiet version
back.

⚠️ That change of format broke metric parsing the first time, in a way worth
knowing about: `extract_json` short-circuited on "does the whole output parse as
an object?", which is **true for JSONL** because jq reads each line as its own
input. Every later `jq` then received the entire stream, `permission_denials |
length` produced one `0` per event, and an integer comparison against
`"0\n0\n0…"` failed. It now slurps and takes the last object, which answers the
question that was actually being asked.

### Reaping the log watchers

A front-end session following `commands/spec-run.md` backgrounds the run, logs to
`.runs/<name>.log`, and attaches a `Monitor` to a `tail -f` of it. That `tail`
**outlives the Monitor that started it** — `timeout_ms` bounds the Monitor, not
the pipeline it launched — and nothing else reaps it. Measured once on the
author's machine: 17 orphaned watchers, each a `tail` plus a `grep`, the oldest
following a log last written five days earlier and already reparented to
`ppid=1`, on a host at load average 338 with swap 97% consumed.

```bash
spec-reap ~/code/speckit-pipeline/.runs/my-run.log   # one run's watchers
spec-reap --all                                      # every watcher on a .runs/ log
spec-reap --dry-run --all                            # look first
```

The instruction used to be one line of prose — `pkill -f "tail -f -n +1 <log>"` —
which is right on macOS and Linux and **does not exist on Windows**: Git for
Windows' msys ships neither `pkill` nor `pgrep`, so under Git Bash the reap
failed with `command not found` (rc 127) and leaked the watcher it was meant to
kill. A doc offering a preferred form and two platform fallbacks is a doc whose
fallback gets used wrong, and the failure is invisible by construction.

What the script adds over the one-liner:

| | |
|---|---|
| picks the query the host can answer | `ps -o args=` where arguments are printed, msys `ps -W` where they are not |
| matches the **full log path** | a concurrent run's watcher survives; `--all` keys on `/.runs/` |
| only kills a **follow** | a `tail -200 run.log` somebody is reading with is left alone |
| exits `1` on an unreadable table | **not** `0` — see below |
| ignores the `grep` | it sees EOF when its `tail` dies and exits on its own |

🛑 **An unreadable process table is not an empty one.** `ps` is refused outright
inside some sandboxes, and a refused `ps` answers "nothing is running" to every
question — which is exactly how the five-day-old orphan went unnoticed. So the
probe is a query about this shell's *own* pid, which certainly has an answer, and
a blank reply exits `1` naming the table it could not read and printing the
manual command. The same lesson `_runner_alive()` learned against a live runner.

Under msys the per-log match is **not available at all**: `ps -W` lists Windows
processes and their command but not their arguments. There the only answer is
"every tail on the host", which will take a concurrent run's watcher with it. It
says so before doing it, and `--dry-run` shows the list first.

### Reading code that lives elsewhere

```bash
spec-roadmap run --add-dir ../../services/blueprint
spec-run --add-dir /path/to/other/checkout "..."
```

A git worktree has no copy of a gitignored sibling checkout, so a spec about code
in another repository has nothing to read. `--add-dir` grants every phase **read**
access outside the repository; the write scope is unchanged and still checked
afterwards, so this widens what a phase may look at, not what it may leave behind.
A directory that does not exist is a usage error rather than a silently useless
flag — otherwise the phase runs and produces a spec grounded in nothing.

### How a run proceeds

```
main ──┬── 001-first ──► PR ──► CI green + review clean ──► merged by the runner
       │                                                      │
       └──────────────────────────────────────────────────────┴── 002-second ──► …
```

Each entry is cut from the base (`origin/main` by default) and taken through
specify → plan → tasks → implement → review. Then **the runner merges it itself**:
it commits what the pipeline left uncommitted (never its own `.pipeline/` or
roadmap bookkeeping), pushes the branch, opens a pull request or reuses the one
already open, waits for the PR's checks, and merges. The next entry is then cut
from the updated base, so it plans against merged code rather than a guess at it.

It merges only when **both** hold:

- **review.md passed verification.** The review phase ran, cited code, and left
  no unresolved BLOCKER or MAJOR finding. `verify.sh` decides, not the phase.
- **Every check on the PR finished green.** Pending past
  `SPEC_ROADMAP_CHECKS_TIMEOUT` (default 2 hours) is not green, and **a PR with no
  checks at all is not green either**: "CI passed" cannot be established, so it
  stops rather than assume.

Anything else stops at the merge gate, exit `2`, with the reason:
`not merged automatically: checks failed on pull request #41: test`. Fix that
and re-run `spec-roadmap run`; the merge is retried. It never passes `--admin`,
so branch protection that requires a human approval still requires one, and
gh's refusal is the reason printed.

**Why the runner and not an agent.** Every entry used to stop for a human merge,
and the agent supervising the run — told "do not merge anything" — correctly
refused to be that human, so a roadmap could not advance unattended. Deleting
that sentence would have left the merge to the agent's judgement, with no fixed
conditions: the failure this tool was built against (an agent told in prose to
stop merged two pull requests and deployed them). So the conditions are code,
and the phases still have no merge of their own.

**The merge method** is the first of squash, merge and rebase that BOTH the
repository settings and the base branch's rulesets allow. A ruleset can narrow
what the repository settings permit, and picking from the repository flags
alone sent `--squash` to a branch whose ruleset allowed only merge commits. To
choose the method yourself, for example to keep conventional-commit history for
semantic-release, set `"merge_method": "merge"` (or `"squash"`, `"rebase"`) in
the roadmap file. A method the repository or its rules forbid is declined by
name, before anything is pushed.

**A pull request that conflicts with the base is declined as a conflict:** merge
the base in, push, and re-run. GitHub runs no checks on a conflicted PR, so this
used to be reported as "no CI checks", which hid the cause.

**To keep every merge yours:** `spec-roadmap run --no-auto-merge`, or
`"auto_merge": false` in the roadmap file so it survives every run. Merging is
then yours as before; the runner stops at each entry with manual instructions.

⚠️ **One repository per entry, unless you declare a merge plan.** Without one,
the runner pushes and merges the branch of the repository the roadmap runs in,
and nothing else. An entry whose work spans several repositories, or that has to
land in a fixed order with deploys in between, gets a **merge plan**.

#### Merge plans: several PRs, in order, with deploy waits

A `merge_plan` on the entry replaces "merge the entry's branch":

```json
{ "slug": "two-views", "merge_plan": [
    { "merge": "acme/context#740" },
    { "await_deploy": { "repo": "acme/context", "workflow": "deploy.yml", "timeout_minutes": 60 } },
    { "pause": "commit the live migration report, then re-run" },
    { "merge": "acme/context#737" },
    { "merge": "acme/workflow#310" } ] }
```

| step | what the runner does |
|---|---|
| `merge: "owner/repo#N"` | the gate's own checks for that PR (open, ready, no conflict, every check green on its head), then `gh pr merge --match-head-commit` with the method that repository and its rules allow. No `--admin`. |
| `await_deploy` | waits for `workflow`'s run on the merge commit of the previous merge in that repository (`branch` defaults to that PR's base); anything but `success` stops the plan |
| `pause: "<text>"` | stops with exit 2 and prints the text; the next run continues after it |

**A plan runs only once a person approves it.** Run
`spec-roadmap approve-merge-plan <entry>` yourself, in a terminal. It lists every
step with the PR it would merge, asks you to type the entry's name back, and
records the plan's sha256. The runner compares that hash before every step, so
a plan a phase wrote, or one edited after approval, does not run. The command
refuses without an interactive terminal. That raises the bar for an agent rather
than making it impossible, and nothing in the pipeline's prompts runs or
suggests it. `show` says whether each entry's plan is approved.

**Each step asks GitHub whether it is done**, not the state file: a merged PR,
or a deploy that succeeded, is passed over on a re-run. Only a pause, which
GitHub cannot see, is recorded. The plan never skips or reorders a step.

**Stacked PRs are restacked, never rewritten.** After a squash merge of A, a PR B
stacked on it still carries A's original commits, and GitHub calls it
conflicting. Before B's step, the runner proves that A's merge commit has
exactly A's tree, and that A's head is in B. It then pushes a merge commit onto B
that has B's own tree and A's merge commit as a second parent: what
`git merge -s ours` makes. It pushes only as a fast-forward, and retargets B if
it pointed at A's branch. If either proof fails (the base had other work in
A's squash, say), it stops and asks you to restack B yourself.

**Not supported: `run` steps**, where the runner would run a command after a
deploy. Post-deploy tasks need production credentials, and phases have none by
design. Use a `pause` for them.

### How it knows an entry has landed

⚠️ **The obvious check is wrong, and wrong in a way that would wedge every
roadmap permanently.** `git merge-base --is-ancestor` returns false for a
squash-merged branch, because a squash replays the branch as one new commit and
the branch's own commits never become ancestors of the base. Measured on a real
squash-merging repository: a spec that shipped in a merged pull request reported
`ancestor: NO` while every one of its artifacts was present on `main`. A roadmap
relying on ancestry alone would stop at entry 1 and never advance.

So an entry counts as landed when **either** its branch is an ancestor of the base
*and carries commits of its own*, **or** its `tasks.md` is present on the base —
and the run reports which of the two answered, because they are not the same
confidence.

🛑 **That "commits of its own" clause is not a detail.** spec-kit's auto-commit
hook is optional and routinely declined, so a feature branch normally sits at
*exactly* the base commit with all its work uncommitted — and
`--is-ancestor` is then trivially **true**. Measured: an entry that had never
been merged reported `landed`, the gate opened, and the roadmap would have
marched through every remaining entry without a single merge. That is worse than
the squash problem: the squash version stalls, this version *lies*.

There is a third answer, and it is not a synonym for "no":

| Answer | Meaning | What happens |
|---|---|---|
| landed | the work is on the base | continue to the next entry |
| not landed | it is not, and the base ref is fresh enough to say so | the runner tries to merge it; if it cannot, stop |
| **unknown** | the question could not be answered | **stop** — it does not guess |

`unknown` covers a base ref that does not exist and a fetch that failed. Treating
it as "not merged" would start the next entry against a base that may already
contain this one, producing a spec built on a false premise. One asymmetry is
deliberate: a *stale* ref that says **landed** is still trusted, because merging
does not un-happen — only the negative is unsafe to read from a stale ref.

### Exit codes

`spec-roadmap` uses the same convention as `spec-run`, so a wrapper script can
treat them alike:

| Code | Meaning |
|---|---|
| 0 | every entry has landed on the base |
| 1 | an entry failed, or a prerequisite is missing |
| 2 | waiting on you — a merge the runner declined, a gate, or a question |
| 3 | usage error |

A `2` is the normal resting state of a healthy roadmap: it means the runner has
done its part and the next move is a human's.

### Safety

- **A dirty working tree stops the run** before any branch switch, naming the
  files. It will not stash on your behalf: that is the one unrecoverable thing
  this runner could do.
- **Entry state is separate from the roadmap file.** Progress lives in
  `.specify/roadmaps/<slug>.state.json` — status, branch, feature directory and
  cost per entry — because the roadmap is authored and the state is generated.
- **`--budget` caps the whole roadmap,** checked before each entry starts rather
  than discovered after.
- **An interrupted entry resumes; it does not restart.** An entry recorded
  `in_progress` already has a feature, and handing the description to `spec-run`
  again would make spec-kit cut a *second* branch for the same entry — two specs,
  one state slot that can only point at one of them. Reached by a Ctrl-C, a
  rolling restart, a deleted state file, or a laptop lid.
- **The roadmap file is re-read before every entry,** so entries added or split
  while a run is going are run in the same invocation, and the run says the file
  changed.
- **A failing entry stops the roadmap.** Continuing would build the next entry
  against a base that does not contain this one's work — a spec written on a
  false premise, which is the whole failure this gate exists to prevent.
- **The base branch is detected, not assumed.** `origin/HEAD`, then the remotes,
  then local `main`/`master`/`trunk`. The run prints *why* it chose one, so a
  wrong guess is visible rather than surfacing later as "every entry is unknown".

## Phases

| Phase | Model | Effort | Ceiling | MCP | Optional |
|---|---|---|---|---|---|
| specify | opus | high | — / 150 turns | dropped | |
| clarify | opus | high | — / 80 turns | dropped | `--with clarify` |
| plan | opus | high | — / 250 turns | kept | |
| tasks | sonnet | medium | — / 120 turns | dropped | |
| analyze | opus | high | — / 60 turns | dropped | `--with analyze` |
| remediate | opus | high | — / 120 turns | dropped | `--with remediate` |
| converge | opus | high | — / 120 turns | kept | `--with converge` |
| implement | sonnet | medium | — / 1200 turns | dropped | |
| review | opus | xhigh | — / 200 turns | dropped | |

**The ceilings are deliberately generous.** An unused turn costs nothing; a hit
ceiling truncates the artifact. Measured on one real entry: `specify` used 57 of
60, and `plan` hit 80 having written `research.md`, `data-model.md`, four
contracts and `quickstart.md` but leaving `plan.md` as the untouched template —
which then verified `ok`, because a template clears the size floor and asks no
questions. Size and marker checks cannot tell "finished" from "stopped
somewhere that looks finished"; `is_error` in the result envelope can.

**`implement` runs in CHUNKS** — one `## Phase` group of `tasks.md` per pass, each
pass a fresh process, looping until no unchecked boxes remain. This is the biggest
lever on token spend here, and the reason is arithmetic: cost is ~linear in
`cache_read`, which is ~98% of a phase's input and grows with turn count, so a
phase of T turns costs roughly `90k·T + 0.7k·T²` tokens. Splitting into k passes
leaves the linear term alone and divides the quadratic one by k. Measured on one
entry: an implement phase estimated at ~600 turns costs ~306M tokens in one pass
and ~96M in six.

Two guards matter more than the saving:

- **A pass that ticks nothing ends the loop.** Otherwise a phase that cannot make
  progress becomes an unbounded spend loop — worse than the truncation it
  replaces, because it is silent and bills per turn. `max_passes` (12) only bounds
  slow-but-real progress.
- **Unless it is waiting on CI, which the runner waits on itself.** When the pass
  ticked nothing but the branch's open pull request carries exactly the commit it
  pushed, the runner polls the PR's checks with no model running. Green: it writes
  `.pipeline/ci-report.md` and runs one more pass, which can tick the CI task on
  the strength of it. Red: it fetches the failed jobs' logs and writes the same
  file as a digest (failure lines grouped by file and by error), and the next
  pass is pointed at it. It stops for a human when the same failures come back,
  when the failure count has not fallen for two rounds, when nothing new was
  pushed, after `max_ci_rounds` (6), when the PR conflicts with its base (GitHub
  then runs no PR checks), or when checks had already finished before the pass
  did. It recognises pytest, jest/vitest, tsc, go and cargo failure lines; an
  executable `.specify/ci-digest` (stripped log on stdin, one failure per line
  out) replaces that. `SPEC_RUN_CI_WAIT=0`, or `"ci_wait": false` on the phase,
  turns it off. Every pass is also told not to poll CI itself.
- **An entry that ships as several pull requests is waited on as a set.** List
  them in `FEATURE_DIR/pull-requests.txt`, one `owner/repo#N` (or `#N`) per line;
  implement adds each PR it opens. When that file exists, the runner waits on
  every open PR in it, in this repository and others, and writes one report:
  which PRs are red, and each one's failures. Merged and closed PRs are skipped.
  It waits on them one after another, so a stack's base reports first.
- **A repository whose tests run in CI only can say so.** `.specify/pipeline.json`
  with `{"tests": "ci-only"}` tells every implement pass not to run tests
  locally, by any runner, and to push and let the runner bring back CI's report.
- **An absent `tasks.md` runs once; it does not skip.** Chunking needs an artifact
  to measure against, and treating "no task list" as "no work to do" would
  silently skip implementation altogether.

It depends on implement ticking tasks **as it goes**: a pass resumes from
`tasks.md` and nothing else, so a batched update makes each pass rediscover the
last one's work. Two existing rules had to bend to allow the loop — `run_phase`'s
"already ok, skipping" is bypassed for a chunked phase (unchecked boxes mean
unfinished work whatever the status says), and artifact verification no longer
treats leftover tasks as a gate, because a chunked pass is *supposed* to leave
some. Before that second change, pass 1 ticked a task, verification called the
remainder `needs_input`, and the run stopped at a gate a third of the way through.

**No phase ships a dollar ceiling**, and the `—` is deliberate. A ceiling that
halts a phase mid-artifact costs more than it saves: a truncated `plan.md` still
verifies as present, so the tasks phase plans against it and the damage compounds
downstream. `--max-turns` is the backstop — it bounds a runaway loop, which is the
failure a ceiling should actually catch, and unlike spend it means the same thing
on subscription auth as on API auth. Add `max_budget_usd` back per phase (in your
own `--config` / `SPEC_RUN_CONFIG` copy, or here) if you want one.

**`remediate` is the touchless counterpart to `analyze`, and it drops analyze's
own contract on purpose.** Upstream spec-kit's `/speckit-analyze` is strictly
read-only — it reports findings and ends by asking a human to approve
remediation before anything is applied. That is correct when a human is
attending the pipeline. `remediate` is for when nobody is: it re-runs the same
cross-artifact analysis itself (there is nothing else it *can* read — analyze's
`artifact` is `null`, so it leaves no report file behind; the handoff between
phases is files on disk, and analyze deliberately writes none) and then applies
the fixes directly to `spec.md`, `plan.md`, `tasks.md`, and plan's supporting
design docs, with no approval step in between.

```bash
spec-run --with remediate "add OAuth support"   # analyze, then fix it, then implement
```

It does not need `analyze` in the same `--with` list — `--with remediate` alone
is the common case, since it performs its own analysis pass before fixing
anything. Passing both still works; `remediate` just re-derives the same
findings a second time.

It is bounded the same way `converge` is: the default write scope (`specs/`,
`.specify/`), so it can edit those documents but never code. And it does not
resolve everything by force — a finding that is a genuine product decision
(two requirements that are legitimately, mutually exclusive) is left unresolved
and reported as `needs_input` rather than picked silently, the same escape
every other phase in this pipeline has. It writes `remediate-report.md` as its
artifact — one row per finding, resolved or not — so "nothing was wrong" and
"nothing was checked" stay distinguishable, the same way `review.md` keeps them
apart.

**`converge` is the recovery phase, and it is why a dead implement is not a lost
entry.** It reads `spec.md`, `plan.md` and `tasks.md`, assesses what the codebase
actually implements against them, and **appends** a `## Phase N: Convergence`
section listing only the work still missing — append-only, never a rewrite, and it
may not write code. Reach for it when an implement phase was killed, ran out of
turns, or stopped short:

```bash
spec-run --resume --with converge     # assess what landed, append the gap, finish it
```

It sits before `implement` in the order so that is one command rather than two.
The case it was built for looks like this, measured: a 40-minute implement phase
killed mid-flight left 34 modified files that type-checked apart from three
unpopulated producers — and **0 of 57 tasks ticked**, so nothing in `tasks.md`
pointed at the gap. Re-running implement over that state means re-deriving what is
already done from the code; converge writes it down first.

**`review` is the only phase that reads code in order to judge it**, and it runs
last. Every other check here is *artifact-shaped* — present, over the byte floor,
no template markers, boxes ticked — which catches a phase that died and cannot
tell a feature that works from a feature that merely has all its files.

The gap it is aimed at is structural, not incidental. A chunked implement runs
each task group in its own process and hands off through `tasks.md` alone, so
pass 4 knows only what pass 2 left on disk. Each pass is individually plausible;
until this phase, nothing had read them side by side. So what survives to here
are the **cross-pass** defects: two passes inventing the same helper twice, a
data shape that drifted between producer and consumer, an interface one pass
changed and another pass's caller still uses the old way, an obligation every
task addressed partially and none addressed fully.

It writes `review.md` and, when something blocks, **appends** a
`## Phase N: Review remediation` section to `tasks.md`. It has the default write
scope, so it cannot touch code — fixing is implement's job, which is why findings
become tasks. That also makes the remediation loop the machinery that already
exists: `spec-run --resume` after a blocking review re-enters the chunked
implement loop on the new tasks, then reviews again.

Two decisions in it are load-bearing:

- **It is not optional**, unlike `analyze`, `remediate`, and `converge`. An opt-in final check
  runs on the days you remember to ask for it, which are not the days you need it.
- **It gates `on_needs_input`, not `always`** — and the verdict comes off disk,
  not from the phase's own report. `verify.sh` reads `review.md` for *unresolved*
  BLOCKER/MAJOR findings (an unchecked box, marker at the front) and for at least
  one `path:line` citation. No citations is a **failure**, checked before the
  findings count and deliberately so: a review that cannot show it read anything
  has a worthless verdict, and "no blocking findings" is the most expensive thing
  to wave through. A clean, cited review passes straight to the merge stop rather
  than stopping a human to show them a report saying nothing is wrong.

**`plan` keeps its MCP servers, and it is now the only phase that does.** It
decides which frameworks, ORMs and APIs the implementation will use, and a project
whose conventions live behind an MCP documentation server — a `dream-psychic-rag`,
a private design system — will otherwise have that decision made from memory.

**`implement` dropped them**, reversing the earlier default. Every MCP tool
definition sits in the *cached prefix of every turn*, so a phase that never calls
one still pays for the whole list once per turn — and on a host with a large MCP
surface that is the cheapest reduction available, because it removes a fixed cost
paid T times rather than shortening the work. If your implement phase genuinely
drives a server, put it back with `--mcp implement=inherit`. The flag exists so
the two can be **measured** against each other rather than argued about: run one
feature both ways and compare `cache_read` in `cost.log`.

All of that is data, in
[`plugins/speckit-pipeline/lib/phases.json`](plugins/speckit-pipeline/lib/phases.json).
Retuning which model runs which phase must never require editing the engine, so
it doesn't. Per-run overrides:

```bash
spec-run --model plan=sonnet --effort tasks=low --mcp implement=inherit --budget 25 "..."
```

Phases that talk to nothing external run with `--strict-mcp-config` and an empty
server list: a phase should not pay for a tool list it cannot use, on every turn,
for the length of the phase. `plan` is the exception.

## Permissions

Each phase runs `--permission-mode bypassPermissions` (configurable as
`defaults.permission_mode` in `phases.json`). In print mode there is **no
interactive prompt**: a tool call the harness will not allow is *denied and
reported to the model*, which then works around it or gives up — it does not hang
waiting for a human.

🛑 **The mode is not a free choice, and the default was wrong.** Measured: under
`acceptEdits` — and `dontAsk` — a Bash command with a **leading environment
assignment** is denied. `PROBE=1 echo hi` is refused where `echo hi` is allowed.

That is exactly the shape spec-kit's own branch script needs:

```
GIT_BRANCH_NAME=… .specify/extensions/git/scripts/bash/create-new-feature-branch.sh …
```

So a real `specify` phase was refused **four times**, created no feature branch,
and **still reported success** — leaving the roadmap's merge gate with nothing to
gate. Only `bypassPermissions` and `auto` allow that form.

⚠️ **What this trades away is smaller than it looks, and that was measured too:
`--disallowed-tools` still applies under `bypassPermissions`.** A `git push` was
blocked, with the phase reporting *"a permission denial, it did not execute"*. So
pushing, merging and deploying remain withheld; what the mode restores is the
ordinary shell the phases need to do their job. The scope check still runs
afterwards. If your organisation's policy blocks `bypassPermissions`, `auto` also
allows the env-prefixed form — it just substitutes a classifier for a rule.

Denied tool calls are **counted and named, with the command**, not inferred. The
CLI reports its own refusals in the result (`permission_denials`), so a phase's
note reads

```
3 tool call(s) were DENIED to this phase: Bash(curl -s http://localhost:3003/lists)
  (all of them in .pipeline/implement.result.json)
```

rather than leaving you to guess from a thin artifact. An empty spec and "17
denials" are the same artifact with completely different remedies.

It used to print the tool names alone — `(Bash, Write)` — which says a rule fired
and nothing about which rule or over what, so the reader opened the result
envelope every time. The command is already in that envelope; it just was not
being shown. Truncated to 80 characters and to the first three **distinct** calls,
because a phase that retried the same refused command eight times would otherwise
print it eight times, and the full list is on disk at the path named in the note.

Worth trying before reaching for a wrapper: the CLI accepts `dontAsk` and
`bypassPermissions` as well as `acceptEdits`, and that is one line of data in
`phases.json`. If your organisation's policy is what blocks those, a wrapper is
the answer — see [Using a different runner](#using-a-different-runner-eg-claude-edits).

**Flag support is deliberately not probed.** The version that tried was vacuously
permissive: passing a flag alongside `--help` short-circuits before option
validation, so a flag that cannot exist came back "accepted", and a second probe
form disagreed with the first about the same input. A check whose verdict depends
on how you phrase it gets reported as a guarantee and is not one, so it was
removed rather than softened into a warning.

That failure is caught where it happens instead. A runner that rejects a flag
exits without doing any work, so its artifact does not move, the completion check
fails the phase by name, and the runner's own stderr, stdout and exit code are
kept in `.pipeline/<phase>.result.json`. You get the exact flag it objected to, in
its own words — strictly more than the probe was telling you.

One measured aside on why documentation is a bad basis for this: `--max-turns` is
accepted by `claude` 2.1.238 and appears **nowhere** in its `--help`. The
help-reading probe duly warned that a ceiling was missing while it was being
applied.

### Can a phase ask you something mid-run?

No — and that is the real cost of the process boundary. A headless phase has no
channel to ask and wait, so its questions arrive **at the end**:

- the handoff contract requires every phase to close with
  `STATUS: ok | needs_input | failed — <sentence>` plus the specific questions a
  human must answer;
- the parent reads that from the phase's JSON, prints it under *"the phase's own
  account"*, and **writes it to `specs/<feature>/.pipeline/<phase>.result.json`**
  so it survives terminal scrollback;
- the phase's session id is recorded, so `claude --resume <id>` puts you in the
  thread that asked, with its full context intact.

What a phase cannot do is pause halfway and wait for you. If a decision is
genuinely needed *before* the work, that is what `clarify` is for — it is
configured `gate: always`, because asking is its entire job.

## Verification

**A phase's own report is never the authority.** A process can exit 0 without
having done the thing, and a model can narrate a success it did not achieve. So
after every phase the engine reads the artifact off disk and judges that:

| Verdict | Meaning |
|---|---|
| `ok` | the artifact is present and coherent — advance |
| `needs_input` | it exists but records an open question (an unresolved `[NEEDS CLARIFICATION]`, or tasks left unchecked) — stop and ask |
| `failed` | absent, or too thin to have been finished |
| `unevaluated` | the phase declares no artifact. **Not a pass.** "The check passed" and "the check never ran" are different facts. |

Every verdict above is **artifact-shaped**: present, over the byte floor, no
template markers, boxes ticked. That is deliberate — those are the facts a dead
phase cannot fake — but it means none of them can read code, and so none of them
can tell a feature that works from a feature that merely has all its files. The
`review` phase is where that judgement happens, and it is the one artifact whose
verifier looks for *evidence of reading*: a `review.md` citing no `path:line`
anywhere is recorded `failed`, checked before its findings count, because a
review that cannot show it looked has a worthless verdict — and a worthless
clean verdict is the most expensive thing this file could wave through.

### Invariants: what review checks against

Measured on one real feature (spec 460): four review rounds, and every round
found BLOCKER/MAJOR defects inside the previous round's fixes. Each round
free-hunted a different corner, so none re-checked the last. Since 0.6.0 the
plan names what must never happen, and review reports on exactly that:

- **plan** fills `## Invariants` — each a falsifiable "never …", the probe that
  detects a violation through the real interface, and the full set it holds
  over — plus the blast-radius decisions (authority, deletion, money). A
  `plan.md` still carrying `[INVARIANT]` is `failed`.
- **tasks** makes each invariant's probe the first task of its phase, failing on
  the pre-change code, and adds a guards task before any push.
- **implement** makes one thing CALL the other instead of hand-syncing a copy,
  records any reversed decision before continuing, and opens a draft PR at its
  first commit so CI runs alongside review. `spec-roadmap` marks that draft ready
  before reading its checks.
- **review** records every `INV-###` as held, violated or not checked, keeps its
  probes in `review-probes/`, ships on no BLOCKER/MAJOR, sends MINORs and
  out-of-scope defects to Follow-ups, and turns a repeat BLOCKER in one
  component into a `REDESIGN` task. A `review.md` with no `## Invariants`
  section, or one skipping an id the plan defines, is `failed` — checked before
  its findings, like the citations. A plan with no `## Invariants` heading (an
  older project, or an override without it) is not held to this.

### Work that cannot be done here: the `🛑 BLOCKED` marker

Some tasks genuinely need a human — a real device, a visual judgement, a
post-deploy read against a live dashboard. Leaving those unchecked stops the run
at a gate with nothing to decide; ticking them is a lie. So there is a third
answer. An **unchecked** task whose text opens with `🛑 BLOCKED:` is counted
separately:

```markdown
- [ ] T018 [US2] 🛑 BLOCKED: needs a real device — the sheet's drag handle on iOS Safari
```

| Remaining tasks | Verdict |
|---|---|
| all of them marked | `ok` — *"owed, not missing"*, and the note says how many |
| some marked, some not | `needs_input`, reporting both counts so nobody has to go and tally |
| none marked | `needs_input` |

The marker must open the task text, after any `T0NN` and `[TAG]` prefixes, and the
box must be left unchecked. A task that merely *mentions* the word does not
qualify, deliberately — otherwise the marker becomes a place to hide unfinished
work.

**A marker can go stale.** A pass marks tasks blocked on a prerequisite (`🛑
BLOCKED: needs T001`). Once every task its reason names is ticked, the marker no
longer counts as owed. The task is open work again, so implement runs on it, and
every implement pass is told to re-check each marker's reason before it starts.
Without this, 53 tasks "blocked on T001" stayed blocked after T001 was done,
because the remainder read as all-owed and no pass ran again. A reason that
names no task, such as a real device or a human's eye, never goes stale this way.

⚠️ **This existed for a while as an unreachable mechanism.** `verify.sh` read the
marker and nothing told any phase how to write one, so the only way to produce it
was to read `verify.sh` — and a format undocumented to its own producers never
gets produced. The `tasks` and `implement` phases are now told the spelling in
their handoff prompts, which is also where they are told that implementation is
headless: no display, no browser, and `curl`/`wget`/`WebFetch` withheld by rule.
Measured before that (issue #8): `tasks` emitted three *"manually verify via
`yarn dev` at 390×844, 640×900, 1280×800"* tasks, the first `implement` pass
spent most of its 21 turns trying to start a dev server and `curl` it — three
denials — and ticked 1 of 18. Later passes ticked those tasks by deferring to a
CI run that does not execute them; `review` caught the false premise and redid
the verification itself with a Playwright script, at 52% of the whole run's cost.
The lesson is in both prompts now: ask for the executable form up front, and
where a check truly needs a human, mark it rather than approximate it.

Then a **scope check**: whatever the phase touched is compared against its
declared `write_scope`. A specify phase that writes source code is reported and
the run stops. Paired with the deny list, a stray write cannot reach anything
irreversible.

The comparison is against the tree **as it was when that phase started**, never
against a clean tree — the working tree is yours, and a file that was already
dirty is not the phase's doing. Content hashes are used rather than `git status`
lines, so a file that was already dirty and is then changed *again* is still
attributed correctly. (Both of those are corrections: the first version compared
against clean, and on the first real run it blamed a phase for the 14 skill files
`spec-bootstrap` had just installed and for the caller's own log file, failing a
`specify` that had done everything right.)

A change made **while** the phase ran is attributed from the phase's own
transcript. An out-of-scope path counts against the phase if one of its tool
calls could have written it: a Write or Edit naming it, a shell command naming
it, or any command too broad to see through (`git add -A`, a package install, a
formatter, a subagent). Otherwise it is reported as "changed outside this phase
while it ran" and does not fail the phase. Without a transcript on disk, every
change counts, as before. This exists because the supervising session's own
commits once failed a clean review, which then had to run again.

And a **completion check**. With `--output-format json`, a normal completion
always returns a result envelope — so no envelope plus a non-zero exit means the
phase did not finish, and what its artifact looks like is beside the point. This
was measured: SIGTERM-ing a live `plan` phase left a 3088-byte `plan.md` ending
at a plausible heading with no open markers, and it verified **`ok`** — the later
artifacts a finished plan writes (`research.md`, `data-model.md`, `contracts/`)
were simply absent and nothing looked for them. Byte counts and marker checks
cannot tell "finished" from "interrupted somewhere that happens to look
finished"; the exit code can. A rolling restart, a Ctrl-C and an OOM kill all
land here. The partial artifact is left on disk deliberately — it is the only
record of how far the phase got, and the next attempt overwrites it anyway.

🛑 **A phase can return TWO result envelopes, and reading both inverts the
verdict.** Measured 2026-09-15: an `implement` pass hit `API Error: No response
from API`, the CLI retried *inside the same invocation*, and the stream carried
two `result` records. `extract_result_json`'s non-stream branch used bare `jq`
over what is a *sequence*, so it returned both — and every figure downstream
became two lines (`$21.8689346\n22.644156`, `194\n6 turns`, `(success\nsuccess)`,
`[: 0\n0: integer expression expected`). The costly part is the verdict: the
first envelope is the **abandoned** attempt, so its `is_error` outvoted the
retry's success, and a pass that exited `0` reporting `STATUS: ok` having ticked
27 of 94 tasks was recorded **`failed`** — stopping the roadmap on a completed
pass. ⚠️ Whether this is fatal or silent depends on which attempt failed, because
`$(…)` strips *trailing* newlines: two clean envelopes collapse to `""` and read
as no error, while an error followed by a success gives `"1"` and reads as one.
**Never put an emptiness test over a `jq` sequence.** The fix is to slurp and take
`last` — the attempt that actually ended the invocation — in *both* branches,
which is what the streamed branch had been doing correctly all along. ⚠️ Stated
bound: `total_cost_usd` looks cumulative but `num_turns` is per-segment, so a
retried phase's recorded turns describe the final segment only (6, against ~200
really executed). That is a lower bound, not a measurement.

And a **non-run check**. If a phase returns no parseable result *and* leaves its
artifact byte-identical, it is recorded `failed` — "the phase returned no
parseable result and did not change plan.md — it appears not to have run at
all". This is not hypothetical: reusing a `--session-id` that already exists
makes the CLI refuse and exit in about two seconds, and the plan phase then
verified clean against the `plan.md` its *previous* attempt had written. Two
seconds, empty output, reported `ok`. The pre/post artifact hash is what
separates "verified" from "nothing happened", and each attempt now gets a fresh
session id (the history is kept in `state.json`, so earlier threads stay
resumable).

State is recorded at `specs/<feature>/.pipeline/state.json` — status, session id,
model, effort, cost, turns, the token split and artifact hash per phase — with a
tab-separated `cost.log` beside it. That file is the resume authority, because a present
`plan.md` cannot distinguish "planning finished" from "planning was killed
halfway through writing it".

## Gates

A gate is a stop the **pipeline** owns, not a sentence in a prompt.

- `gate: on_needs_input` (default) — advance while the artifact verifies clean.
- `gate: always` — always pause. `clarify` is configured this way; it exists to
  ask you things.
- `--stop-after plan`, `--gate all`, `--gate none` override per run.

`--gate none` waives the *configured pauses* only. It cannot suppress a
`needs_input` or `failed` stop: those are returned before the gate policy is
consulted, so there is no flag that carries the pipeline past an unresolved
`[NEEDS CLARIFICATION]` or a task list that is still half-unchecked.

When the pipeline stops it prints both continuations:

```
claude --resume 6f2c…        # pick that phase's own thread back up, in conversation
spec-run --resume            # carry on; phases already ok are skipped
```

Resuming into the phase's own session is usually what you want: your answers land
in the context that asked the question.

## Exit codes

| Code | Meaning |
|---|---|
| 0 | every selected phase verified ok |
| 1 | a phase failed, or a prerequisite is missing |
| 2 | stopped at a gate, or a phase needs input |
| 3 | usage error |

Suitable for `make`, CI, or a cron job — with the caveat that a `2` means a human
is genuinely required.

## Known bounds

Stated rather than implied, because the next reader will otherwise assume the
guarantee is bigger than it is.

- **The deny list withholds tools; it does not verify intent.** A phase cannot
  merge a pull request. It can still write a bad spec, and nothing here detects
  that. Merging is withheld from *every* phase, including implementation.
- **The scope check detects, it does not prevent.** A specify phase that writes
  source is caught after the fact, not stopped mid-write. Prevention would need
  path-scoped tool denials, which are not verified here.
- **A runner's flag support is unverified.** See above: it is detected at first
  use, not predicted.
- **`--max-budget-usd` is documented as bounding API spend.** On subscription
  auth, confirm it enforces before treating it as the safety rail; `--max-turns`
  is the fallback ceiling and is always set.
- **No `--json-schema` on the phase result.** The artifact is the authority, so a
  second, unverified report channel would add risk without adding information.
  The phase's prose is kept only to show you when something goes wrong.
- **A phase name that does not exist is a usage error (exit 3), not a quiet
  nothing.** `--only nosuchphase` used to select nothing, run nothing, print six
  "not selected" lines and exit 0 — indistinguishable from the work having been
  done. All of `--only`, `--with`, `--from`, `--stop-after`, `--gate` and the
  `--model`/`--effort` overrides are checked against the configured phases, and a
  run that executes zero phases fails whatever emptied the selection.
- **A description always means a NEW feature.** `spec-run "…"` no longer adopts
  whatever `.specify/feature.json` points at; use `--resume` or `--feature-dir`
  to continue one. Before this, a second feature in the same repository silently
  continued the first: the stale pointer was adopted, its specify phase read
  `ok`, and nothing ran.
- **A no-op is indistinguishable from an idempotent success** when the phase
  *does* return a parseable result. The non-run check only fires when both
  signals agree, which is deliberate: firing on an unchanged artifact alone would
  fail every legitimate re-run.
- **A phase cannot be interrupted with a question.** See above; questions arrive
  at the end, or `clarify` asks them up front.
- **All phases share one working tree,** because the handoff is the files. If you
  want isolation, make the worktree yourself and point `--repo` at it.
- **`--bare` is deliberately unused.** It would trim the phase's context, but it
  forces `ANTHROPIC_API_KEY`-only auth and never reads OAuth or the keychain.
- **Scaffold drift is a BYTE comparison, and stays one.** `spec-upgrade` cannot
  tell a formatter's rewrite from your edit, and normalising whitespace before
  comparing was considered and rejected: a byte compare is the only one that
  cannot be argued out of a real difference, and a tool that quietly forgave some
  differences would be wrong about the one thing it exists to measure. The
  remedy is to keep the formatter off the scaffold — see
  [formatter hooks](#if-your-project-formats-files-on-commit), which
  `spec-bootstrap` now warns about up front.
- **`spec-reap` cannot narrow to one log under msys.** `ps -W` prints commands
  without arguments, so on Git Bash the only available answer is "every `tail` on
  the host". It says so and `--dry-run` shows the list, but the precision is not
  recoverable there.

## Licence

MIT (`LICENSE`), with the vendored-code position recorded separately in
`NOTICE`: `plugins/speckit-pipeline/assets/` comes from
[github/spec-kit](https://github.com/github/spec-kit) (also MIT) and stays under
its own upstream copyright.

The split is deliberate rather than tidy-mindedness. That note was originally
appended to `LICENSE`, which broke GitHub's exact-match detection — the
repository reported *"no licence detected"* while containing a complete MIT
grant, and a licence tooling cannot see is one some consumers will treat as
absent.

## Vendored spec-kit

`plugins/speckit-pipeline/assets/` carries the spec-kit skills and `.specify`
scaffold, so a fresh repository needs one `spec-bootstrap` and no separate
spec-kit install. Provenance and the pinned version are in
[`assets/UPSTREAM.md`](plugins/speckit-pipeline/assets/UPSTREAM.md).

Deliberate deviations from the scaffold it was copied from, each recorded in
`UPSTREAM.md` so none is silent:

- **The plan template's Constitution Check is upstream's placeholder.** The
  scaffold had five concrete gates written into it — one project's architecture
  principles, naming an internal service, hardcoded into the template every other
  project would inherit. Gates belong in a project's own
  `.specify/memory/constitution.md`, which is where the plan phase reads them
  from; `.specify/templates/overrides/` is there if you do want them at template
  level.
- **The plan, tasks and spec templates carry the invariant rules** (0.6.0) —
  see [Invariants](#invariants-what-review-checks-against).
- **The spec template's `Testing Strategy *(mandatory)*` section is kept.** It is
  an addition to upstream, but unlike the gates it names nothing
  project-specific: it asks what needs automated coverage, and what is
  deliberately not covered, before planning starts.

⚠️ These assets are a **0.7.3-era** scaffold, not upstream `main`, and the gap is
wide — measured 2026-08-20, `common.sh` is 12KB here against 38KB upstream. Most
of what a diff shows as local customisation is simply age. The pin is held rather
than chased because the engine depends on the `feature.json` and
`check-prerequisites.sh --json` contracts, which have not been re-validated
against main; refreshing is a real piece of work with real regression risk.

### Which spec-kit versions this works with

The vendored copy is **spec-kit v1.5.0** (current upstream) with the `git` and
`agent-context` extensions, so `spec-bootstrap` gives you branch-per-feature and a
maintained `CLAUDE.md`. It also runs against whatever a project already has,
because the required skills are **read from the project** rather than assumed:

| | 0.7.x | 0.11.x – 0.16.x | 1.x |
|---|---|---|---|
| a feature is | a git **branch** | a **directory**; a branch only if the `git` extension is installed | as 0.16.x |
| `git-*` skills | in core | moved to the opt-in `git` extension | as 0.16.x |
| agent context file | `update-agent-context.sh` in core, 25 files hardcoded | the opt-in `agent-context` extension, declared as data | as 0.16.x |
| `spec-run` | ✅ validated live | ✅ validated live on 0.16.5 | ⚠️ suite green and the phase scripts smoke-tested on 1.5.0; **not yet run live** |
| `spec-roadmap` | ✅ validated through a squash merge | ✅ **with** the `git` extension; without it there are no per-entry branches to review | as 0.16.x, not yet run live |

⚠️ **`spec-roadmap` needs a branch per entry.** That is what makes each entry its
own pull request, which is the whole point of the merge gate. Post-0.7.x that
means the `git` extension must be installed — `specify extension add git`. The
vendored bundle includes it; a project that predates it or opted out will produce
entries with nothing to review.

The phase skills come from `phases.json`; anything else comes from whatever
`.specify/extensions.yml` hooks into those phases, with `speckit.git.feature`
mapping to `/speckit-git-feature` exactly as the skills themselves document. An
earlier version hardcoded the five `git-*` skills and so refused to run in every
0.11.x project — and the remedy it printed would have installed 0.7.3's git
skills alongside 0.11.x's, mixing two versions. **A requirement this tool invents
rather than reads is a compatibility bug waiting for the next release.**

⚠️ **Do not `spec-bootstrap --force` a project on a newer spec-kit than the
vendored 0.7.3** — it would downgrade the scaffold and add back skills that
version deliberately removed. Without `--force` it reports the difference and
leaves everything alone, which is the right outcome.

The skills install into the project as **unnamespaced** `.claude/skills/speckit-*`
rather than being served from the plugin namespace. That is not incidental:
spec-kit's mandatory `before_specify` hook resolves `speckit.git.feature` to the
slash command `/speckit-git-feature`, a bare name. Under a plugin namespace that
hook silently fails to resolve, no feature branch is created, and the phase
reports success over a directory the rest of the pipeline cannot find.

## Tests

```bash
./tests/run.sh          # shellcheck + 889 fixture assertions
```

**The suite is hermetic.** A stub runner shadows the real `claude` for the whole
run, so nothing spends money, nothing needs a login, and the result is the same
on a laptop as in CI. It asserts that property explicitly, because it is
invisible on a machine where the real binary happens to be installed. The tests
that care about a *missing* runner name one explicitly and so are unaffected by
`PATH`.

That was not free either: CI has no `claude`, and the first run there failed
**30** assertions that were green locally — they exited at the prerequisite check
having never reached an argv. The fixture was more permissive than the
environment it claimed to describe.

Assertions are mutation-checked, and where a mutation is not obvious it is named
in a comment. Five defects in this suite are worth knowing about, because every
one of them passed while checking nothing:

- Two assertions matched `printf %q` **escaping** rather than content, and passed
  against a build that denied pushing to every phase.
- `verify.sh` was sourced without `common.sh`, so `file_sha` was missing, every
  hash compared empty-to-empty, and two scope assertions passed because
  *everything* looked changed. The library now refuses to load without its
  dependency rather than miscomparing.
- `mapfile` is bash 4; macOS ships **bash 3.2**, so it failed silently and left
  an array unbound, which made the *next* assertion pass with fewer arguments
  than it meant to check. A grep-based guard now fails the suite on any bash-4
  construct in the shipped scripts.
- The harness named its counter `ok()`, which `common.sh` also defines. The
  library's definition won partway through the run, so ~80 assertions printed
  ticks and incremented nothing: the suite reported **"9 passed, 0 failed"** and
  exited 0. Hence `TALLY_FLOOR` — a run that counts fewer assertions than the
  floor fails, because nothing else distinguishes "all of them ran" from "most of
  them printed".
- A scope assertion snapshotted the tree **after** the write it meant to detect,
  so the check was correctly silent and the test failed against working code. The
  fix is ordering, and the lesson is that a baseline taken too late proves
  nothing.

## The bug worth reading about

Every other defect in this repository's history was found by a real run and then
guarded by a test. This one was found by a real run that had *never happened
before*, and it is the reason the suite now insists on it.

`spec-run` ran **only the specify phase** and reported `pipeline complete`, with a
summary listing one phase. Plan, tasks and implement never ran — and no line was
printed for them at all. Nothing failed. Three quarters of the work simply did
not happen.

The driver loop was fed by `done < <(jq -c '.phases[]' "$CONFIG")`, and
`claude -p` **reads stdin**. So the first phase's process swallowed the remaining
phases' JSON and the loop ended after one iteration.

What makes it worth writing down is why nothing caught it:

- every real run until then had been `--only <one phase>`, so two phases had
  never been executed in a single invocation;
- the fake runner in the tests does not read stdin, so the fixtures ran all four
  phases happily;
- and the outcome was `exit 0` with a cheerful summary, so there was nothing to
  investigate.

The loop now iterates by index and the phase gets `</dev/null`, either of which
would have been enough. The regression test uses a runner that deliberately
drains stdin, because that is the only kind of fake that can reproduce it —
mutation-verified: restoring the stream-fed loop makes the assertion report
`specify` alone, exactly as production did.

## What it cost, measured

A complete roadmap entry — spec through working code — on a small Python CLI,
with every phase **overridden to sonnet**. Read these as a floor, not as what the
configured opus defaults cost:

| Phase | Turns | Cost | Output |
|---|---|---|---|
| specify | 14 | $0.70 | `spec.md`, 11KB, plus a requirements checklist |
| plan | 30 | $0.88 | `plan.md`, `research.md`, `data-model.md`, `contracts/` |
| tasks | 15 | $0.50 | 18 tasks |
| implement | 30 | $0.95 | all 18 checked off; the CLI went 7 → 85 lines and runs |
| **total** | **89** | **$3.03** | then stopped at the merge gate |

Separately, decomposing a goal into a 3-entry roadmap cost **$0.75** on
opus/high.

Every run appends to `specs/<feature>/.pipeline/cost.log`, so "is opus on plan
worth it" is measurable in your repo rather than arguable. Attempts that could
not be measured are recorded `unmeasured`, never as `$0`.

### Where the tokens went

Cost and turns say *what* a phase spent; only the token split says *where*, and
the split is nowhere near even. `cost.log` and `spec-status` both carry four
counts per attempt — `cache_read`, `cache_write`, `input`, `output` — read
straight out of the result envelope's `usage` block. Measured across 40 real
phase envelopes on the author's machine:

| | share of the bill |
|---|---|
| cache reads | 60–75% |
| cache writes | ~20% (the 1-hour TTL doubles their rate) |
| output — the only part that is the actual work | 10–15% |

The figure to tune against is **read/turn**, which `spec-status` derives: cache
reads divided by turns is the *average resident context*, because every turn
re-reads everything before it. One real `plan` phase read 17,946,392 cached
tokens over 96 turns, so it was carrying ~187k tokens on every one of them.

That is the number a shorter pass or a smaller preamble actually moves — and why
the two cheap levers here are structural rather than clever: chunk the long phase
so the quadratic term is divided, and stop loading tool lists and documents the
phase cannot use into a prefix it pays for once per turn.

### What a phase starts with

`read/turn` is an average over the whole phase, so it mixes two things: the work,
and whatever was loaded before the work began. The second has its own figure.
**Startup context** is the first model turn's whole input — the harness's system
prompt and tool definitions, every installed plugin's skill listing, the
project's `CLAUDE.md` and `.claude/rules`, the handoff contract — and it is the
twelfth column of `cost.log` (`startup`), a `STARTUP` column in the token
profile, and `startup_tokens` on each phase in `state.json`.

It matters because it is paid **once per turn, not once**. Every turn re-reads
everything before it, so a phase of T turns reads its startup context T times;
`% READS` in the profile is that product as a share of the phase's cache reads.
Measured 2026-11-12 across every `cost.log` on the author's machine — 157
features, 3,095 phase runs:

| project's always-on instructions | startup context | share of its cache-read tokens |
|---|---|---|
| a 240-byte `CLAUDE.md` | 31k | 35% |
| a 100 KB `CLAUDE.md` | 80k | 46% |
| a 16 KB `CLAUDE.md`, 78 KB of always-on `.claude/rules` | 125k | 60% |

The 31k floor is the harness plus what is installed on the machine: 18 plugins
and ~160 skills, none of which a phase uses.

A run says so, once, when a phase starts above `defaults.startup_warn_tokens`
(40000; `0` turns it off), and lists what it can see of the cause: the size on
disk of `CLAUDE.md` and of the always-on files under `.claude/rules/`, and —
when the run is streamed — the plugin, skill and tool counts from the session's
own init event and the size of the project's auto-memory index. Those are sizes
and counts, **not a token split** — the runner cannot see how the harness
assembles its prompt and does not pretend to. They need not add up to the
figure, either: in the 125k project above, the files listed account for under
half of it, and the remainder is not yet explained. The warning
changes no verdict: a heavy start is a cost, not a defect.

The remedy is usually in the consuming project rather than here. Reference
material a phase needs only sometimes is cheaper as a doc it reads on demand
than as an instruction file it re-reads every turn.

The figure comes from the first assistant message: on stdout under `--stream`,
otherwise from the session transcript under `~/.claude/projects/`. A runner that
provides neither records `unmeasured`. A `cost.log` begun before the column
existed has its header extended and its rows left as they were.

The counts are recorded **raw, never priced**. A dollar figure needs a per-model
rate table, and a rate table in the engine goes stale silently the first time
anything is repriced — at which point the log would be confidently wrong about
the one thing it exists to measure.

## Tests, and what they cost to run

```bash
./tests/run.sh          # shellcheck + 889 assertions, ~3.5 minutes
```

Hermetic: a stub runner shadows the real `claude` for the whole run, so nothing
spends money, nothing needs a login, and the result is identical on a laptop and
in CI. The suite asserts that property explicitly, because it is invisible on a
machine where the real binary happens to be installed.

Seven defects in this suite are worth knowing about, because every one of them
passed while checking nothing:

- two assertions matched `printf %q` **escaping** rather than content, and passed
  against a build that denied pushing to every phase;
- `verify.sh` was sourced without `common.sh`, so `file_sha` was missing, every
  hash compared empty-to-empty, and two scope assertions passed because
  *everything* looked changed;
- `mapfile` is bash 4 and macOS ships **3.2**, so it failed silently and left an
  array unbound, making the *next* assertion pass with fewer arguments than it
  meant to check;
- the harness named its counter `ok()`, which `common.sh` also defines, so the
  library's definition won partway through and ~80 assertions printed ticks
  without incrementing: **"9 passed, 0 failed"**, exit 0. Hence `TALLY_FLOOR`;
- a scope assertion snapshotted the tree **after** the write it meant to detect,
  so the check was correctly silent and the test failed against working code;
- the status-vocabulary check read 2 of 5 statuses (JSON literals but not jq
  object syntax) and duly reported nothing undeclared;
- and a fake pipeline created a new feature directory on **every** phase, so
  verification chased a moving target — a fixture bug whose output is
  indistinguishable from a product bug.

Every guard here carries a companion assertion that would fail if its extraction
found nothing, because a check that matches nothing reports no problems, which
reads exactly like success.
