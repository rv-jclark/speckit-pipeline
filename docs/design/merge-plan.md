# Design: a declared merge plan, with deploy waits

Status: **built** in 0.9.0 (`lib/mergeplan.sh`). The four questions at the end were
settled as recorded under *Decisions*; the rest of this document is the proposal
as reviewed.

## The problem

The roadmap's merge gate merges one pull request: the entry's own branch, once
review.md is clean and every check is green. Spec 550 (roadmap
`repositories-redesign-two-views-a-profil`, entry 1) ships as nine PRs in five
repositories, and they have to land in a fixed order, with a production deploy
and a post-deploy step between some of them:

1. merge context #740 (A, on main)
2. wait for the context deploy
3. commit the live migration report (a post-deploy task)
4. merge #737 (B), then workflow #310, then config #283, then blueprint #1115,
   then #738 (C), then #739 (D)

The gate can do none of this, so the live-verification tasks (T067, T070,
T073–T077) are 🛑 BLOCKED until a human drives the chain by hand. The entry
has cost 52 hours, 74 implement passes and about $290, and nothing is merged.

## What this adds, and why that needs care

This would let the runner merge, in order, into the default branches of
several repositories, and wait on production deploys between merges, with no
human in the loop. That is a larger authority than today's gate. The gate was
written so that merging is decided by fixed conditions in code, never by a
model's judgement. A model-authored merge plan would bring that judgement back,
because the plan **is** the decision. So the design starts from one rule:

> **The runner executes a merge plan that a human approved. It never executes
> one that a phase wrote or changed after approval.**

## Shape

The plan lives in the roadmap file, on the entry (the roadmap file is the
human-owned document). It sits beside `auto_merge` and `merge_method`, and
replaces the default "merge the entry's branch":

```json
{
  "slug": "repositories-redesign-two-views-a-profil",
  "merge_plan": [
    { "merge": "rvohealth/ppc-agent-context#740" },
    { "await_deploy": { "repo": "rvohealth/ppc-agent-context", "workflow": "deploy.yml",
                        "timeout_minutes": 60 } },
    { "pause": "commit the live migration report (T073), then re-run" },
    { "merge": "rvohealth/ppc-agent-context#737" },
    { "merge": "rvohealth/ppc-workflow#310" },
    { "merge": "rvohealth/ppc-agent-config#283" },
    { "merge": "rvohealth/ppc-blueprint#1115" },
    { "merge": "rvohealth/ppc-agent-context#738" },
    { "merge": "rvohealth/ppc-agent-context#739" }
  ]
}
```

The repository names above are illustrative. The real ones come from the
entry's `pull-requests.txt`.

### Step types

