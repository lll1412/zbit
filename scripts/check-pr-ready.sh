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

PR_JSON="$(gh pr view "$PR_NUM" --json number,title,state,headRefOid,url)"
CHECKS_JSON="$(gh pr checks "$PR_NUM" --json name,bucket,state,link)"
ISSUE_COMMENTS_JSON="$(gh api "repos/$REPO/issues/$PR_NUM/comments?per_page=100")"
REVIEW_COMMENTS_JSON="$(gh api "repos/$REPO/pulls/$PR_NUM/comments?per_page=100")"
REVIEWS_JSON="$(gh api "repos/$REPO/pulls/$PR_NUM/reviews?per_page=100")"
THREADS_JSON="$(gh api graphql \
    -F owner="$OWNER" \
    -F name="$NAME" \
    -F pr="$PR_NUM" \
    -f query='query($owner:String!,$name:String!,$pr:Int!){repository(owner:$owner,name:$name){pullRequest(number:$pr){reviewThreads(first:100){nodes{isResolved isOutdated path line comments(first:10){nodes{author{login} body}}}}}}}' \
)"

python3 - "$ALLOW_NO_CODEX" "$PR_JSON" "$CHECKS_JSON" "$ISSUE_COMMENTS_JSON" "$REVIEW_COMMENTS_JSON" "$REVIEWS_JSON" "$THREADS_JSON" <<'PY'
import json
import re
import sys

allow_no_codex = sys.argv[1] == "1"
pr = json.loads(sys.argv[2])
checks = json.loads(sys.argv[3])
issue_comments = json.loads(sys.argv[4])
review_comments = json.loads(sys.argv[5])
reviews = json.loads(sys.argv[6])
threads_resp = json.loads(sys.argv[7])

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

def is_codex_bot(login):
    return (login or "").startswith("chatgpt-codex-connector")

# Inspect Codex summary state comment
codex_state = None
for cm in issue_comments:
    login = (cm.get("author") or {}).get("login") or (cm.get("user") or {}).get("login")
    if not is_codex_bot(login):
        continue
    m = re.search(r"codex-review-state:v1\s+(\{.*?\})\s*-->", cm.get("body", ""))
    if m:
        codex_state = json.loads(m.group(1))

# Also inspect inline review threads (GraphQL)
threads = (
    threads_resp.get("data", {})
    .get("repository", {})
    .get("pullRequest", {})
    .get("reviewThreads", {})
    .get("nodes", [])
)
unresolved_threads = [t for t in threads if not t.get("isResolved")]
for t in unresolved_threads:
    nodes = (t.get("comments") or {}).get("nodes") or []
    first = nodes[0] if nodes else {}
    author = (first.get("author") or {}).get("login", "reviewer")
    snippet = " ".join((first.get("body") or "").splitlines())[:160]
    errors.append(f"Unresolved review thread ({author}) at {t.get('path')}:{t.get('line')}: {snippet}")

codex_inline_comments = [
    c for c in review_comments
    if is_codex_bot((c.get("user") or {}).get("login"))
    and c.get("commit_id") == head_sha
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
    # Check if Codex left a thumbs-up reaction / clean review receipt on HEAD commit
    clean_receipt = any(
        is_codex_bot((r.get("user") or {}).get("login"))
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
