#!/usr/bin/env sh
# Installer for zbit (https://github.com/lll1412/zbit)
# Supports prebuilt GitHub Releases (both public and private repos via GITHUB_TOKEN / GH_TOKEN / gh CLI)
# and building from source via --from-source.

set -eu

ZBIT_REPO="${ZBIT_REPO:-lll1412/zbit}"
ZBIT_VERSION="${ZBIT_VERSION:-latest}"
ZBIT_INSTALL_DIR="${ZBIT_INSTALL_DIR:-$HOME/.local/bin}"
FROM_SOURCE=0

usage() {
    cat <<'EOF'
Usage: install.sh [OPTIONS]

Options:
  --version TAG     Install a specific release tag (default: latest)
  --dir PATH        Installation directory (default: ~/.local/bin)
  --repo OWNER/REPO GitHub repository slug (default: lll1412/zbit)
  --from-source     Clone and build ReleaseFast from source with zig 0.17.1
  -h, --help        Show this help message

Environment variables:
  ZBIT_REPO, ZBIT_VERSION, ZBIT_INSTALL_DIR
  GITHUB_TOKEN / GH_TOKEN (auto-falls back to `gh auth token` for private repos)
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --version)
            [ "$#" -ge 2 ] || { echo "install.sh: --version requires a value" >&2; exit 2; }
            ZBIT_VERSION="$2"
            shift 2
            ;;
        --dir)
            [ "$#" -ge 2 ] || { echo "install.sh: --dir requires a value" >&2; exit 2; }
            ZBIT_INSTALL_DIR="$2"
            shift 2
            ;;
        --repo)
            [ "$#" -ge 2 ] || { echo "install.sh: --repo requires a value" >&2; exit 2; }
            ZBIT_REPO="$2"
            shift 2
            ;;
        --from-source)
            FROM_SOURCE=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "install.sh: unknown option '$1'" >&2
            usage >&2
            exit 2
            ;;
    esac
done

detect_triple() {
    os_raw="$(uname -s)"
    arch_raw="$(uname -m)"
    case "$os_raw" in
        Linux) os="linux" ;;
        Darwin) os="macos" ;;
        *)
            echo "install.sh: unsupported OS '$os_raw'" >&2
            exit 1
            ;;
    esac
    case "$arch_raw" in
        x86_64|amd64) arch="x86_64" ;;
        aarch64|arm64) arch="aarch64" ;;
        *)
            echo "install.sh: unsupported architecture '$arch_raw'" >&2
            exit 1
            ;;
    esac
    printf '%s-%s\n' "$os" "$arch"
}

resolve_token() {
    if [ -n "${GITHUB_TOKEN:-}" ]; then
        printf '%s\n' "$GITHUB_TOKEN"
        return 0
    fi
    if [ -n "${GH_TOKEN:-}" ]; then
        printf '%s\n' "$GH_TOKEN"
        return 0
    fi
    if command -v gh >/dev/null 2>&1; then
        tok="$(gh auth token 2>/dev/null || true)"
        if [ -n "$tok" ]; then
            printf '%s\n' "$tok"
            return 0
        fi
    fi
    return 0
}

sha256_file() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print tolower($1)}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1" | awk '{print tolower($1)}'
    else
        echo "install.sh: missing sha256sum / shasum" >&2
        exit 1
    fi
}

