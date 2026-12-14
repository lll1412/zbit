#!/bin/sh
set -eu

if [ "$#" -lt 1 ] || [ "$1" = "-h" ] || [ "$1" = "--help" ]; then
    echo "Usage: sh scripts/check-pr-ready.sh <PR_NUMBER> [--allow-no-codex]"
    echo "Mandatory pre-merge gate: verifies all CI checks pass, Codex review completed on head commit, and 0 unresolved findings/threads remain."
    exit 2
fi

PR_NUM="$1"
ALLOW_NO_CODEX=0
if [ "${2:-}" = "--allow-no-codex" ]; then
    ALLOW_NO_CODEX=1
fi

REPO="$(gh repo view --json nameWithOwner --jq .nameWithOwner)"
OWNER="${REPO%%/*}"
NAME="${REPO#*/}"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

gh pr view "$PR_NUM" --json number,title,state,headRefOid,url > "$TMP_DIR/pr.json"
gh pr checks "$PR_NUM" --json name,bucket,state,link > "$TMP_DIR/checks.json"
gh api --paginate --slurp "repos/$REPO/issues/$PR_NUM/comments?per_page=100" > "$TMP_DIR/issue_comments.json"
gh api --paginate --slurp "repos/$REPO/pulls/$PR_NUM/comments?per_page=100" > "$TMP_DIR/review_comments.json"
gh api --paginate --slurp "repos/$REPO/pulls/$PR_NUM/reviews?per_page=100" > "$TMP_DIR/reviews.json"
gh api graphql --paginate --slurp \
    -F owner="$OWNER" \
    -F name="$NAME" \
    -F pr="$PR_NUM" \
    -f query='query($owner:String!,$name:String!,$pr:Int!,$endCursor:String){repository(owner:$owner,name:$name){pullRequest(number:$pr){reviewThreads(first:100,after:$endCursor){nodes{isResolved isOutdated path line comments(first:100){nodes{databaseId author{login} body}}} pageInfo{hasNextPage endCursor}}}}}' \
    > "$TMP_DIR/threads.json"

python3 - "$ALLOW_NO_CODEX" "$TMP_DIR" <<'PY'
import json
import os
import re
import sys


def load_json(tmp_dir, name):
    with open(os.path.join(tmp_dir, name), "r", encoding="utf-8") as f:
        return json.load(f)


def flatten_pages(raw_pages):
    out = []
    for entry in raw_pages:
        if isinstance(entry, list):
            out.extend(entry)
        elif isinstance(entry, dict):
            out.append(entry)
    return out


def is_codex_bot(actor):
    if not isinstance(actor, dict):
        return False
    login = actor.get("login")
    if login not in ("chatgpt-codex-connector", "chatgpt-codex-connector[bot]"):
        return False
    actor_type = actor.get("type")
    if actor_type is not None and actor_type != "Bot":
        return False
    return True


allow_no_codex = sys.argv[1] == "1"
tmp_dir = sys.argv[2]

pr = load_json(tmp_dir, "pr.json")
checks = load_json(tmp_dir, "checks.json")
issue_comments = flatten_pages(load_json(tmp_dir, "issue_comments.json"))
review_comments = flatten_pages(load_json(tmp_dir, "review_comments.json"))
reviews = flatten_pages(load_json(tmp_dir, "reviews.json"))
thread_pages = flatten_pages(load_json(tmp_dir, "threads.json"))

head_sha = pr["headRefOid"]
print(f"PR #{pr['number']}: {pr['title']} ({pr['state']} @ {head_sha[:7]})")
print(f"URL: {pr['url']}")

errors = []
if pr["state"] != "OPEN":
    errors.append(f"PR state is {pr['state']}, expected OPEN")

if not checks:
    errors.append("No CI status checks reported yet")
else:
    bad_checks = [c for c in checks if c.get("bucket") != "pass"]
    print(f"CI checks: {len(checks) - len(bad_checks)}/{len(checks)} passing")
    for c in bad_checks:
        errors.append(f"CI check not passing: {c.get('name')} (bucket={c.get('bucket')}, state={c.get('state')})")

# Inspect exact Codex bot summary state comment
codex_state = None
for cm in issue_comments:
    actor = cm.get("author") or cm.get("user")
    if not is_codex_bot(actor):
        continue
    m = re.search(r"codex-review-state:v1\s+(\{.*?\})\s*-->", cm.get("body", ""))
    if m:
        codex_state = json.loads(m.group(1))

# Aggregate every GraphQL review-thread page and map resolved comment IDs
threads = []
for page in thread_pages:
    nodes = (
        page.get("data", {})
        .get("repository", {})
        .get("pullRequest", {})
        .get("reviewThreads", {})
        .get("nodes", [])
    )
    threads.extend(nodes)

resolved_comment_ids = set()
unresolved_threads = []
for t in threads:
    nodes = (t.get("comments") or {}).get("nodes") or []
    if t.get("isResolved"):
        for c in nodes:
            if c.get("databaseId") is not None:
                resolved_comment_ids.add(c.get("databaseId"))
    else:
        unresolved_threads.append((t, nodes))

for t, nodes in unresolved_threads:
    first = nodes[0] if nodes else {}
    author = (first.get("author") or {}).get("login", "reviewer")
    snippet = " ".join((first.get("body") or "").splitlines())[:160]
    errors.append(f"Unresolved review thread ({author}) at {t.get('path')}:{t.get('line')}: {snippet}")

codex_inline_comments = [
    c for c in review_comments
    if is_codex_bot(c.get("user"))
    and c.get("commit_id") == head_sha
    and c.get("id") not in resolved_comment_ids
]
for c in codex_inline_comments:
    line = c.get("line") or c.get("original_line")
    snippet = " ".join((c.get("body") or "").splitlines())[:160]
    errors.append(f"Codex inline finding on HEAD commit {head_sha[:7]} at {c.get('path')}:{line}: {snippet}")

# Check Codex connector completion on current HEAD commit
if codex_state is not None:
    cr = codex_state.get("code_review") or {}
    status = cr.get("status")
    rev_sha = cr.get("commit_sha")
    unresolved = cr.get("has_unresolved_findings")
    has_any = cr.get("has_any_findings")
    print(f"Codex state: status={status} commit={(rev_sha or '')[:7]} has_any_findings={has_any} has_unresolved_findings={unresolved}")
    if status != "completed":
        errors.append(f"Codex review has not completed yet (status={status})")
    if rev_sha != head_sha:
        errors.append(f"Codex review is for older commit {(rev_sha or 'none')[:7]}, not HEAD {head_sha[:7]} (comment '@codex review' or wait)")
    if unresolved:
        errors.append("Codex reports has_unresolved_findings=true on PR")
else:
    clean_receipt = any(
        is_codex_bot(r.get("user"))
        and r.get("commit_id") == head_sha
        for r in reviews
    ) and not codex_inline_comments
    if not clean_receipt and not allow_no_codex:
        errors.append("No Codex review status found for this PR (wait for chatgpt-codex-connector or pass --allow-no-codex if bot is offline)")

if errors:
    print("\nBLOCKED: PR is NOT ready to merge:")
    for e in errors:
        print(f"  - {e}")
    sys.exit(1)

print("\nREADY TO MERGE: All CI checks passed, Codex review completed cleanly on HEAD, and 0 unresolved review threads remain.")
PY
