#!/usr/bin/env bash
# Print the branch the current branch should be compared with and PR'd into.
#
# A stacked branch records its parent in git config (set by /start-work --base):
#   git config branch.<branch>.stackParent <parent>
# Once the parent is merged and deleted on origin, the base falls back to main,
# which is also the answer for every branch that isn't stacked.
#
# Usage: BASE=$("${CLAUDE_PLUGIN_ROOT}/scripts/stack-base.sh" [branch])

set -euo pipefail

BRANCH="${1:-$(git branch --show-current)}"
DEFAULT=$(git symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null | sed 's#^origin/##' || true)
DEFAULT="${DEFAULT:-main}"

PARENT=$(git config --get "branch.${BRANCH}.stackParent" 2>/dev/null || true)

if [[ -n "$PARENT" && "$PARENT" != "$DEFAULT" ]] \
  && git ls-remote --exit-code --heads origin "$PARENT" >/dev/null 2>&1; then
  echo "$PARENT"
else
  echo "$DEFAULT"
fi