| step | what the runner does | done when |
|---|---|---|
| `merge: <owner/repo#N>` | the same checks the gate makes today, but for that PR: open, not a draft (it is readied first), no conflict, every check green on its current head. Then `gh pr merge -R <repo>` with the method picked from that repo's flags and rules. No `--admin`. | the PR reads as merged (so a re-run after a crash skips it) |
| `await_deploy: {repo, workflow, branch?, timeout_minutes}` | finds the run of `workflow` on `branch` (default: the repo's default branch) for **the merge commit of the previous `merge` step in that repo** (`gh pr view --json mergeCommit`, then `gh run list -R --workflow --commit`), and polls it with no model running | that run's conclusion is `success`. Any other conclusion stops the plan. |
| `pause: "<what a human does>"` | stops with exit 2 and prints the text. The next `spec-roadmap run` continues from the step after it. | a human re-runs |

The next step starts only when the one before it is done. The progress is
recorded per step in the roadmap state file. A re-run continues from the first
step not done, and each step checks GitHub, not the state file, to decide
whether it is done.

### What is not in v1, on purpose

- **`run: <command>`**, the runner running a shell command after a deploy (for
  example the migration report). Post-deploy tasks need production
  credentials. Phases have none by design: no network egress and no tokens.
  Running such a command means the runner executing, with your shell's
  credentials, a command written into a file. v1 uses `pause` there instead. If
  you want `run` later, it is a separate decision (see question 3).
- **The tasks ticking themselves after a deploy.** v1 leaves live-verification
  tasks to the human at the `pause`, or to a later implement pass once whatever
  they waited on exists.

## Approval

`spec-roadmap approve-merge-plan <slug>` prints the plan as a numbered list,
with each PR's title and its repo's default branch, asks for confirmation,
and records the plan's sha256 in the roadmap state. Before every step the
runner compares the plan's current hash with the recorded one. If they
differ, it stops with "the merge plan changed since it was approved: re-run
approve-merge-plan". Nothing is merged on an unapproved or changed plan.

What this does and doesn't protect against: it stops a phase that edits the
roadmap file from changing what gets merged. It does not stop an agent that
has a shell from running the approve command. That is the same limit as
today's gate, which a supervising agent could also bypass by calling `gh`
directly. The defence is that nothing in the pipeline's prompts ever runs or
suggests the approve command, and the README says it is for humans.

## Stops

The plan stops (exit 2, the entry stays `awaiting_merge`, and the next run
resumes at the same step) when:

- a PR in a `merge` step is red, pending past the timeout, conflicting, closed
  without merging, or refused by branch protection;
- a deploy run fails, is cancelled, or doesn't appear or finish within
  `timeout_minutes`;
- GitHub is unreachable (using the 0.7.1 retry and its own verdict);
- the plan's hash differs from the approved one;
- review.md for the entry is not clean. This is checked once, before step 1,
  as today.

It never skips a step and never reorders one.

## Decisions

The owner left the tactics to us, given they serve the project's strategy that
merging is decided by fixed conditions in code, never by a model's judgement.

1. **The gate.** `approve-merge-plan` refuses without an interactive terminal
   and needs the entry's name typed back. A phase (`claude -p`) has no terminal,
   and an agent piping "y" gets none either. An agent able to fake a terminal
   could still get past it; that is the same limit as an agent calling
   `gh pr merge` itself.
2. **Stacked squash merges.** The automatic restack, with one change from the
   measured procedure. It merges **A's merge commit**, not the base's tip. With
   `-s ours`, merging the tip would silently drop anything others landed on the
   base after A. The two proofs are checked on real objects in a scratch bare
   repository, and the merge commit is made with `git commit-tree`, so nothing
   is checked out. It pushes only as a fast-forward, and it retargets B when B
   pointed at A's branch.
3. **`run` steps.** Not in v1, and refused by the validator by name. A `pause`
   covers them.
4. **Scope.** Built now, for the roadmap's next entries.

Also added during the build: `--match-head-commit` on every merge, so the commit
merged is the one whose checks were read; and a PR that reads as "accepted but
not merged" (a merge queue) stops instead of being treated as merged.

## Questions as asked

1. **Who writes the plan?** I propose the human, or an agent drafting it into
   the roadmap file for the human to approve with `approve-merge-plan`. Is the
   approve command enough of a gate, or do you want it to need something an
   agent can't do, such as a TTY confirmation?
2. **Stacked PRs and squash merges.** After A (#740) is squash-merged, B
   (#737) still carries A's original commits, and GitHub usually reports it as
   conflicting or with a diff full of A. There are three ways to handle that:
   - require `"merge_method": "merge"` for a stacked plan;
   - have the runner retarget each stacked PR to the base and rebase it, which
     rewrites history on a branch;
   - add a `pause` after each stacked merge.

   There is now a fourth, measured on tonight's chain. After #740 (A) was
   squash-merged, GitHub's update-branch on #737 (B) returned 422 CONFLICT. What
   resolved it, with no history rewritten:
   1. prove that main's tree equals A's head tree (the squash landed A exactly);
   2. prove that A's head is an ancestor of B;
   3. in a scratch clone, `git merge -s ours origin/main` on B;
   4. push only if B's tree is unchanged by that merge.

   The result was a merge commit with an identical tree. The two proofs make it
   safe: `-s ours` discards main's side, so it is correct only when main holds
   nothing A didn't. The runner can check both proofs mechanically, and stop
   when either fails.

   My recommendation changes to this fourth option, as an automatic
   `restack` the runner does after merging a stacked PR's parent. It keeps
   squash merges, adds only a merge commit, and pushes nothing that changes a
   tree. Requiring `merge` commits stays the fallback for repositories that
   want no runner-made commits.
3. **`run` steps.** Do you want the runner to ever execute a declared command
   with your credentials after a deploy (v2)? If not, `pause` is the whole
   answer. If yes, each `run` step must also declare the identity it runs as.
   Measured: T073's migration report reads a route only a system admin can
   read, so the M2M token the chain had gets a 403. A command run as "whatever
   credentials the shell has" would fail there, or succeed as someone it
   shouldn't.
4. **Scope.** This is about 300 lines plus tests, roughly the size of the CI
   wait. It would not be ready for spec 550's chain, which is due within the
   hour. Should it target the next entries of this roadmap, or wait until the
   answers above are settled?
