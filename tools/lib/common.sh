#!/usr/bin/env bash
# Shared utilities for Necron Bootstrap pure-Bash Pacman toolchain.

set -euo pipefail

case "$(uname -s 2>/dev/null || echo unknown)" in
    MINGW*|MSYS*|CYGWIN*)
        if [[ -d "/usr/bin" ]]; then
            PATH="/usr/bin:/bin:$PATH"
        fi
        ;;
esac

if [[ -t 2 ]] && [[ -z "${NO_COLOR:-}" ]]; then
    _C_RESET=$'\033[0m'
    _C_BOLD=$'\033[1m'
    _C_GREEN=$'\033[1;32m'
    _C_BLUE=$'\033[1;34m'
    _C_YELLOW=$'\033[1;33m'
    _C_RED=$'\033[1;31m'
else
    _C_RESET=""
    _C_BOLD=""
    _C_GREEN=""
    _C_BLUE=""
    _C_YELLOW=""
    _C_RED=""
fi

msg() {
    printf "%s==>%s %s%s%s\n" "${_C_GREEN}" "${_C_RESET}" "${_C_BOLD}" "$*" "${_C_RESET}" >&2
}

msg2() {
    printf "  %s->%s %s%s%s\n" "${_C_BLUE}" "${_C_RESET}" "${_C_BOLD}" "$*" "${_C_RESET}" >&2
}

warning() {
    printf "%s==> WARNING:%s %s\n" "${_C_YELLOW}" "${_C_RESET}" "$*" >&2
}

error() {
    printf "%s==> ERROR:%s %s\n" "${_C_RED}" "${_C_RESET}" "$*" >&2
}

die() {
    error "$@"
    exit 1
}

require_cmd() {
    local cmd="$1"
    command -v "$cmd" >/dev/null 2>&1 || die "Required command not found: '$cmd'"
}

is_windows_shell() {
    case "$(uname -s 2>/dev/null || echo unknown)" in
        MINGW*|MSYS*|CYGWIN*) return 0 ;;
        *) return 1 ;;
    esac
}

to_native_path() {
    local p="$1"
    if command -v cygpath >/dev/null 2>&1; then
        cygpath -w "$p"
    else
        printf '%s' "$p"
    fi
}

find_bsdtar_with_zstd() {
    local candidate
    for candidate in bsdtar /c/Windows/System32/tar.exe; do
        if command -v "$candidate" >/dev/null 2>&1 || [[ -x "$candidate" ]]; then
            if "$candidate" --version 2>&1 | grep -q 'libzstd'; then
                printf '%s' "$candidate"
                return 0
            fi
            if "$candidate" --help 2>&1 | grep -q -- '--zstd'; then
                printf '%s' "$candidate"
                return 0
            fi
        fi
    done
    return 1
}

file_size() {
    local path="$1"
    if stat -c%s "$path" >/dev/null 2>&1; then
        stat -c%s "$path"
    elif stat -f%z "$path" >/dev/null 2>&1; then
        stat -f%z "$path"
    else
        wc -c < "$path" | tr -d '[:space:]'
    fi
}

file_mtime() {
    local path="$1"
    if stat -c%Y "$path" >/dev/null 2>&1; then
        stat -c%Y "$path"
    elif stat -f%m "$path" >/dev/null 2>&1; then
        stat -f%m "$path"
    else
        date +%s
    fi
}

sha256_file() {
    local path="$1"
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$path" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$path" | awk '{print $1}'
    else
        die "Neither sha256sum nor shasum found"
    fi
}

md5_file() {
    local path="$1"
    if command -v md5sum >/dev/null 2>&1; then
        md5sum "$path" | awk '{print $1}'
    elif command -v md5 >/dev/null 2>&1; then
        md5 -q "$path"
    else
        die "Neither md5sum nor md5 found"
    fi
}

base64_oneline() {
    local path="$1"
    base64 < "$path" | tr -d '\n\r'
}

mtree_escape() {
    local s="$1"
    s="${s//\\/\\134}"
    s="${s// /\\040}"
    s="${s//$'\t'/\\011}"
    s="${s//#/\\043}"
    printf '%s' "$s"
}

detect_archive_ext() {
    local filename="$1"
    case "$filename" in
        *.zst) printf 'zst' ;;
        *.gz)  printf 'gz' ;;
        *.tar) printf 'tar' ;;
        *)
            # Inspect magic bytes if filename has no compression suffix (e.g. repo.db)
            local magic
            magic="$(od -An -tx1 -N4 "$filename" 2>/dev/null | tr -d '[:space:]')"
            case "$magic" in
                28b52ffd*) printf 'zst' ;;
                1f8b*)     printf 'gz' ;;
                *)         printf 'zst' ;;
            esac
            ;;
    esac
}

