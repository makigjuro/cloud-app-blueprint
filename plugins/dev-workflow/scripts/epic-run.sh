#!/usr/bin/env bash
# State for /run-epic, plus the Stop hook that keeps the session going until every
# task of the epic has a PR.
#
#   epic-run.sh start <epic> [max-stalls]   begin a run (default max-stalls: 8)
#   epic-run.sh pause "<reason>"            let the session stop (task blocked, needs the user)
#   epic-run.sh resume                      clear a pause
#   epic-run.sh stop                        end the run
#   epic-run.sh status                      print the state and remaining tasks
#   epic-run.sh hook                        Stop hook entry point (reads hook JSON on stdin)
#
# The state lives in the git common dir, so it never dirties the working tree and is
# shared by worktrees. The first session whose Stop hook sees a new run claims it;
# other sessions in the same repo are never blocked.
#
# A task counts as done when its sub-issue is closed or a PR exists (open or merged)
# whose head branch contains "/<issue>-". The hook gives up after max-stalls stops in
# a row with no task finished in between, so a stuck run can't loop forever.

set -euo pipefail

CMD="${1:-status}"

if [[ "$CMD" == "hook" ]]; then
  INPUT=$(cat)
  if ! command -v jq &>/dev/null; then exit 0; fi
  CWD=$(echo "$INPUT" | jq -r '.cwd // empty')
  SESSION=$(echo "$INPUT" | jq -r '.session_id // empty')
  cd "${CWD:-${CLAUDE_PROJECT_DIR:-.}}" 2>/dev/null || exit 0
fi

GIT_DIR=$(git rev-parse --git-common-dir 2>/dev/null) || { [[ "$CMD" == "hook" ]] && exit 0; echo "not a git repo" >&2; exit 1; }
STATE="$GIT_DIR/claude-epic-run.json"

remaining_tasks() {
  local epic="$1" open prs
  open=$(gh api "repos/{owner}/{repo}/issues/${epic}/sub_issues?per_page=100" \
    --jq '.[] | select(.state=="open") | .number') || return 1
  prs=$(gh pr list --state all --limit 300 --json headRefName,state \
    --jq '.[] | select(.state != "CLOSED") | .headRefName') || return 1
  local n
  for n in $open; do
    if ! grep -q "/${n}-" <<<"$prs"; then echo "$n"; fi
  done
}

case "$CMD" in
  start)
    EPIC="${2:?usage: epic-run.sh start <epic> [max-stalls]}"
    MAX="${3:-8}"
    TOTAL=$(gh api "repos/{owner}/{repo}/issues/${EPIC}" --jq '.sub_issues_summary.total')
    if [[ "${TOTAL:-0}" == "0" ]]; then
      echo "Epic #$EPIC has no sub-issues. Link its tasks as sub-issues first (see /create-tasks)." >&2
      exit 1
    fi
    jq -n --argjson epic "$EPIC" --argjson max "$MAX" \
      '{epic: $epic, session: null, blocks: 0, maxBlocks: $max, lastLeft: null, paused: false, pauseReason: null}' >"$STATE"
    echo "Epic run started for #$EPIC (state: $STATE)"
    ;;
  pause)
    [[ -f "$STATE" ]] || { echo "no epic run"; exit 0; }
    jq --arg r "${2:-blocked}" '.paused = true | .pauseReason = $r' "$STATE" >"$STATE.tmp" && mv "$STATE.tmp" "$STATE"
    echo "Epic run paused: ${2:-blocked}"
    ;;
  resume)
    [[ -f "$STATE" ]] || { echo "no epic run"; exit 0; }
    jq '.paused = false | .pauseReason = null | .blocks = 0' "$STATE" >"$STATE.tmp" && mv "$STATE.tmp" "$STATE"
    echo "Epic run resumed"
    ;;
  stop)
    rm -f "$STATE" "$STATE.tmp"
    echo "Epic run ended"
    ;;
  status)
    [[ -f "$STATE" ]] || { echo "no epic run"; exit 0; }
    cat "$STATE"
    echo "Remaining tasks without a PR: $(remaining_tasks "$(jq -r .epic "$STATE")" | tr '\n' ' ')"
    ;;
  hook)
    [[ -f "$STATE" ]] || exit 0
    [[ "$(jq -r .paused "$STATE")" == "true" ]] && exit 0

    OWNER=$(jq -r '.session // empty' "$STATE")
    if [[ -z "$OWNER" && -n "$SESSION" ]]; then
      jq --arg s "$SESSION" '.session = $s' "$STATE" >"$STATE.tmp" && mv "$STATE.tmp" "$STATE"
    elif [[ -n "$OWNER" && "$OWNER" != "$SESSION" ]]; then
      exit 0
    fi

    EPIC=$(jq -r .epic "$STATE")
    if ! LEFT=$(remaining_tasks "$EPIC"); then
      jq -n --arg m "Epic #$EPIC: couldn't read the epic's tasks from GitHub, so the session may stop." '{systemMessage: $m}'
      exit 0
    fi

    if [[ -z "$LEFT" ]]; then
      rm -f "$STATE"
      jq -n --arg m "Epic #$EPIC: every task has a PR. Epic run finished." '{systemMessage: $m}'
      exit 0
    fi

    COUNT=$(echo "$LEFT" | wc -l | tr -d ' ')
    LAST=$(jq -r '.lastLeft // empty' "$STATE")
    if [[ -n "$LAST" ]] && (( COUNT < LAST )); then
      jq '.blocks = 0' "$STATE" >"$STATE.tmp" && mv "$STATE.tmp" "$STATE"
    fi
    jq --argjson c "$COUNT" '.lastLeft = $c' "$STATE" >"$STATE.tmp" && mv "$STATE.tmp" "$STATE"

    BLOCKS=$(jq -r .blocks "$STATE")
    MAX=$(jq -r .maxBlocks "$STATE")
    if (( BLOCKS >= MAX )); then
      jq -n --arg m "Epic #$EPIC: no task finished in the last $MAX continuations; letting the session stop. Resume with: epic-run.sh resume" '{systemMessage: $m}'
      exit 0
    fi
    jq '.blocks += 1' "$STATE" >"$STATE.tmp" && mv "$STATE.tmp" "$STATE"

    SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/epic-run.sh"
    LIST=$(echo "$LEFT" | sed 's/^/#/' | paste -sd ' ' -)
    NEXT=$(echo "$LEFT" | head -1)
    jq -n --arg r "Epic #$EPIC is not finished: tasks without a PR: $LIST. Continue /run-epic with #$NEXT (stack it on the previous task's branch). If a task is truly blocked and needs the user, run: \"$SELF\" pause \"<reason>\", then explain why to the user." \
      '{decision: "block", reason: $r}'
    ;;
  *)
    echo "unknown command: $CMD" >&2
    exit 1
    ;;
esac
