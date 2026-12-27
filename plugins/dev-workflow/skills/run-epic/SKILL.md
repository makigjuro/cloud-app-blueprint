---
name: run-epic
description: Work through a whole GitHub epic unattended -- each task sub-issue in order, each on a branch stacked on the previous one, each with its own PR into the branch below it -- and keep going until every task has a PR. Use whenever the user sets a goal as an epic and wants all its tasks done, says "do the whole epic", "work through the epic", "stacked PRs for each task", or passes an epic number to finish. Also restacks the branches after the bottom PR is merged.
allowed-tools: Bash, Read, Glob, Grep, Edit, Write, Agent, Skill, Workflow
user-invocable: true
argument-hint: "{epic-number} [--max-stalls N] | --restack {epic-number}"
---

# Run Epic

Turn one goal (an epic issue) into a stack of PRs, one per task, without stopping between tasks:

```
main <- {user}/101-task-a <- {user}/102-task-b <- {user}/103-task-c
        PR base: main        PR base: 101          PR base: 102
```

Each task builds on the code of the task before it, so later tasks can use what earlier ones added, and each PR shows only its own task's diff. The person reviews and merges the stack bottom-up; this skill never merges.

## Arguments

- `{epic}` -- the epic issue number (required)
- `--max-stalls N` -- how many times the Stop hook may push the session on without a task getting its PR before it lets the session stop (default 8)
- `--restack {epic}` -- don't implement anything; rebase the remaining stack onto `main` after a merge (see Restacking)

## How the session keeps going

The plugin's Stop hook (`scripts/epic-run.sh hook`) blocks the session from ending while a run is active and some open task sub-issue has no PR yet, and tells you which task is next. That is what makes the run unattended, so start the run before the first task and don't end it early. The run state lives in the git common dir (`.git/claude-epic-run.json`), so it never dirties the tree, and only the session that started the run is held.

If a task is truly blocked -- it needs a decision only the user can make, credentials you don't have, or another team's change -- pause the run instead of guessing, then explain:

```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/epic-run.sh" pause "#102 needs a decision on X"
```

## Process

### 1. Pre-flight

```bash
git status --short                      # must be clean; ask the user to commit or stash otherwise
gh auth status
gh issue view {epic} --json number,title,body,state
gh api "repos/{owner}/{repo}/issues/{epic}/sub_issues?per_page=100" \
  --jq '.[] | {number, title, state}'
gh pr list --state all --limit 300 --json number,headRefName,state,baseRefName
```

The tasks are the epic's sub-issues, in their sub-issue order -- that order is the stack order. If the epic has no sub-issues (older epics list tasks only as `- [ ] #N` links in the body), link them first, in the body's order, so the hook can see them:

```bash
ID=$(gh api "repos/{owner}/{repo}/issues/{task}" --jq .id)
gh api -X POST "repos/{owner}/{repo}/issues/{epic}/sub_issues" -F sub_issue_id="$ID"
```

Work out where to resume. A task is **done** if its issue is closed or a PR (open or merged) exists whose head branch contains `/{task}-`. The **parent** of the first task still to do is the head branch of the last done task whose PR is still open; if there is none, it's `main`.

Show the plan before starting:

```
## Epic #{epic}: {title}
| # | Task | Status | Branch / PR |
|---|------|--------|-------------|
| 1 | #101 {title} | PR #201 open | {user}/101-... |
| 2 | #102 {title} | next (base: {user}/101-...) | |
| 3 | #103 {title} | to do | |
```

### 2. Start the run

```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/epic-run.sh" start {epic} {max-stalls:-8}
```

### 3. For each remaining task, in order