# Creates a compressed tar archive ($1 = out_file, $2 = base_dir, $3 = compression zst|gz|tar, rest = relative entries)
create_tar_archive() {
    local out_file="$1"
    local base_dir="$2"
    local compression="$3"
    shift 3

    mkdir -p "$(dirname "$out_file")"
    local abs_out
    abs_out="$(cd "$(dirname "$out_file")" && pwd)/$(basename "$out_file")"

    case "$compression" in
        zst)
            if command -v zstd >/dev/null 2>&1; then
                (cd "$base_dir" && tar --numeric-owner --owner=0 --group=0 -cf - "$@") | zstd -q -19 -T0 -o "$abs_out"
            else
                local bsdtar_bin
                bsdtar_bin="$(find_bsdtar_with_zstd)" || die "Cannot create .zst archive: neither 'zstd' nor 'bsdtar --zstd' is available"
                if [[ "$bsdtar_bin" == *.exe ]] && is_windows_shell; then
                    local win_out win_dir
                    win_out="$(to_native_path "$abs_out")"
                    win_dir="$(to_native_path "$base_dir")"
                    "$bsdtar_bin" --zstd --numeric-owner -cf "$win_out" -C "$win_dir" "$@"
                else
                    "$bsdtar_bin" --zstd --numeric-owner -cf "$abs_out" -C "$base_dir" "$@"
                fi
            fi
            ;;
        gz)
            require_cmd gzip
            (cd "$base_dir" && tar --numeric-owner --owner=0 --group=0 -cf - "$@") | gzip -cn > "$abs_out"
            ;;
        tar)
            (cd "$base_dir" && tar --numeric-owner --owner=0 --group=0 -cf "$abs_out" "$@")
            ;;
        *)
            die "Unsupported compression format: '$compression'"
            ;;
    esac
}

# Extracts an entire tar/tar.zst/tar.gz archive into $2
extract_tar_archive() {
    local archive_file="$1"
    local dest_dir="$2"
    mkdir -p "$dest_dir"

    local fmt
    fmt="$(detect_archive_ext "$archive_file")"
    case "$fmt" in
        zst)
            if command -v zstd >/dev/null 2>&1; then
                zstd -dc "$archive_file" | tar -xf - -C "$dest_dir"
            else
                local bsdtar_bin
                bsdtar_bin="$(find_bsdtar_with_zstd)" || die "Cannot extract .zst archive: neither 'zstd' nor 'bsdtar --zstd' is available"
                if [[ "$bsdtar_bin" == *.exe ]] && is_windows_shell; then
                    "$bsdtar_bin" --zstd -xf "$(to_native_path "$archive_file")" -C "$(to_native_path "$dest_dir")"
                else
                    "$bsdtar_bin" --zstd -xf "$archive_file" -C "$dest_dir"
                fi
            fi
            ;;
        gz)
            gzip -dc "$archive_file" | tar -xf - -C "$dest_dir"
            ;;
        tar)
            tar -xf "$archive_file" -C "$dest_dir"
            ;;
    esac
}

# Extracts a single entry ($2) from archive ($1) to destination file ($3)
extract_tar_entry_to_file() {
    local archive_file="$1"
    local entry_name="$2"
    local out_file="$3"

    local tmp_dir
    tmp_dir="$(mktemp -d)"
    extract_tar_archive "$archive_file" "$tmp_dir"
    if [[ -f "$tmp_dir/$entry_name" ]]; then
        cp "$tmp_dir/$entry_name" "$out_file"
        rm -rf "$tmp_dir"
        return 0
    fi
    rm -rf "$tmp_dir"
    return 1
}

# Signs $1 producing detached binary OpenPGP signature $1.sig. Optional $2 = gpg key id/fingerprint.
gpg_detach_sign() {
    local target_file="$1"
    local key_id="${2:-${GPG_KEY_ID:-}}"
    require_cmd gpg

    local sig_file="${target_file}.sig"
    local -a gpg_args=(--batch --yes --detach-sign --output "$sig_file")
    if [[ -n "$key_id" ]]; then
        gpg_args+=(--local-user "$key_id")
    fi

    if [[ -n "${GPG_PASSPHRASE:-}" ]]; then
        gpg_args+=(--pinentry-mode loopback --passphrase-fd 0)
        printf '%s' "$GPG_PASSPHRASE" | gpg "${gpg_args[@]}" "$target_file"
    else
        gpg "${gpg_args[@]}" "$target_file"
    fi
}
