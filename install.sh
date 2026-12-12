#!/usr/bin/env sh
# Installer for zbit (https://github.com/lll1412/zbit)
# Supports prebuilt GitHub Releases (public & private repos via GITHUB_TOKEN / GH_TOKEN / gh CLI)
# and building from source via --from-source.

set -eu

ZBIT_REPO="${ZBIT_REPO:-lll1412/zbit}"
ZBIT_VERSION="${ZBIT_VERSION:-latest}"
ZBIT_INSTALL_DIR="${ZBIT_INSTALL_DIR:-$HOME/.local/bin}"
FROM_SOURCE=0
AUTO_YES=0
SPINNER_PID=""

if [ -t 2 ] && [ -z "${NO_COLOR:-}" ]; then
    C_BOLD="$(printf '\033[1m')"
    C_DIM="$(printf '\033[2m')"
    C_GREEN="$(printf '\033[32m')"
    C_YELLOW="$(printf '\033[33m')"
    C_RED="$(printf '\033[31m')"
    C_RESET="$(printf '\033[0m')"
else
    C_BOLD=""
    C_DIM=""
    C_GREEN=""
    C_YELLOW=""
    C_RED=""
    C_RESET=""
fi

step() {
    printf '%s[%s/%s]%s %s\n' "$C_BOLD" "$1" "$2" "$C_RESET" "$3" >&2
}

info() {
    printf '      %s%s%s\n' "$C_DIM" "$1" "$C_RESET" >&2
}

ok() {
    printf '      %s✓%s %s\n' "$C_GREEN" "$C_RESET" "$1" >&2
}

warn() {
    printf '      %s!%s %s\n' "$C_YELLOW" "$C_RESET" "$1" >&2
}

fail() {
    headline="$1"
    hint="${2:-}"
    detail_file="${3:-}"
    printf '\n%s✗ %s%s\n' "$C_RED" "$headline" "$C_RESET" >&2
    if [ -n "$detail_file" ] && [ -s "$detail_file" ]; then
        printf '%sDetails:%s\n' "$C_DIM" "$C_RESET" >&2
        tail -n 5 "$detail_file" | sed 's/^/  /' >&2
        printf '\n' >&2
    fi
    if [ -n "$hint" ]; then
        printf '%sHint:%s %s\n' "$C_YELLOW" "$C_RESET" "$hint" >&2
    fi
    exit 1
}

usage() {
    cat <<'EOF'
Usage: install.sh [OPTIONS]

Options:
  --version TAG     Install a specific release tag (default: latest)
  --dir PATH        Installation directory (default: ~/.local/bin)
  --repo OWNER/REPO GitHub repository slug (default: lll1412/zbit)
  --from-source     Clone and build ReleaseFast from source with zig 0.17.1
  -y, --yes         Skip interactive [Y/n] confirmation prompt
  -h, --help        Show this help message

Environment variables:
  ZBIT_REPO, ZBIT_VERSION, ZBIT_INSTALL_DIR
  GITHUB_TOKEN / GH_TOKEN (auto-falls back to `gh auth token` for private repos)
  NO_COLOR          Disable ANSI colors in output
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --version)
            [ "$#" -ge 2 ] || { printf '%s✗ --version requires a tag value%s\n' "$C_RED" "$C_RESET" >&2; exit 2; }
            ZBIT_VERSION="$2"
            shift 2
            ;;
        --dir)
            [ "$#" -ge 2 ] || { printf '%s✗ --dir requires a path%s\n' "$C_RED" "$C_RESET" >&2; exit 2; }
            ZBIT_INSTALL_DIR="$2"
            shift 2
            ;;
        --repo)
            [ "$#" -ge 2 ] || { printf '%s✗ --repo requires OWNER/REPO%s\n' "$C_RED" "$C_RESET" >&2; exit 2; }
            ZBIT_REPO="$2"
            shift 2
            ;;
        --from-source)
            FROM_SOURCE=1
            shift
            ;;
        -y|--yes)
            AUTO_YES=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            printf '%s✗ Unknown option: %s%s\n' "$C_RED" "$1" "$C_RESET" >&2
            usage >&2
            exit 2
            ;;
    esac
