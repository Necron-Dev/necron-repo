#!/usr/bin/env bash
# Standalone HTTP mirror sync script for Necron Pacman repositories.
# Safe to copy as a single file to any mirror server (cron / systemd / tunasync).
#
# Requirements: bash, curl, sha256sum (or shasum), mktemp, awk, find (optional: flock).
# Sync order (atomic, zero race window):
#   0. Non-blocking lock + lastupdate fast-exit
#   1. *.pkg.tar.* (packages and package signatures)
#   2. *.db*.sig / *.files*.sig -> *.db / *.db.tar.* / *.files / *.files.tar.* -> other assets
#   3. Atomically update files.sha256 -> optional --delete prune -> update lastupdate last

set -euo pipefail

case "$(uname -s 2>/dev/null || echo unknown)" in
    MINGW*|MSYS*|CYGWIN*)
        if [[ -d "/usr/bin" ]]; then
            PATH="/usr/bin:/bin:$PATH"
        fi
        ;;
esac

usage() {
    cat <<'EOF'
Usage:
  necron-mirror-sync.sh --upstream <url> --dest <dir> [options]

Options:
  --upstream <url>       Upstream repository base URL (e.g. https://org.github.io/necron-repo)
  --dest <dir>           Local mirror destination directory (e.g. /srv/www/necron-repo)
  --delete               Remove local files not present in upstream files.sha256
  --lock <path>          Lock file path (default: <dest>/.necron-sync.lock)
  --retries <N>          curl retry count per file (default: 3)
  --timeout <sec>        Per-request timeout in seconds (default: 60)
  --force                Ignore matching lastupdate and verify/sync all entries
  --quiet                Suppress non-error informational messages
  -h, --help             Show this help
EOF
}

upstream=""
dest=""
do_delete="false"
lock_path=""
retries="3"
timeout="60"
force="false"
quiet="false"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --upstream) upstream="${2%/}"; shift 2 ;;
        --dest)     dest="$2"; shift 2 ;;
        --delete)   do_delete="true"; shift ;;
        --lock)     lock_path="$2"; shift 2 ;;
        --retries)  retries="$2"; shift 2 ;;
        --timeout)  timeout="$2"; shift 2 ;;
        --force)    force="true"; shift ;;
        --quiet)    quiet="true"; shift ;;
        -h|--help)  usage; exit 0 ;;
        *)          printf 'ERROR: Unknown option: %s\n' "$1" >&2; exit 1 ;;
    esac
done

log_info() {
    if [[ "$quiet" != "true" ]]; then
        printf '[necron-mirror-sync] %s\n' "$*" >&2
    fi
}

log_err() {
    printf '[necron-mirror-sync/ERROR] %s\n' "$*" >&2
}

[[ -n "$upstream" ]] || { log_err "Missing --upstream <url>"; exit 1; }
[[ -n "$dest" ]]     || { log_err "Missing --dest <dir>"; exit 1; }

command -v curl >/dev/null 2>&1 || { log_err "Required command not found: curl"; exit 1; }
command -v awk  >/dev/null 2>&1 || { log_err "Required command not found: awk"; exit 1; }
command -v find >/dev/null 2>&1 || { log_err "Required command not found: find"; exit 1; }

sha256_file() {
    local f="$1"
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$f" | awk '{print tolower($1)}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$f" | awk '{print tolower($1)}'
    else
        log_err "Neither sha256sum nor shasum found"
        exit 1
    fi
}

# Windows System32 curl.exe expects native Windows paths for -o
curl_uses_win_paths="false"
if command -v cygpath >/dev/null 2>&1; then
    if curl --version 2>/dev/null | head -n 1 | grep -qi '(Windows)'; then
        curl_uses_win_paths="true"
    fi
fi

curl_fetch() {
    local url="$1"
    local out_file="$2"
    local curl_out="$out_file"
    if [[ "$curl_uses_win_paths" == "true" ]]; then
        curl_out="$(cygpath -w "$out_file")"
    fi
    curl -fsSL --retry "$retries" --retry-delay 2 --max-time "$timeout" \
        -H "Cache-Control: no-cache" "$url" -o "$curl_out"
}