parse_release_field() {
    json_file="$1"
    asset_name="$2"
    if command -v python3 >/dev/null 2>&1; then
        python3 - "$json_file" "$asset_name" <<'PY'
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as f:
    data = json.load(f)
tag = data.get("tag_name") or ""
asset_target = sys.argv[2]
asset_url = ""
sums_url = ""
for a in data.get("assets") or []:
    name = a.get("name") or ""
    u = a.get("url") or a.get("browser_download_url") or ""
    if name == asset_target:
        asset_url = u
    elif name in ("SHA256SUMS.txt", "SHA256SUMS"):
        sums_url = u
print(tag)
print(asset_url)
print(sums_url)
PY
    else
        awk -v target="$asset_name" '
        BEGIN { tag=""; asset_url=""; sums_url=""; in_assets=0; cur_url=""; cur_name=""; }
        {
            if (tag == "" && match($0, /"tag_name"[ \t]*:[ \t]*"[^"]+"/)) {
                s = substr($0, RSTART, RLENGTH);
                sub(/.*"tag_name"[ \t]*:[ \t]*"/, "", s);
                sub(/"$/, "", s);
                tag = s;
            }
            if ($0 ~ /"assets"[ \t]*:/) in_assets = 1;
            if (in_assets) {
                if (match($0, /"url"[ \t]*:[ \t]*"[^"]+"/)) {
                    s = substr($0, RSTART, RLENGTH);
                    sub(/.*"url"[ \t]*:[ \t]*"/, "", s);
                    sub(/"$/, "", s);
                    cur_url = s;
                }
                if (match($0, /"name"[ \t]*:[ \t]*"[^"]+"/)) {
                    s = substr($0, RSTART, RLENGTH);
                    sub(/.*"name"[ \t]*:[ \t]*"/, "", s);
                    sub(/"$/, "", s);
                    cur_name = s;
                    if (cur_name == target && cur_url != "") asset_url = cur_url;
                    if ((cur_name == "SHA256SUMS.txt" || cur_name == "SHA256SUMS") && cur_url != "") sums_url = cur_url;
                }
            }
        }
        END { print tag; print asset_url; print sums_url; }
        ' "$json_file"
    fi
}

install_binary_atomic() {
    src="$1"
    dst_dir="$2"
    mkdir -p "$dst_dir"
    tmp_dst="$dst_dir/.zbit.install.$$"
    cp "$src" "$tmp_dst"
    chmod 0755 "$tmp_dst"
    mv -f "$tmp_dst" "$dst_dir/zbit"
    if [ "$(uname -s)" = "Darwin" ] && command -v xattr >/dev/null 2>&1; then
        xattr -d com.apple.quarantine "$dst_dir/zbit" 2>/dev/null || true
    fi
}

BASE_TMP="${TMPDIR:-/tmp}"
BASE_TMP="${BASE_TMP%/}"
TMPDIR="$(mktemp -d "$BASE_TMP/zbit-install.XXXXXX")"
chmod 0700 "$TMPDIR"
trap 'rm -rf "$TMPDIR"' EXIT INT TERM

if [ "$FROM_SOURCE" -eq 1 ]; then
    command -v zig >/dev/null 2>&1 || { echo "install.sh: zig is required for --from-source" >&2; exit 1; }
    if command -v gh >/dev/null 2>&1; then
        gh repo clone "$ZBIT_REPO" "$TMPDIR/src" -- --depth=1
    else
        command -v git >/dev/null 2>&1 || { echo "install.sh: git or gh required for --from-source" >&2; exit 1; }
        git clone --depth=1 "https://github.com/$ZBIT_REPO.git" "$TMPDIR/src"
    fi
    (cd "$TMPDIR/src" && zig build -Doptimize=ReleaseFast)
    install_binary_atomic "$TMPDIR/src/zig-out/bin/zbit" "$ZBIT_INSTALL_DIR"
else
    command -v curl >/dev/null 2>&1 || { echo "install.sh: curl is required" >&2; exit 1; }
    command -v tar >/dev/null 2>&1 || { echo "install.sh: tar is required" >&2; exit 1; }

    TRIPLE="$(detect_triple)"
    TOKEN="$(resolve_token)"
    CURL_CFG=""
    if [ -n "$TOKEN" ]; then
        CURL_CFG="$TMPDIR/curl.cfg"
        (umask 077 && printf 'header = "Authorization: Bearer %s"\n' "$TOKEN" > "$CURL_CFG")
    fi

    if [ "$ZBIT_VERSION" = "latest" ]; then
        API_URL="https://api.github.com/repos/$ZBIT_REPO/releases/latest"
    else
        case "$ZBIT_VERSION" in
            v*|V*) TAG_PARAM="$ZBIT_VERSION" ;;
            *) TAG_PARAM="v$ZBIT_VERSION" ;;
        esac
        API_URL="https://api.github.com/repos/$ZBIT_REPO/releases/tags/$TAG_PARAM"
    fi

    META_JSON="$TMPDIR/release.json"
    if [ -n "$CURL_CFG" ]; then
        curl -fsSL --max-time 30 -H "Accept: application/vnd.github+json" -H "X-GitHub-Api-Version: 2022-11-28" -H "User-Agent: zbit-installer" -K "$CURL_CFG" "$API_URL" -o "$META_JSON" || {
            echo "install.sh: failed to fetch release metadata from $API_URL (check repo access or GITHUB_TOKEN / gh auth login)" >&2
            exit 1
        }
    else
        curl -fsSL --max-time 30 -H "Accept: application/vnd.github+json" -H "X-GitHub-Api-Version: 2022-11-28" -H "User-Agent: zbit-installer" "$API_URL" -o "$META_JSON" || {
            echo "install.sh: failed to fetch release metadata from $API_URL (for private repos set GITHUB_TOKEN or run gh auth login)" >&2
            exit 1
        }
    fi

    # Extract tag first to construct exact asset filename
    TAG="$(parse_release_field "$META_JSON" "" | sed -n '1p')"
    if [ -z "$TAG" ]; then
        echo "install.sh: missing tag_name in release metadata" >&2
        exit 1
    fi

    ASSET_NAME="zbit-${TAG}-${TRIPLE}.tar.gz"
    PARSED="$(parse_release_field "$META_JSON" "$ASSET_NAME")"
    ASSET_URL="$(printf '%s\n' "$PARSED" | sed -n '2p')"
    SUMS_URL="$(printf '%s\n' "$PARSED" | sed -n '3p')"

    if [ -z "$ASSET_URL" ]; then
        echo "install.sh: release $TAG does not contain asset '$ASSET_NAME'" >&2
        exit 1
    fi

    ARCHIVE_PATH="$TMPDIR/$ASSET_NAME"
    if [ -n "$CURL_CFG" ]; then
        curl -fsSL --max-time 180 -H "Accept: application/octet-stream" -H "X-GitHub-Api-Version: 2022-11-28" -H "User-Agent: zbit-installer" -K "$CURL_CFG" "$ASSET_URL" -o "$ARCHIVE_PATH"
    else
        curl -fsSL --max-time 180 -H "Accept: application/octet-stream" -H "X-GitHub-Api-Version: 2022-11-28" -H "User-Agent: zbit-installer" "$ASSET_URL" -o "$ARCHIVE_PATH"
    fi

    if [ -n "$SUMS_URL" ]; then
        SUMS_PATH="$TMPDIR/SHA256SUMS.txt"
        if [ -n "$CURL_CFG" ]; then
            curl -fsSL --max-time 30 -H "Accept: application/octet-stream" -H "X-GitHub-Api-Version: 2022-11-28" -H "User-Agent: zbit-installer" -K "$CURL_CFG" "$SUMS_URL" -o "$SUMS_PATH"
        else
            curl -fsSL --max-time 30 -H "Accept: application/octet-stream" -H "X-GitHub-Api-Version: 2022-11-28" -H "User-Agent: zbit-installer" "$SUMS_URL" -o "$SUMS_PATH"
        fi
        EXPECTED_SHA="$(awk -v name="$ASSET_NAME" '{
            f=$2; sub(/^\*/, "", f); sub(/^\.\//, "", f);
            if (f == name || f ~ ("/" name "$")) { print tolower($1); exit }
        }' "$SUMS_PATH")"
        if [ -z "$EXPECTED_SHA" ]; then
            echo "install.sh: checksum for '$ASSET_NAME' not found in SHA256SUMS.txt" >&2
            exit 1
        fi
        ACTUAL_SHA="$(sha256_file "$ARCHIVE_PATH")"
        if [ "$EXPECTED_SHA" != "$ACTUAL_SHA" ]; then
            echo "install.sh: SHA-256 mismatch for $ASSET_NAME (expected $EXPECTED_SHA, got $ACTUAL_SHA)" >&2
            exit 1
        fi
    fi

    tar -xzf "$ARCHIVE_PATH" -C "$TMPDIR"
    [ -f "$TMPDIR/zbit" ] || { echo "install.sh: archive did not contain 'zbit'" >&2; exit 1; }
    install_binary_atomic "$TMPDIR/zbit" "$ZBIT_INSTALL_DIR"
fi

VERSION_OUT="$("$ZBIT_INSTALL_DIR/zbit" --version 2>/dev/null || true)"
echo "Installed $VERSION_OUT at $ZBIT_INSTALL_DIR/zbit"
case ":$PATH:" in
    *":$ZBIT_INSTALL_DIR:"*) ;;
    *)
        echo "Note: add $ZBIT_INSTALL_DIR to your PATH (e.g. export PATH=\"$ZBIT_INSTALL_DIR:\$PATH\")"
        ;;
esac
