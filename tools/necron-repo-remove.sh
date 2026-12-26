#!/usr/bin/env bash
# Removes one or more package names from a Pacman <repo>.db(.tar.zst) database and optionally re-signs it.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

usage() {
    cat <<'EOF'
Usage:
  necron-repo-remove.sh [options] <path/to/repo.db.tar.zst|repo.db> <pkgname> [...]

Options:
  --sign                 Re-sign database after removal
  --key <keyid>          GPG signing key ID or fingerprint
  -h, --help             Show this help
EOF
}

do_sign="false"
gpg_key="${GPG_KEY_ID:-}"
positional=()

while [[ $# -gt 0 ]]; do
    case "$1" in
        --sign)    do_sign="true"; shift ;;
        --key)     gpg_key="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        --)        shift; positional+=("$@"); break ;;
        -*)        die "Unknown option: $1" ;;
        *)         positional+=("$1"); shift ;;
    esac
done

[[ ${#positional[@]} -ge 2 ]] || { usage; exit 1; }

db_arg="${positional[0]}"
targets=("${positional[@]:1}")

case "$db_arg" in
    *.db.tar.zst) compression="zst"; db_tar_path="$db_arg"; db_entity_path="${db_arg%.db.tar.zst}.db" ;;
    *.db.tar.gz)  compression="gz";  db_tar_path="$db_arg"; db_entity_path="${db_arg%.db.tar.gz}.db" ;;
    *.db.tar)     compression="tar"; db_tar_path="$db_arg"; db_entity_path="${db_arg%.db.tar}.db" ;;
    *.db)         compression="zst"; db_entity_path="$db_arg"; db_tar_path="${db_arg}.tar.zst" ;;
    *)            die "Database path must end with .db or .db.tar.<zst|gz>: '$db_arg'" ;;
esac

WORK_DIR="$(mktemp -d)"
cleanup() {
    rm -rf "$WORK_DIR"
}
trap cleanup EXIT

DB_WORK="$WORK_DIR/db"
mkdir -p "$DB_WORK"

if [[ -f "$db_tar_path" ]]; then
    extract_tar_archive "$db_tar_path" "$DB_WORK"
elif [[ -f "$db_entity_path" ]]; then
    extract_tar_archive "$db_entity_path" "$DB_WORK"
else
    die "Database not found: '$db_arg'"
fi

removed_count=0
for target_name in "${targets[@]}"; do
    for d in "$DB_WORK"/*; do
        [[ -d "$d" ]] || continue
        desc_file="$d/desc"
        [[ -f "$desc_file" ]] || continue
        found_name="$(awk '/^%NAME%$/{getline; gsub(/\r$/, ""); print; exit}' "$desc_file")"
        if [[ "$found_name" == "$target_name" ]]; then
            msg "Removing '$target_name' from $(basename "$db_entity_path")"
            rm -rf "$d"
            removed_count=$((removed_count + 1))
        fi
    done
done

if [[ "$removed_count" -eq 0 ]]; then
    warning "No matching packages found to remove"
fi

top_entries=()
while IFS= read -r entry_name; do
    [[ -z "$entry_name" ]] && continue
    top_entries+=("$entry_name")
done < <(cd "$DB_WORK" && find . -mindepth 1 -maxdepth 2 -type f | sed 's|^\./||' | LC_ALL=C sort)

tmp_tar="${db_tar_path}.tmp.$$"
if [[ ${#top_entries[@]} -eq 0 ]]; then
    empty_dir="$(mktemp -d)"
    create_tar_archive "$tmp_tar" "$empty_dir" "$compression" "."
    rm -rf "$empty_dir"
else
    create_tar_archive "$tmp_tar" "$DB_WORK" "$compression" "${top_entries[@]}"
fi
mv -f "$tmp_tar" "$db_tar_path"
cp -f "$db_tar_path" "$db_entity_path"

if [[ "$do_sign" == "true" ]]; then
    gpg_detach_sign "$db_tar_path" "$gpg_key"
    cp -f "${db_tar_path}.sig" "${db_entity_path}.sig"
    msg2 "Re-signed database: ${db_entity_path}.sig"
fi