mkdir -p "$dest"
[[ -n "$lock_path" ]] || lock_path="$dest/.necron-sync.lock"

lock_dir_acquired=""
WORK_DIR="$(mktemp -d)"

cleanup() {
    rm -rf "$WORK_DIR"
    if [[ -n "$lock_dir_acquired" && -d "$lock_dir_acquired" ]]; then
        rmdir "$lock_dir_acquired" >/dev/null 2>&1 || true
    fi
}
trap cleanup EXIT

# Non-blocking concurrency lock so 1-minute cron ticks never overlap
if command -v flock >/dev/null 2>&1; then
    exec 9>"$lock_path"
    if ! flock -n 9; then
        log_info "Another sync process holds lock $lock_path; skipping this tick."
        exit 0
    fi
else
    lock_dir="${lock_path}.d"
    if ! mkdir "$lock_dir" 2>/dev/null; then
        log_info "Another sync process holds lock $lock_dir; skipping this tick."
        exit 0
    fi
    lock_dir_acquired="$lock_dir"
fi

# Step 0: Fast-exit via lastupdate timestamp
remote_last_file="$WORK_DIR/lastupdate"
if ! curl_fetch "${upstream}/lastupdate" "$remote_last_file"; then
    log_err "Failed to fetch ${upstream}/lastupdate"
    exit 1
fi

remote_ts="$(tr -d '\r\n[:space:]' < "$remote_last_file")"
[[ -n "$remote_ts" ]] || { log_err "Empty lastupdate from ${upstream}/lastupdate"; exit 1; }

local_last_file="$dest/lastupdate"
if [[ "$force" != "true" && -f "$local_last_file" ]]; then
    local_ts="$(tr -d '\r\n[:space:]' < "$local_last_file")"
    if [[ "$local_ts" == "$remote_ts" ]]; then
        log_info "Up to date (lastupdate=$remote_ts); no sync needed."
        exit 0
    fi
fi

# Download and strictly validate files.sha256
manifest_tmp="$WORK_DIR/files.sha256"
if ! curl_fetch "${upstream}/files.sha256" "$manifest_tmp"; then
    log_err "Failed to fetch ${upstream}/files.sha256"
    exit 1
fi