1. **Branch from the parent:** run `/dev-workflow:start-work {task} --base {parent}`. It branches from `origin/{parent}` and records the parent in `branch.<name>.stackParent`, which `/complete-task` and `/create-pr` read to diff against and PR into the right base.
2. **Implement** the task as `/start-work` describes, with logical commits. Read the epic's acceptance criteria too, not only the task's, so the task fits the goal.
3. **Complete:** run `/dev-workflow:complete-task {task}` (or `/cloud-infra:complete-infra` for infra-only tasks). The PR targets the parent branch. During an epic run, fix confirmed review findings without asking (the person asked for an unattended run), still within the 3-iteration limit; if findings remain after that, pause the run.
4. **Mark the stack in the PR body**, so a reviewer sees where it sits:
   ```bash
   gh pr edit {pr} --body "$(gh pr view {pr} --json body --jq .body)

   Part of epic #{epic} -- stacked on #{parent-pr} (merge that first)."
   ```
   Leave out "stacked on" for the bottom PR.
5. **Never merge.** The person merges.
6. **Move on:** the parent for the next task is this task's branch. Go straight to the next task; don't stop to report between tasks.

If the user pushes review feedback onto a lower PR while you are higher in the stack, finish the current task first, then restack (below) so every branch above it picks the fix up.

### 4. Follow-ups

Collect anything deferred across all tasks -- review suggestions not fixed, known limits -- and file them together as **one** issue for the epic ("follow-ups from epic #{epic}"), linked from the epic. Before deferring anything, ask whether it can just be done in the current task; usually it can.

### 5. Finish

The hook ends the run itself once every task has a PR. End it explicitly too if you stop for any other reason:

```bash
"${CLAUDE_PLUGIN_ROOT}/scripts/epic-run.sh" stop
```

Report:

```
## Epic #{epic} -- stack ready for review

| Order | Task | PR | Base | Checks |
|-------|------|----|------|--------|
| 1 | #101 {title} | #201 | main | pass |
| 2 | #102 {title} | #202 | #201 | pending |

Follow-ups: #{n} (or none)

Merge bottom-up (#201 first) with a rebase merge, after `gh pr checks` is green on it.
After each merge, run `/run-epic --restack {epic}` so the next PR moves onto main and its CI runs.
```

## Restacking

After the bottom PR is merged (rebase merge) and its branch deleted, GitHub retargets the next PR to `main`, but its branch still contains the old commits, and a retarget alone doesn't start CI. Restack:

```bash
git fetch origin --prune
git branch -D {merged-branch}            # so --update-refs doesn't drag it along
# the top branch of the remaining stack
git checkout {top-branch}
git rebase --update-refs origin/main     # rebases every branch below it in the same pass
```

Rebase merges keep each commit's patch, so git drops the already-merged commits on its own. If the bottom PR was changed during review, the old commits differ from what landed; when the rebase stops on them, `git rebase --skip` the ones that are already on main and resolve real conflicts.

Then clear the merged parent from the new bottom branch, and push every remaining branch:

```bash
git config --unset branch.{new-bottom}.stackParent
git push --force-with-lease origin {branch-1} {branch-2} ...
```

The push re-runs CI on each PR. Pushing rewritten stacked branches with `--force-with-lease` is the one force-push this workflow uses; never force-push `main`.

## When NOT to use

- A single task -- use `/start-work` and `/complete-task`
- Tasks that are independent and could merge in any order -- separate PRs from `main` are simpler than a stack

## Checklist

- [ ] Every task is a sub-issue of the epic, in stack order
- [ ] The run was started before the first task, and stopped or finished at the end
- [ ] Each PR's base is the previous task's branch (bottom one: `main`)
- [ ] Each PR says which epic it belongs to and which PR it is stacked on
- [ ] Nothing merged by Claude
- [ ] Deferred items filed as one follow-up issue

## Related Skills

- `/dev-workflow:create-tasks` -- creates the epic and links the tasks as sub-issues
- `/dev-workflow:start-work` -- `--base` for stacking
- `/dev-workflow:complete-task`, `/dev-workflow:create-pr` -- stack-aware base
- `/dev-workflow:git-conventions` -- branch and commit format
