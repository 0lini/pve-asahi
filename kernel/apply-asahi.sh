#!/bin/bash
# Apply the Asahi downstream delta on top of the Proxmox patch queue.
# Each first-parent commit of the Asahi tag becomes one commit:
#   merges of bits/* topic branches are squashed (cherry-pick -m 1), plain commits are picked as-is.
# usage: apply-asahi.sh <upstream-base-tag> <asahi-tag>     e.g. v7.3.10 asahi-7.3.10-1
set -u
base=$1; tag=$2
# resume support: finish a conflicted pick (after 'git add'), skip what is already applied
if [ -f .git/ASAHI_MSG ]; then
    [ -z "$(git diff --name-only --diff-filter=U)" ] || { echo "unresolved conflicts remain"; exit 1; }
    git commit -q -F .git/ASAHI_MSG && rm -f .git/ASAHI_MSG && echo "ok (resolved): $(git log -1 --format=%s)"
fi
applied=$(git log --format=%B -n 2000 | sed -n 's/^(merge commit \([0-9a-f]\{40\}\)).*/\1/p; s/^(cherry picked from commit \([0-9a-f]\{40\}\),.*/\1/p')
for c in $(git rev-list --reverse --first-parent "$base..$tag"); do
    grep -q "$c" <<<"$applied" && continue
    subj=$(git log -1 --format=%s "$c")
    if [ "$(git rev-list --count --parents -n1 "$c" | wc -w)" ] && [ "$(git log -1 --format=%P "$c" | wc -w)" -gt 1 ]; then
        topic=$(sed -n "s/^Merge branch '\(.*\)' into .*/\1/p" <<<"$subj")
        git cherry-pick -m 1 --no-commit "$c" >/dev/null 2>&1; rc=$?
        msg="asahi: ${topic:-$subj}

Squashed topic branch '${topic}' from $tag
(merge commit $c).

Gbp-Pq: Topic asahi"
    else
        git cherry-pick --no-commit "$c" >/dev/null 2>&1; rc=$?
        msg="$(git log -1 --format=%B "$c")

(cherry picked from commit $c, $tag)
Gbp-Pq: Topic asahi"
    fi
    if [ $rc -ne 0 ] || [ -n "$(git diff --name-only --diff-filter=U)" ]; then
        echo "CONFLICT in $c ($subj):"; git diff --name-only --diff-filter=U
        printf '%s\n' "$msg" > .git/ASAHI_MSG
        exit 1
    fi
    if git diff --cached --quiet; then echo "empty: $subj"; continue; fi
    git commit -q --author="$(git log -1 --format='%an <%ae>' "$c")" --date="$(git log -1 --format=%aD "$c")" -m "$msg"
    echo "ok: $(git log -1 --format=%s)"
done
