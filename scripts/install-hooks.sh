#!/usr/bin/env sh
# Install local git hooks (pre-commit, commit-msg, pre-push) for zbit development.

set -eu

ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
HOOKS_DIR="$ROOT_DIR/.git/hooks"

if [ ! -d "$HOOKS_DIR" ]; then
    echo "install-hooks: $HOOKS_DIR not found (are you inside the git repo?)" >&2
    exit 1
fi

cat > "$HOOKS_DIR/pre-commit" <<'EOF'
#!/usr/bin/env sh
set -eu

ROOT_DIR="$(git rev-parse --show-toplevel)"
cd "$ROOT_DIR"

AUTHOR_NAME="${GIT_AUTHOR_NAME:-$(git config user.name 2>/dev/null || true)}"
AUTHOR_EMAIL="${GIT_AUTHOR_EMAIL:-$(git config user.email 2>/dev/null || true)}"

if [ -z "$AUTHOR_NAME" ] || [ -z "$AUTHOR_EMAIL" ]; then
    echo "pre-commit: Git user.name and user.email must be set to the human developer." >&2
    echo "  Run: git config user.name \"<your-github-username>\" && git config user.email \"<your-github-email>\"" >&2
    echo "  Credit AI assistants using 'Co-authored-by:' trailers instead." >&2
    exit 1
fi

case "$AUTHOR_NAME" in
    zbit-integrator|codex|claude|antigravity)
        echo "pre-commit: invalid commit author '$AUTHOR_NAME'; set user.name to the human developer." >&2
        echo "  Credit AI assistants using 'Co-authored-by:' trailers instead." >&2
        exit 1
        ;;
esac

case "$AUTHOR_EMAIL" in
    *@local)
        echo "pre-commit: invalid placeholder email '$AUTHOR_EMAIL'; set user.email to the human developer." >&2
        echo "  Credit AI assistants using 'Co-authored-by:' trailers instead." >&2
        exit 1
        ;;
esac

if command -v zig >/dev/null 2>&1; then
    zig fmt --check src/ build.zig check_arch.zig
fi
sh "$ROOT_DIR/scripts/check-version.sh"
sh -n "$ROOT_DIR/install.sh" "$ROOT_DIR"/scripts/*.sh
EOF

cat > "$HOOKS_DIR/commit-msg" <<'EOF'
#!/usr/bin/env sh
set -eu

MSG_FILE="$1"
FIRST_LINE="$(head -n 1 "$MSG_FILE" | tr -d '\r')"

# Allow merge / revert auto-generated messages
case "$FIRST_LINE" in
    Merge\ *|Revert\ *|fixup!\ *|squash!\ *) exit 0 ;;
esac

if ! printf '%s\n' "$FIRST_LINE" | grep -Eq '^(feat|fix|refactor|perf|test|docs|ci|chore|build|revert)(\([a-z0-9._/-]+\))?!?: .+'; then
    echo "commit-msg: invalid Conventional Commit header:" >&2
    echo "  $FIRST_LINE" >&2
    echo "Expected: <type>(<scope>)[!]: <summary>" >&2
    echo "Allowed types: feat, fix, refactor, perf, test, docs, ci, chore, build, revert" >&2
    exit 1
fi
EOF

cat > "$HOOKS_DIR/pre-push" <<'EOF'
#!/usr/bin/env sh
set -eu

if [ "${ALLOW_MAIN_PUSH:-0}" = "1" ]; then
    exit 0
fi

while read -r local_ref local_sha remote_ref remote_sha; do
    if [ "$remote_ref" = "refs/heads/main" ]; then
        echo "pre-push: direct push to 'main' is blocked by local workflow guardrail." >&2
        echo "  Create a feature/fix branch and open a PR instead (see CONTRIBUTING.md)." >&2
        echo "  To explicitly override in exceptional maintenance cases: ALLOW_MAIN_PUSH=1 git push" >&2
        exit 1
    fi
done
EOF

chmod +x "$HOOKS_DIR/pre-commit" "$HOOKS_DIR/commit-msg" "$HOOKS_DIR/pre-push"
echo "Installed git hooks in $HOOKS_DIR (pre-commit, commit-msg, pre-push)"