done

case "$ZBIT_REPO" in
    */*)
        repo_left="${ZBIT_REPO%%/*}"
        repo_right="${ZBIT_REPO#*/}"
        case "$repo_right" in
            */*|"") fail "Invalid repository slug '$ZBIT_REPO'." "Use OWNER/REPO format, e.g. lll1412/zbit." ;;
        esac
        [ -n "$repo_left" ] || fail "Invalid repository slug '$ZBIT_REPO'." "Use OWNER/REPO format, e.g. lll1412/zbit."
        ;;
    *)
        fail "Invalid repository slug '$ZBIT_REPO'." "Use OWNER/REPO format, e.g. lll1412/zbit."
        ;;
esac

detect_triple() {
    os_raw="$(uname -s)"
    arch_raw="$(uname -m)"
    case "$os_raw" in
        Linux) os="linux" ;;
        Darwin) os="macos" ;;
        *)
            fail "Unsupported OS '$os_raw'." \
                "Supported OSes: Linux and macOS. Try building from source on other Unix targets with --from-source."
            ;;
    esac
    case "$arch_raw" in
        x86_64|amd64) arch="x86_64" ;;
        aarch64|arm64) arch="aarch64" ;;
        *)
            fail "Unsupported architecture '$arch_raw' on $os_raw." \
                "Supported prebuilt architectures: x86_64 and aarch64/arm64. Try --from-source."
            ;;
    esac
    printf '%s-%s\n' "$os" "$arch"
}

resolve_token_and_source() {
    if [ -n "${GITHUB_TOKEN:-}" ]; then
        printf 'GITHUB_TOKEN\n%s\n' "$GITHUB_TOKEN"
        return 0
    fi
    if [ -n "${GH_TOKEN:-}" ]; then
        printf 'GH_TOKEN\n%s\n' "$GH_TOKEN"
        return 0
    fi
    if command -v gh >/dev/null 2>&1; then
        tok="$(gh auth token 2>/dev/null || true)"
        if [ -n "$tok" ]; then
            printf 'gh auth token\n%s\n' "$tok"
            return 0
        fi
    fi
    printf 'none\n\n'
}

format_bytes() {
    b="${1:-0}"
    case "$b" in
        ''|*[!0-9]*) printf 'unknown size'; return 0 ;;
    esac
    if [ "$b" -le 0 ]; then
        printf 'unknown size'
    elif [ "$b" -ge 1048576 ]; then
        tenths=$(( (b * 10 + 524288) / 1048576 ))
        printf '%d.%d MiB' "$((tenths / 10))" "$((tenths % 10))"
    elif [ "$b" -ge 1024 ]; then
        printf '%d KiB' "$(((b + 512) / 1024))"
    else
        printf '%d B' "$b"
    fi
}

sha256_file() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print tolower($1)}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1" | awk '{print tolower($1)}'
    else
        fail "Neither 'sha256sum' nor 'shasum' was found." \
            "Install coreutils (sha256sum) or Perl/macOS shasum so release checksums can be verified."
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
asset_size = 0
names = []
for a in data.get("assets") or []:
    name = a.get("name") or ""
    if name:
        names.append(name)
    u = a.get("url") or a.get("browser_download_url") or ""
    if name == asset_target:
        asset_url = u
        asset_size = int(a.get("size") or 0)
    elif name in ("SHA256SUMS.txt", "SHA256SUMS"):
        sums_url = u
print(tag)
print(asset_url)
print(sums_url)
print(asset_size)
print(", ".join(names))
PY
    else
        awk -v target="$asset_name" '
        BEGIN { tag=""; asset_url=""; sums_url=""; names=""; in_assets=0; cur_url=""; cur_name=""; }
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
                    names = (names == "" ? cur_name : names ", " cur_name);
                    if (cur_name == target && cur_url != "") asset_url = cur_url;
                    if ((cur_name == "SHA256SUMS.txt" || cur_name == "SHA256SUMS") && cur_url != "") sums_url = cur_url;
                }
            }
        }
        END { print tag; print asset_url; print sums_url; print "0"; print names; }
        ' "$json_file"
    fi
}

install_binary_atomic() {
    src="$1"
    dst_dir="$2"
    if ! mkdir -p "$dst_dir" 2>"$TMPDIR/install.err"; then
        fail "Cannot create install directory '$dst_dir'." \
            "Try a user-writable directory: --dir \"\$HOME/.local/bin\" (or run with appropriate permissions)." \
            "$TMPDIR/install.err"
    fi
    tmp_dst="$dst_dir/.zbit.install.$$"
    if ! cp "$src" "$tmp_dst" 2>"$TMPDIR/install.err"; then
        fail "Cannot write to '$dst_dir'." \
            "Check directory permissions or pass --dir \"\$HOME/.local/bin\"." \
            "$TMPDIR/install.err"
    fi
    chmod 0755 "$tmp_dst"
    if ! mv -f "$tmp_dst" "$dst_dir/zbit" 2>"$TMPDIR/install.err"; then
        rm -f "$tmp_dst" 2>/dev/null || true
        fail "Failed to move binary into '$dst_dir/zbit'." \
            "Check write permissions on '$dst_dir' or pass --dir \"\$HOME/.local/bin\"." \
            "$TMPDIR/install.err"
    fi
    if [ "$(uname -s)" = "Darwin" ] && command -v xattr >/dev/null 2>&1; then
        xattr -d com.apple.quarantine "$dst_dir/zbit" 2>/dev/null || true
    fi
}

print_post_install_summary() {
    installed_bin="$1"
    ver_out="$("$installed_bin" --version 2>/dev/null || printf 'zbit')"
    ok "Installed $ver_out -> $installed_bin"

    case ":$PATH:" in
        *":$ZBIT_INSTALL_DIR:"*) ;;
        *)
            rc_file="~/.profile"
            case "${SHELL:-}" in
                */zsh) rc_file="~/.zshrc" ;;
                */bash) rc_file="~/.bashrc" ;;
                *)
                    if [ "$(uname -s)" = "Darwin" ]; then
                        rc_file="~/.zshrc"
                    fi
                    ;;
            esac
            warn "$ZBIT_INSTALL_DIR is not in your PATH"
            info "Run: export PATH=\"$ZBIT_INSTALL_DIR:\$PATH\" (or add it to $rc_file)"
            ;;
    esac
    info "Run 'zbit --help' to start, or 'zbit update' for future updates."
}

