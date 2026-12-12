#!/usr/bin/env sh
# Verify that zbit version strings match across build.zig.zon, src/main.zig, and src/tui/render.zig.
# Usage: ./scripts/check-version.sh [vX.Y.Z]

set -eu

ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
ZON_VER="$(sed -n 's/.*\.version = "\([^"]*\)".*/\1/p' "$ROOT_DIR/build.zig.zon" | head -n 1)"
MAIN_VER="$(sed -n 's/^pub const ZBIT_VERSION: \[\]const u8 = "\([^"]*\)";/\1/p' "$ROOT_DIR/src/main.zig" | head -n 1)"
EXT_VER="$(sed -n 's/^pub const ZBIT_VERSION: \[\]const u8 = "\([^"]*\)";/\1/p' "$ROOT_DIR/src/ext.zig" | head -n 1)"
TUI_VER="$(sed -n 's/.*state\.chrome\.version() else "\([^"]*\)".*/\1/p' "$ROOT_DIR/src/tui/render.zig" | head -n 1)"
if [ -z "$TUI_VER" ]; then
    TUI_VER="$(sed -n 's/.*Engine   zbit \([^ ({]*\) (.*/\1/p' "$ROOT_DIR/src/tui/render.zig" | head -n 1)"
fi

if [ -z "$ZON_VER" ] || [ -z "$MAIN_VER" ] || [ -z "$EXT_VER" ] || [ -z "$TUI_VER" ]; then
    echo "check-version: failed to extract version (zon='$ZON_VER', main='$MAIN_VER', ext='$EXT_VER', tui='$TUI_VER')" >&2
    exit 1
fi

case "$ZON_VER" in
    *[!0-9.]*|""|*..*|.*|*.)
        echo "check-version: invalid semver '$ZON_VER' in build.zig.zon" >&2
        exit 1
        ;;
esac

if [ "$ZON_VER" != "$MAIN_VER" ] || [ "$ZON_VER" != "$EXT_VER" ] || [ "$ZON_VER" != "$TUI_VER" ]; then
    echo "check-version: version mismatch: build.zig.zon=$ZON_VER, src/main.zig=$MAIN_VER, src/ext.zig=$EXT_VER, src/tui/render.zig=$TUI_VER" >&2
    exit 1
fi

if [ "$#" -ge 1 ] && [ -n "$1" ]; then
    EXPECTED="${1#v}"
    EXPECTED="${EXPECTED#V}"
    if [ "$EXPECTED" != "$ZON_VER" ]; then
        echo "check-version: tag '$1' ($EXPECTED) does not match source version '$ZON_VER'" >&2
        exit 1
    fi
fi

echo "check-version OK: $ZON_VER"
