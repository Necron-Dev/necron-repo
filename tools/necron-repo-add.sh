#!/usr/bin/env bash
# Adds or updates packages inside a Pacman <repo>.db(.tar.zst/.tar.gz) database and optionally signs it.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

usage() {
    cat <<'EOF'
Usage:
  necron-repo-add.sh [options] <path/to/repo.db.tar.zst|repo.db> <pkg1.pkg.tar.zst> [...]

Options:
  --sign                 Sign resulting database (.db.sig and .db.tar.<ext>.sig)
  --key <keyid>          GPG signing key ID or fingerprint
  --files                Also generate <repo>.files(.tar.<ext>) containing %FILES%
  -h, --help             Show this help
EOF
}

do_sign="false"
gpg_key="${GPG_KEY_ID:-}"
with_files="false"
positional=()

while [[ $# -gt 0 ]]; do
    case "$1" in
        --sign)    do_sign="true"; shift ;;
        --key)     gpg_key="$2"; shift 2 ;;
        --files)   with_files="true"; shift ;;
        -h|--help) usage; exit 0 ;;
        --)        shift; positional+=("$@"); break ;;
        -*)        die "Unknown option: $1" ;;
        *)         positional+=("$1"); shift ;;
    esac
done

[[ ${#positional[@]} -ge 2 ]] || { usage; exit 1; }

db_arg="${positional[0]}"
pkgs=("${positional[@]:1}")

case "$db_arg" in
    *.db.tar.zst)
        compression="zst"
        db_tar_path="$db_arg"
        db_entity_path="${db_arg%.db.tar.zst}.db"
        files_tar_path="${db_arg%.db.tar.zst}.files.tar.zst"
        files_entity_path="${db_arg%.db.tar.zst}.files"
        ;;
    *.db.tar.gz)
        compression="gz"
        db_tar_path="$db_arg"
        db_entity_path="${db_arg%.db.tar.gz}.db"
        files_tar_path="${db_arg%.db.tar.gz}.files.tar.gz"
        files_entity_path="${db_arg%.db.tar.gz}.files"
        ;;
    *.db.tar)
        compression="tar"
        db_tar_path="$db_arg"
        db_entity_path="${db_arg%.db.tar}.db"
        files_tar_path="${db_arg%.db.tar}.files.tar"
        files_entity_path="${db_arg%.db.tar}.files"
        ;;
    *.db)
        compression="zst"
        db_entity_path="$db_arg"
        db_tar_path="${db_arg}.tar.zst"
        files_entity_path="${db_arg%.db}.files"
        files_tar_path="${db_arg%.db}.files.tar.zst"
        ;;
    *)
        die "Database path must end with .db or .db.tar.<zst|gz>: '$db_arg'"
        ;;
esac

WORK_DIR="$(mktemp -d)"
cleanup() {
    rm -rf "$WORK_DIR"
}
trap cleanup EXIT

DB_WORK="$WORK_DIR/db"
FILES_WORK="$WORK_DIR/files"
mkdir -p "$DB_WORK" "$FILES_WORK"

if [[ -f "$db_tar_path" ]]; then
    msg2 "Loading existing database: $db_tar_path"
    extract_tar_archive "$db_tar_path" "$DB_WORK"
elif [[ -f "$db_entity_path" ]]; then
    msg2 "Loading existing database: $db_entity_path"
    extract_tar_archive "$db_entity_path" "$DB_WORK"
fi

if [[ "$with_files" == "true" ]]; then
    if [[ -f "$files_tar_path" ]]; then
        extract_tar_archive "$files_tar_path" "$FILES_WORK"
    elif [[ -f "$files_entity_path" ]]; then
        extract_tar_archive "$files_entity_path" "$FILES_WORK"
    elif [[ -d "$DB_WORK" ]]; then
        cp -R "$DB_WORK"/. "$FILES_WORK"/ 2>/dev/null || true
    fi
fi