BASE_TMP="${TMPDIR:-/tmp}"
BASE_TMP="${BASE_TMP%/}"
TMPDIR="$(mktemp -d "$BASE_TMP/zbit-install.XXXXXX")"
chmod 0700 "$TMPDIR"

cleanup() {
    stop_spinner
    rm -rf "$TMPDIR"
}
on_interrupt() {
    stop_spinner
    printf '\n%s✗ Installation cancelled.%s\n' "$C_RED" "$C_RESET" >&2
    exit 130
}
trap cleanup EXIT
trap on_interrupt INT TERM

stop_spinner() {
    if [ -n "${SPINNER_PID:-}" ]; then
        kill "$SPINNER_PID" 2>/dev/null || true
        wait "$SPINNER_PID" 2>/dev/null || true
        SPINNER_PID=""
        if [ -t 2 ]; then
            printf '\r\033[2K' >&2
        fi
    fi
}

if sleep 0.2 >/dev/null 2>&1; then
    SP_SLEEP="0.2"
    SP_TENTHS=2
else
    SP_SLEEP="1"
    SP_TENTHS=10
fi

run_with_spinner() {
    sp_label="$1"
    shift
    if [ -t 2 ]; then
        (
            i=0
            while :; do
                case $((i % 4)) in
                    0) ch="-" ;;
                    1) ch="\\" ;;
                    2) ch="|" ;;
                    3) ch="/" ;;
                esac
                tenths=$((i * SP_TENTHS))
                printf '\r\033[2K      %s %s (%d.%ds)' "$ch" "$sp_label" "$((tenths / 10))" "$((tenths % 10))" >&2
                i=$((i + 1))
                sleep "$SP_SLEEP" 2>/dev/null || sleep 1
            done
        ) &
        SPINNER_PID=$!
    fi
    sp_rc=0
    "$@" || sp_rc=$?
    stop_spinner
    return "$sp_rc"
}

