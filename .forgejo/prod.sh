#!/bin/sh
# Rebuild the prod branch from a stack file, in the current repo.
# Usage: prod.sh <stack file>. Stops at the first branch that does not merge cleanly.
set -eu
stack() { sed -e 's/#.*//' -e 's/[[:space:]]*$//' "$1"; }
base=$(stack "$1" | awk '$1=="base:"{print $2}')
branches=$(stack "$1" | grep -vE '^$|^[a-z]+:')
git checkout -q -B prod "origin/$base"
for b in $branches; do
  if ! git merge -q --no-ff --no-edit -m "Merge $b into prod" "origin/$b"; then
    echo "$b does not merge onto $base (conflicts: $(git diff --name-only --diff-filter=U | tr '\n' ' '))"
    git merge --abort
    exit 1
  fi
done
echo "prod = $base + $(echo "$branches" | wc -l | tr -d ' ') branches"