remove_existing_pkg_entries() {
    local root="$1"
    local target_name="$2"
    local d desc_file found_name
    for d in "$root"/*; do
        [[ -d "$d" ]] || continue
        desc_file="$d/desc"
        [[ -f "$desc_file" ]] || continue
        found_name="$(awk '/^%NAME%$/{getline; gsub(/\r$/, ""); print; exit}' "$desc_file")"
        if [[ "$found_name" == "$target_name" ]]; then
            rm -rf "$d"
        fi
    done
}

write_section_single() {
    local out="$1" header="$2" value="$3"
    if [[ -n "$value" ]]; then
        printf '%%%s%%\n%s\n\n' "$header" "$value" >> "$out"
    fi
}

write_section_array() {
    local out="$1" header="$2"
    shift 2
    if [[ $# -gt 0 ]]; then
        printf '%%%s%%\n' "$header" >> "$out"
        local item
        for item in "$@"; do
            printf '%s\n' "$item" >> "$out"
        done
        printf '\n' >> "$out"
    fi
}

for pkg_file in "${pkgs[@]}"; do
    [[ -f "$pkg_file" ]] || die "Package file not found: '$pkg_file'"
    msg "Adding package: $(basename "$pkg_file")"

    PKG_STAGE="$WORK_DIR/inspect"
    rm -rf "$PKG_STAGE"
    mkdir -p "$PKG_STAGE"
    extract_tar_archive "$pkg_file" "$PKG_STAGE"

    pkginfo_file="$PKG_STAGE/.PKGINFO"
    [[ -f "$pkginfo_file" ]] || die "Package missing .PKGINFO: '$pkg_file'"

    pkgname=""
    pkgbase=""
    pkgver=""
    pkgdesc=""
    url=""
    builddate=""
    packager=""
    isize=""
    arch="any"
    licenses=()
    groups=()
    replaces=()
    conflicts=()
    provides=()
    depends=()
    optdepends=()

    while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
        line="${raw_line%$'\r'}"
        [[ -z "$line" || "$line" == \#* ]] && continue
        [[ "$line" != *=* ]] && continue
        key="${line%%=*}"
        val="${line#*=}"
        # trim whitespace around key and val
        key="${key#"${key%%[![:space:]]*}"}"
        key="${key%"${key##*[![:space:]]}"}"
        val="${val#"${val%%[![:space:]]*}"}"
        val="${val%"${val##*[![:space:]]}"}"

        case "$key" in
            pkgname)   pkgname="$val" ;;
            pkgbase)   pkgbase="$val" ;;
            pkgver)    pkgver="$val" ;;
            pkgdesc)   pkgdesc="$val" ;;
            url)       url="$val" ;;
            builddate) builddate="$val" ;;
            packager)  packager="$val" ;;
            size)      isize="$val" ;;
            arch)      arch="$val" ;;
            license)   licenses+=("$val") ;;
            group)     groups+=("$val") ;;
            replaces)  replaces+=("$val") ;;
            conflict)  conflicts+=("$val") ;;
            provides)  provides+=("$val") ;;
            depend)    depends+=("$val") ;;
            optdepend) optdepends+=("$val") ;;
        esac
    done < "$pkginfo_file"

    [[ -n "$pkgname" && -n "$pkgver" ]] || die "Invalid .PKGINFO in '$pkg_file': missing pkgname or pkgver"

    csize="$(file_size "$pkg_file")"
    md5sum_val="$(md5_file "$pkg_file")"
    sha256_val="$(sha256_file "$pkg_file")"
    pkg_filename="$(basename "$pkg_file")"

    pgpsig_val=""
    if [[ -f "${pkg_file}.sig" ]]; then
        pgpsig_val="$(base64_oneline "${pkg_file}.sig")"
    fi

    remove_existing_pkg_entries "$DB_WORK" "$pkgname"
    safe_dir_ver="${pkgver//:/_}"
    entry_dir="$DB_WORK/${pkgname}-${safe_dir_ver}"
    mkdir -p "$entry_dir"

    desc_out="$entry_dir/desc"
    : > "$desc_out"
    write_section_single "$desc_out" "FILENAME" "$pkg_filename"
    write_section_single "$desc_out" "NAME" "$pkgname"
    write_section_single "$desc_out" "BASE" "${pkgbase:-$pkgname}"
    write_section_single "$desc_out" "VERSION" "$pkgver"
    write_section_single "$desc_out" "DESC" "$pkgdesc"
    [[ ${#groups[@]} -gt 0 ]] && write_section_array "$desc_out" "GROUPS" "${groups[@]}"
    write_section_single "$desc_out" "CSIZE" "$csize"
    write_section_single "$desc_out" "ISIZE" "${isize:-0}"
    write_section_single "$desc_out" "MD5SUM" "$md5sum_val"
    write_section_single "$desc_out" "SHA256SUM" "$sha256_val"
    write_section_single "$desc_out" "PGPSIG" "$pgpsig_val"
    write_section_single "$desc_out" "URL" "$url"
    [[ ${#licenses[@]} -gt 0 ]] && write_section_array "$desc_out" "LICENSE" "${licenses[@]}"
    write_section_single "$desc_out" "ARCH" "$arch"
    write_section_single "$desc_out" "BUILDDATE" "$builddate"
    write_section_single "$desc_out" "PACKAGER" "$packager"
    [[ ${#replaces[@]} -gt 0 ]] && write_section_array "$desc_out" "REPLACES" "${replaces[@]}"
    [[ ${#conflicts[@]} -gt 0 ]] && write_section_array "$desc_out" "CONFLICTS" "${conflicts[@]}"
    [[ ${#provides[@]} -gt 0 ]] && write_section_array "$desc_out" "PROVIDES" "${provides[@]}"
    [[ ${#depends[@]} -gt 0 ]] && write_section_array "$desc_out" "DEPENDS" "${depends[@]}"
    [[ ${#optdepends[@]} -gt 0 ]] && write_section_array "$desc_out" "OPTDEPENDS" "${optdepends[@]}"

    if [[ "$with_files" == "true" ]]; then
        remove_existing_pkg_entries "$FILES_WORK" "$pkgname"
        f_entry_dir="$FILES_WORK/${pkgname}-${safe_dir_ver}"
        mkdir -p "$f_entry_dir"
        cp "$desc_out" "$f_entry_dir/desc"
        {
            printf '%%FILES%%\n'
            while IFS= read -r rel; do
                rel="${rel#./}"
                [[ -z "$rel" || "$rel" == "." || "$rel" == ".PKGINFO" || "$rel" == ".BUILDINFO" || "$rel" == ".MTREE" || "$rel" == ".INSTALL" ]] && continue
                if [[ -d "$PKG_STAGE/$rel" ]]; then
                    printf '%s/\n' "$rel"
                else
                    printf '%s\n' "$rel"
                fi
            done < <(cd "$PKG_STAGE" && find . -mindepth 1 | LC_ALL=C sort)
            printf '\n'
        } > "$f_entry_dir/files"
    fi
done

pack_db_dir() {
    local src_dir="$1" out_tar="$2" out_entity="$3"
    local -a top_entries=()
    while IFS= read -r entry_name; do
        [[ -z "$entry_name" ]] && continue
        top_entries+=("$entry_name")
    done < <(cd "$src_dir" && find . -mindepth 1 -maxdepth 2 \( -type f -o -type d -empty \) | sed 's|^\./||' | LC_ALL=C sort)

    local tmp_tar="${out_tar}.tmp.$$"
    if [[ ${#top_entries[@]} -eq 0 ]]; then
        # Empty repository archive
        local empty_tar
        empty_tar="$(mktemp -d)"
        create_tar_archive "$tmp_tar" "$empty_tar" "$compression" "."
        rm -rf "$empty_tar"
    else
        create_tar_archive "$tmp_tar" "$src_dir" "$compression" "${top_entries[@]}"
    fi
    mv -f "$tmp_tar" "$out_tar"
    cp -f "$out_tar" "$out_entity"
}

mkdir -p "$(dirname "$db_tar_path")"
msg "Writing repository database: $db_tar_path"
pack_db_dir "$DB_WORK" "$db_tar_path" "$db_entity_path"

if [[ "$with_files" == "true" ]]; then
    msg2 "Writing files database: $files_tar_path"
    pack_db_dir "$FILES_WORK" "$files_tar_path" "$files_entity_path"
fi

if [[ "$do_sign" == "true" ]]; then
    gpg_detach_sign "$db_tar_path" "$gpg_key"
    cp -f "${db_tar_path}.sig" "${db_entity_path}.sig"
    msg2 "Signed database: ${db_entity_path}.sig"
    if [[ "$with_files" == "true" ]]; then
        gpg_detach_sign "$files_tar_path" "$gpg_key"
        cp -f "${files_tar_path}.sig" "${files_entity_path}.sig"
    fi
fi