is_yes_answer() {
    case "${1:-}" in
        ""|y|Y|yes|YES|Yes) return 0 ;;
        *) return 1 ;;
    esac
}

preview_release_notes() {
    json_file="$1"
    command -v python3 >/dev/null 2>&1 || return 0
    python3 - "$json_file" <<'PY' >&2 || true
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as f:
    body = (json.load(f).get("body") or "").strip()
lines = [ln.strip() for ln in body.splitlines() if ln.strip()]
if lines:
    print("      Notes:")
    for ln in lines[:5]:
        print("        " + (ln[:100] + "..." if len(ln) > 100 else ln))
    if len(lines) > 5:
        print("        ...")
PY
}

fetch_release_metadata_cmd() {
    api_url="$1"
    meta_out="$2"
    code_out="$3"
    err_out="$4"
    cfg="$5"
    if [ -n "$cfg" ]; then
        curl -sSL --max-time 30 -H "Accept: application/vnd.github+json" -H "X-GitHub-Api-Version: 2022-11-28" -H "User-Agent: zbit-installer" -K "$cfg" -o "$meta_out" -w '%{http_code}' "$api_url" >"$code_out" 2>"$err_out"
    else
        curl -sSL --max-time 30 -H "Accept: application/vnd.github+json" -H "X-GitHub-Api-Version: 2022-11-28" -H "User-Agent: zbit-installer" -o "$meta_out" -w '%{http_code}' "$api_url" >"$code_out" 2>"$err_out"
    fi
}

build_from_source_cmd() {
    src_dir="$1"
    log_file="$2"
    (cd "$src_dir" && zig build -Doptimize=ReleaseFast) >"$log_file" 2>&1
}

clone_repo_cmd() {
    tool="$1"
    repo="$2"
    dst="$3"
    log_file="$4"
    if [ "$tool" = "gh" ]; then
        gh repo clone "$repo" "$dst" -- --depth=1 >"$log_file" 2>&1
    else
        git clone --depth=1 "https://github.com/$repo.git" "$dst" >"$log_file" 2>&1
    fi
}

fetch_sums_cmd() {
    sums_url="$1"
    sums_out="$2"
    err_out="$3"
    cfg="$4"
    if [ -n "$cfg" ]; then
        curl -fsSL --max-time 30 -H "Accept: application/octet-stream" -H "X-GitHub-Api-Version: 2022-11-28" -H "User-Agent: zbit-installer" -K "$cfg" "$sums_url" -o "$sums_out" 2>"$err_out"
    else
        curl -fsSL --max-time 30 -H "Accept: application/octet-stream" -H "X-GitHub-Api-Version: 2022-11-28" -H "User-Agent: zbit-installer" "$sums_url" -o "$sums_out" 2>"$err_out"
    fi
}

extract_archive_cmd() {
    archive="$1"
    dst="$2"
    err_out="$3"
    tar -xzf "$archive" -C "$dst" 2>"$err_out"
}

printf '%szbit installer%s (%s)\n' "$C_BOLD" "$C_RESET" "$ZBIT_REPO" >&2