validate_rel_path() {
    local rel="$1"
    [[ -n "$rel" ]] || return 1
    case "$rel" in
        /*|*\\*|..|../*|*/..|*/../*|./*|*//*) return 1 ;;
    esac
    return 0
}

manifest_paths="$WORK_DIR/manifest_paths.txt"
: > "$manifest_paths"

phase1_pkgs=()
phase2a_dbsigs=()
phase2b_dbs=()
phase2c_other=()

while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
    line="${raw_line%$'\r'}"
    [[ -z "$line" ]] && continue
    if [[ ! "$line" =~ ^([0-9a-fA-F]{64})\ \ (.+)$ ]]; then
        log_err "Invalid line in files.sha256: '$line'"
        exit 1
    fi
    hash_val="$(printf '%s' "${BASH_REMATCH[1]}" | tr '[:upper:]' '[:lower:]')"
    rel_path="${BASH_REMATCH[2]}"
    if ! validate_rel_path "$rel_path"; then
        log_err "Unsafe path rejected from files.sha256: '$rel_path'"
        exit 1
    fi

    printf '%s\n' "$rel_path" >> "$manifest_paths"
    entry="${hash_val}|${rel_path}"

    case "$rel_path" in
        *.pkg.tar.*)
            phase1_pkgs+=("$entry")
            ;;
        *.db.sig|*.db.tar.*.sig|*.files.sig|*.files.tar.*.sig)
            phase2a_dbsigs+=("$entry")
            ;;
        *.db|*.db.tar.*|*.files|*.files.tar.*)
            phase2b_dbs+=("$entry")
            ;;
        *)
            phase2c_other+=("$entry")
            ;;
    esac
done < "$manifest_tmp"

downloaded_count=0
skipped_count=0

sync_entry() {
    local entry="$1"
    local expected_sha="${entry%%|*}"
    local rel_path="${entry#*|}"
    local target="$dest/$rel_path"

    if [[ -f "$target" ]]; then
        local existing_sha
        existing_sha="$(sha256_file "$target")"
        if [[ "$existing_sha" == "$expected_sha" ]]; then
            skipped_count=$((skipped_count + 1))
            return 0
        fi
    fi

    mkdir -p "$(dirname "$target")"
    local tmp_dl="${target}.sync.tmp.$$"
    if ! curl_fetch "${upstream}/${rel_path}" "$tmp_dl"; then
        rm -f "$tmp_dl"
        log_err "Failed to download ${upstream}/${rel_path}"
        exit 1
    fi

    local actual_sha
    actual_sha="$(sha256_file "$tmp_dl")"
    if [[ "$actual_sha" != "$expected_sha" ]]; then
        rm -f "$tmp_dl"
        log_err "SHA-256 mismatch for '$rel_path' (expected=$expected_sha, actual=$actual_sha)"
        exit 1
    fi

    chmod 644 "$tmp_dl" 2>/dev/null || true
    mv -f "$tmp_dl" "$target"
    downloaded_count=$((downloaded_count + 1))
}

log_info "Syncing from $upstream (lastupdate=$remote_ts)"

# Phase 1: Immutable packages and package signatures
if [[ ${#phase1_pkgs[@]} -gt 0 ]]; then
    for e in "${phase1_pkgs[@]}"; do sync_entry "$e"; done
fi

# Phase 2a: Database signatures before databases
if [[ ${#phase2a_dbsigs[@]} -gt 0 ]]; then
    for e in "${phase2a_dbsigs[@]}"; do sync_entry "$e"; done
fi

# Phase 2b: Database archives
if [[ ${#phase2b_dbs[@]} -gt 0 ]]; then
    for e in "${phase2b_dbs[@]}"; do sync_entry "$e"; done
fi

# Phase 2c: Index and other files
if [[ ${#phase2c_other[@]} -gt 0 ]]; then
    for e in "${phase2c_other[@]}"; do sync_entry "$e"; done
fi

# Phase 3: Install manifest, optionally prune removed files, update lastupdate LAST
manifest_dest_tmp="$dest/files.sha256.sync.tmp.$$"
cp -f "$manifest_tmp" "$manifest_dest_tmp"
chmod 644 "$manifest_dest_tmp" 2>/dev/null || true
mv -f "$manifest_dest_tmp" "$dest/files.sha256"

deleted_count=0
if [[ "$do_delete" == "true" ]]; then
    lock_rel=""
    case "$lock_path" in
        "$dest"/*) lock_rel="${lock_path#"$dest"/}" ;;
    esac
    while IFS= read -r rel_local; do
        [[ -z "$rel_local" ]] && continue
        rel_local="${rel_local#./}"
        case "$rel_local" in
            files.sha256|lastupdate|.necron-sync.lock|*.sync.tmp.*|.nojekyll)
                continue
                ;;
        esac
        if [[ -n "$lock_rel" && "$rel_local" == "$lock_rel" ]]; then
            continue
        fi
        if ! grep -Fxq "$rel_local" "$manifest_paths"; then
            rm -f "$dest/$rel_local"
            deleted_count=$((deleted_count + 1))
        fi
    done < <(cd "$dest" && find . -type f | LC_ALL=C sort)

    find "$dest" -mindepth 1 -type d -empty -delete 2>/dev/null || true
fi

last_dest_tmp="$dest/lastupdate.sync.tmp.$$"
printf '%s\n' "$remote_ts" > "$last_dest_tmp"
chmod 644 "$last_dest_tmp" 2>/dev/null || true
mv -f "$last_dest_tmp" "$dest/lastupdate"

log_info "Sync complete: downloaded=$downloaded_count skipped=$skipped_count deleted=$deleted_count (lastupdate=$remote_ts)"