if [ "$FROM_SOURCE" -eq 1 ]; then
    TOTAL_STEPS=3
    step 1 "$TOTAL_STEPS" "Checking build toolchain"
    command -v zig >/dev/null 2>&1 || fail "Missing 'zig' compiler for --from-source." \
        "Install Zig 0.17.1 first, or omit --from-source to install a prebuilt release binary."
    ZIG_VER="$(zig version 2>/dev/null || printf 'unknown')"
    if command -v gh >/dev/null 2>&1; then
        CLONE_TOOL="gh"
    elif command -v git >/dev/null 2>&1; then
        CLONE_TOOL="git"
    else
        fail "Neither 'gh' nor 'git' is installed." "Install Git or GitHub CLI (gh) and re-run."
    fi
    info "zig $ZIG_VER · clone via $CLONE_TOOL · target $ZBIT_INSTALL_DIR/zbit"

    step 2 "$TOTAL_STEPS" "Cloning $ZBIT_REPO"
    if ! run_with_spinner "Cloning $ZBIT_REPO (--depth=1)..." clone_repo_cmd "$CLONE_TOOL" "$ZBIT_REPO" "$TMPDIR/src" "$TMPDIR/clone.err"; then
        if [ "$CLONE_TOOL" = "gh" ]; then
            fail "Failed to clone $ZBIT_REPO via gh." \
                "Verify repository name and run 'gh auth status' if the repository is private." \
                "$TMPDIR/clone.err"
        else
            fail "Failed to clone https://github.com/$ZBIT_REPO.git." \
                "Check network connectivity, or authenticate with 'gh auth login' if this repository is private." \
                "$TMPDIR/clone.err"
        fi
    fi

    step 3 "$TOTAL_STEPS" "Building ReleaseFast binary & installing"
    info "Compiling with zig build -Doptimize=ReleaseFast (this may take a minute)..."
    if ! run_with_spinner "Building zbit (ReleaseFast)..." build_from_source_cmd "$TMPDIR/src" "$TMPDIR/build.err"; then
        fail "Source build failed." \
            "zbit requires Zig 0.17.1 (detected: $ZIG_VER)." \
            "$TMPDIR/build.err"
    fi
    install_binary_atomic "$TMPDIR/src/zig-out/bin/zbit" "$ZBIT_INSTALL_DIR"
    print_post_install_summary "$ZBIT_INSTALL_DIR/zbit"
    exit 0
fi

TOTAL_STEPS=5
step 1 "$TOTAL_STEPS" "Detecting platform & authentication"
command -v curl >/dev/null 2>&1 || fail "Missing required tool 'curl'." "Install curl and re-run."
command -v tar >/dev/null 2>&1 || fail "Missing required tool 'tar'." "Install tar and re-run."

TRIPLE="$(detect_triple)"
TOK_INFO="$(resolve_token_and_source)"
TOKEN_SRC="$(printf '%s\n' "$TOK_INFO" | sed -n '1p')"
TOKEN="$(printf '%s\n' "$TOK_INFO" | sed -n '2p')"
CURL_CFG=""
if [ -n "$TOKEN" ]; then
    CURL_CFG="$TMPDIR/curl.cfg"
    (umask 077 && printf 'header = "Authorization: Bearer %s"\n' "$TOKEN" > "$CURL_CFG")
fi
EXISTING_VER=""
if [ -x "$ZBIT_INSTALL_DIR/zbit" ]; then
    EXISTING_VER="$("$ZBIT_INSTALL_DIR/zbit" --version 2>/dev/null | head -n 1 || true)"
fi
info "Target: $TRIPLE · Auth: $TOKEN_SRC · Dest: $ZBIT_INSTALL_DIR/zbit"

step 2 "$TOTAL_STEPS" "Fetching release metadata ($ZBIT_VERSION)"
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
HTTP_CODE_FILE="$TMPDIR/http_code"
CURL_RC=0
run_with_spinner "Connecting to api.github.com..." fetch_release_metadata_cmd "$API_URL" "$META_JSON" "$HTTP_CODE_FILE" "$TMPDIR/curl.err" "$CURL_CFG" || CURL_RC=$?
HTTP_CODE="$(tr -d ' \r\n' < "$HTTP_CODE_FILE" 2>/dev/null || true)"

if [ "$CURL_RC" -ne 0 ]; then
    fail "Could not reach GitHub API ($API_URL)." \
        "Check your network connection or proxy settings (HTTPS_PROXY / https_proxy)." \
        "$TMPDIR/curl.err"
fi

case "$HTTP_CODE" in
    200) ;;
    404)
        if [ -z "$TOKEN" ]; then
            fail "Release not found or repository '$ZBIT_REPO' is private (HTTP 404)." \
                "For private repos, run 'gh auth login' or set GITHUB_TOKEN, or verify --version '$ZBIT_VERSION'." \
                "$META_JSON"
        else
            fail "Release '$ZBIT_VERSION' not found in '$ZBIT_REPO' (HTTP 404)." \
                "Check the repository name and available release tags (or omit --version for latest)." \
                "$META_JSON"
        fi
        ;;
    401|403)
        fail "GitHub API access denied (HTTP $HTTP_CODE)." \
            "Refresh your token ('gh auth refresh' / export GITHUB_TOKEN) or wait if unauthenticated rate-limited." \
            "$META_JSON"
        ;;
    *)
        fail "GitHub API returned unexpected HTTP $HTTP_CODE for $API_URL." \
            "Retry shortly or check GitHub service status." \
            "$META_JSON"
        ;;
esac

TAG="$(parse_release_field "$META_JSON" "" | sed -n '1p')"
if [ -z "$TAG" ]; then
    fail "Release metadata is missing 'tag_name'." \
        "Check that $ZBIT_REPO has a published GitHub Release." \
        "$META_JSON"
fi

ASSET_NAME="zbit-${TAG}-${TRIPLE}.tar.gz"
PARSED="$(parse_release_field "$META_JSON" "$ASSET_NAME")"
ASSET_URL="$(printf '%s\n' "$PARSED" | sed -n '2p')"
SUMS_URL="$(printf '%s\n' "$PARSED" | sed -n '3p')"
ASSET_SIZE="$(printf '%s\n' "$PARSED" | sed -n '4p')"
AVAIL_ASSETS="$(printf '%s\n' "$PARSED" | sed -n '5p')"

if [ -z "$ASSET_URL" ]; then
    fail "Release $TAG does not contain binary asset '$ASSET_NAME'." \
        "Available assets: ${AVAIL_ASSETS:-none}. Try building from source with --from-source."
fi
ok "Resolved $TAG ($ASSET_NAME, $(format_bytes "$ASSET_SIZE"))"
if [ -n "$EXISTING_VER" ]; then
    info "Plan: $EXISTING_VER -> $TAG ($ZBIT_INSTALL_DIR/zbit)"
else
    info "Plan: fresh install $TAG -> $ZBIT_INSTALL_DIR/zbit"
fi

if [ -t 0 ] && [ -t 2 ] && [ "$AUTO_YES" -eq 0 ]; then
    preview_release_notes "$META_JSON"
    printf '      %sProceed with installation? [Y/n]%s ' "$C_BOLD" "$C_RESET" >&2
    IFS= read -r CONFIRM_ANS || CONFIRM_ANS="n"
    if ! is_yes_answer "$CONFIRM_ANS"; then
        warn "Installation cancelled."
        exit 0
    fi
fi

step 3 "$TOTAL_STEPS" "Downloading $ASSET_NAME ($(format_bytes "$ASSET_SIZE"))"
ARCHIVE_PATH="$TMPDIR/$ASSET_NAME"
DL_RC=0
if [ -t 2 ]; then
    if [ -n "$CURL_CFG" ]; then
        curl -fL -# --max-time 180 -H "Accept: application/octet-stream" -H "X-GitHub-Api-Version: 2022-11-28" -H "User-Agent: zbit-installer" -K "$CURL_CFG" "$ASSET_URL" -o "$ARCHIVE_PATH" || DL_RC=$?
    else
        curl -fL -# --max-time 180 -H "Accept: application/octet-stream" -H "X-GitHub-Api-Version: 2022-11-28" -H "User-Agent: zbit-installer" "$ASSET_URL" -o "$ARCHIVE_PATH" || DL_RC=$?
    fi
else
    if [ -n "$CURL_CFG" ]; then
        curl -fsSL --max-time 180 -H "Accept: application/octet-stream" -H "X-GitHub-Api-Version: 2022-11-28" -H "User-Agent: zbit-installer" -K "$CURL_CFG" "$ASSET_URL" -o "$ARCHIVE_PATH" 2>"$TMPDIR/curl.err" || DL_RC=$?
    else
        curl -fsSL --max-time 180 -H "Accept: application/octet-stream" -H "X-GitHub-Api-Version: 2022-11-28" -H "User-Agent: zbit-installer" "$ASSET_URL" -o "$ARCHIVE_PATH" 2>"$TMPDIR/curl.err" || DL_RC=$?
    fi
fi

if [ "$DL_RC" -ne 0 ]; then
    fail "Failed to download '$ASSET_NAME' (curl exit $DL_RC)." \
        "Check your network connection, proxy, or GitHub token permissions and retry." \
        "$TMPDIR/curl.err"
fi
ok "Downloaded $(format_bytes "$(wc -c < "$ARCHIVE_PATH" | tr -d ' ')")"

step 4 "$TOTAL_STEPS" "Verifying SHA-256 checksum"
if [ -n "$SUMS_URL" ]; then
    SUMS_PATH="$TMPDIR/SHA256SUMS.txt"
    SUMS_RC=0
    run_with_spinner "Downloading SHA256SUMS.txt..." fetch_sums_cmd "$SUMS_URL" "$SUMS_PATH" "$TMPDIR/curl.err" "$CURL_CFG" || SUMS_RC=$?
    if [ "$SUMS_RC" -ne 0 ]; then
        fail "Failed to download SHA256SUMS.txt for $TAG." \
            "Retry shortly or check token permissions." \
            "$TMPDIR/curl.err"
    fi
    EXPECTED_SHA="$(awk -v name="$ASSET_NAME" '{
        f=$2; sub(/^\*/, "", f); sub(/^\.\//, "", f);
        if (f == name || f ~ ("/" name "$")) { print tolower($1); exit }
    }' "$SUMS_PATH")"
    if [ -z "$EXPECTED_SHA" ]; then
        fail "Checksum entry for '$ASSET_NAME' missing from SHA256SUMS.txt." \
            "Report this release packaging issue or install with --from-source."
    fi
    ACTUAL_SHA="$(sha256_file "$ARCHIVE_PATH")"
    if [ "$EXPECTED_SHA" != "$ACTUAL_SHA" ]; then
        fail "SHA-256 mismatch for '$ASSET_NAME' (expected $EXPECTED_SHA, got $ACTUAL_SHA)." \
            "The download may be corrupted or incomplete; aborting without modifying '$ZBIT_INSTALL_DIR/zbit'."
    fi
    SHORT_SHA="$(printf '%s' "$ACTUAL_SHA" | cut -c1-12)"
    ok "SHA-256 verified (${SHORT_SHA}...)"
else
    warn "SHA256SUMS.txt not attached to $TAG; skipping checksum verification"
fi

step 5 "$TOTAL_STEPS" "Extracting & installing"
if ! run_with_spinner "Extracting archive & installing..." extract_archive_cmd "$ARCHIVE_PATH" "$TMPDIR" "$TMPDIR/tar.err"; then
    fail "Failed to extract '$ASSET_NAME'." \
        "The downloaded archive may be incomplete; please retry." \
        "$TMPDIR/tar.err"
fi
[ -f "$TMPDIR/zbit" ] || fail "Archive '$ASSET_NAME' did not contain 'zbit' binary." \
    "Try another release with --version or build with --from-source."

install_binary_atomic "$TMPDIR/zbit" "$ZBIT_INSTALL_DIR"
print_post_install_summary "$ZBIT_INSTALL_DIR/zbit"
