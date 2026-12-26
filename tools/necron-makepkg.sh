#!/usr/bin/env bash
# Builds a Pacman-compatible .pkg.tar.zst (or .pkg.tar.gz) package and optional .sig detached signature.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

usage() {
    cat <<'EOF'
Usage:
  necron-makepkg.sh [options]

Options:
  --pkgbuild <file>      Load NECRONPKG (PKGBUILD-style) metadata and package() hook
  --name <pkgname>       Package name
  --base <pkgbase>       Package base name (defaults to pkgname)
  --ver <pkgver>         Upstream package version (e.g. 1.2.0)
  --rel <pkgrel>         Package release number (default: 1)
  --epoch <epoch>        Optional epoch integer
  --arch <arch>          Architecture (e.g. fabric-1.21.1, fml-1.8.9, any)
  --desc <text>          Package description
  --url <url>            Project URL
  --packager <str>       Packager identity
  --license <lic>        License (repeatable)
  --group <grp>          Group (repeatable)
  --depend <dep>         Dependency constraint, e.g. necron-lib>=1.0 (repeatable)
  --optdepend <dep>      Optional dependency, e.g. "mod: description" (repeatable)
  --conflict <dep>       Conflict constraint (repeatable)
  --provide <dep>        Virtual provision (repeatable)
  --replaces <dep>       Replaced package constraint (repeatable)
  --backup <relpath>     Backup config path without leading slash (repeatable)
  --module <jar_path>    Convenience: copy JAR into modules/<basename> (repeatable)
  --file <src:dest>      Copy <src> into <dest> inside package sysroot (repeatable)
  --stage-dir <dir>      Copy entire staging directory contents into package sysroot
  --out-dir <dir>        Output directory (default: current directory)
  --compress <zst|gz>    Compression format (default: zst)
  --skip-bytecode-check  Skip Java 8 (major <= 52) class check for fml-*/any packages
  --sign                 Create detached OpenPGP signature (.sig)
  --key <keyid>          GPG signing key ID or fingerprint
  -h, --help             Show this help
EOF
}

pkgname=""
pkgbase=""
pkgver=""
pkgrel="1"
epoch=""
arch="any"
pkgdesc=""
url=""
packager="${PACKAGER:-Necron CI <ci@necron.dev>}"
licenses=()
groups=()
depends=()
optdepends=()
conflicts=()
provides=()
replaces=()
backups=()
modules=()
file_mappings=()
stage_input_dir=""
pkgbuild_file=""
out_dir="."
compression="zst"
skip_bytecode_check="false"
do_sign="false"
gpg_key="${GPG_KEY_ID:-}"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --pkgbuild)   pkgbuild_file="$2"; shift 2 ;;
        --name)       pkgname="$2"; shift 2 ;;
        --base)       pkgbase="$2"; shift 2 ;;
        --ver)        pkgver="$2"; shift 2 ;;
        --rel)        pkgrel="$2"; shift 2 ;;
        --epoch)      epoch="$2"; shift 2 ;;
        --arch)       arch="$2"; shift 2 ;;
        --desc)       pkgdesc="$2"; shift 2 ;;
        --url)        url="$2"; shift 2 ;;
        --packager)   packager="$2"; shift 2 ;;
        --license)    licenses+=("$2"); shift 2 ;;
        --group)      groups+=("$2"); shift 2 ;;
        --depend)     depends+=("$2"); shift 2 ;;
        --optdepend)  optdepends+=("$2"); shift 2 ;;
        --conflict)   conflicts+=("$2"); shift 2 ;;
        --provide)    provides+=("$2"); shift 2 ;;
        --replaces)   replaces+=("$2"); shift 2 ;;
        --backup)     backups+=("${2#/}"); shift 2 ;;
        --module)     modules+=("$2"); shift 2 ;;
        --file)       file_mappings+=("$2"); shift 2 ;;
        --stage-dir)  stage_input_dir="$2"; shift 2 ;;
        --out-dir)    out_dir="$2"; shift 2 ;;
        --compress)   compression="$2"; shift 2 ;;
        --skip-bytecode-check) skip_bytecode_check="true"; shift ;;
        --sign)       do_sign="true"; shift ;;
        --key)        gpg_key="$2"; shift 2 ;;
        -h|--help)    usage; exit 0 ;;
        *)            die "Unknown option: $1" ;;
    esac
done

WORK_DIR="$(mktemp -d)"
cleanup() {
    rm -rf "$WORK_DIR"
}
trap cleanup EXIT

PKG_ROOT="$WORK_DIR/pkg"
mkdir -p "$PKG_ROOT"

if [[ -n "$pkgbuild_file" ]]; then
    [[ -f "$pkgbuild_file" ]] || die "NECRONPKG file not found: $pkgbuild_file"
    # shellcheck disable=SC1090
    source "$pkgbuild_file"
    if [[ -n "${arch:-}" ]] && [[ "$(declare -p arch 2>/dev/null || true)" == declare\ -a* ]]; then
        arch="${arch[0]}"
    fi
    if declare -f package >/dev/null 2>&1; then
        pkgdir="$PKG_ROOT"
        export pkgdir
        package
    fi
fi

[[ -n "$pkgname" ]] || die "Missing package name (--name or pkgname in NECRONPKG)"
[[ -n "$pkgver" ]]  || die "Missing package version (--ver or pkgver in NECRONPKG)"
[[ -n "$arch" ]]    || arch="any"
[[ -n "$pkgbase" ]] || pkgbase="$pkgname"

fullver="${pkgver}-${pkgrel}"
if [[ -n "$epoch" ]]; then
    fullver="${epoch}:${fullver}"
fi

if [[ -n "$stage_input_dir" ]]; then
    [[ -d "$stage_input_dir" ]] || die "Stage directory not found: $stage_input_dir"
    cp -R "$stage_input_dir"/. "$PKG_ROOT"/
fi

for mod_jar in "${modules[@]}"; do
    [[ -f "$mod_jar" ]] || die "Module file not found: $mod_jar"
    mkdir -p "$PKG_ROOT/modules"
    cp "$mod_jar" "$PKG_ROOT/modules/$(basename "$mod_jar")"
done

for mapping in "${file_mappings[@]}"; do
    src="${mapping%%:*}"
    dest="${mapping#*:}"
    dest="${dest#/}"
    [[ -n "$src" && -n "$dest" && "$src" != "$mapping" ]] || die "Invalid --file mapping (expected src:dest): '$mapping'"
    [[ -f "$src" ]] || die "Source file not found: '$src'"
    mkdir -p "$PKG_ROOT/$(dirname "$dest")"
    cp "$src" "$PKG_ROOT/$dest"
done

# Guard against shipping Java 9+ class files to FML 1.8.x / cross-platform 'any' targets
check_java8_bytecode_in_modules() {
    local modules_dir="$PKG_ROOT/modules"
    [[ -d "$modules_dir" ]] || return 0

    local py_bin=""
    local cand
    for cand in python3 python; do
        if command -v "$cand" >/dev/null 2>&1; then
            if "$cand" -c "import zipfile, struct" >/dev/null 2>&1; then
                py_bin="$cand"
                break
            fi
        fi
    done

    if [[ -z "$py_bin" ]]; then
        warning "Skipping Java 8 bytecode check: no working python3/python interpreter found"
        return 0
    fi

    local jar_file
    while IFS= read -r jar_file; do
        [[ -f "$jar_file" ]] || continue
        local jar_arg="$jar_file"
        if is_windows_shell; then
            jar_arg="$(to_native_path "$jar_file")"
        fi
        if ! "$py_bin" - "$jar_arg" <<'PY'
import struct, sys, zipfile

jar_path = sys.argv[1]
if not zipfile.is_zipfile(jar_path):
    sys.exit(0)

bad = []
with zipfile.ZipFile(jar_path, "r") as zf:
    for info in zf.infolist():
        name = info.filename
        if not name.endswith(".class") or name.startswith("META-INF/versions/"):
            continue
        with zf.open(info, "r") as fh:
            hdr = fh.read(8)
        if len(hdr) == 8 and hdr[:4] == b"\xca\xfe\xba\xbe":
            _, major = struct.unpack(">HH", hdr[4:8])
            if major > 52:
                bad.append((name, major))
if bad:
    sample = ", ".join(f"{n} (major={m})" for n, m in bad[:5])
    sys.stderr.write(f"Incompatible bytecode (> Java 8 / major 52) in {jar_path}: {sample}\n")
    sys.exit(1)
PY
        then
            die "Bytecode compatibility check failed for arch '$arch' (use --skip-bytecode-check to override)"
        fi
    done < <(find "$modules_dir" -type f -name '*.jar' | LC_ALL=C sort)
}

if [[ "$skip_bytecode_check" != "true" ]]; then
    case "$arch" in
        fml-*|any)
            check_java8_bytecode_in_modules
            ;;
    esac
fi

builddate="${SOURCE_DATE_EPOCH:-$(date +%s)}"

# Calculate installed size (sum of regular file bytes)
installed_size=0
while IFS= read -r fpath; do
    fsize="$(file_size "$fpath")"
    installed_size=$((installed_size + fsize))
done < <(find "$PKG_ROOT" -type f | LC_ALL=C sort)

msg "Building package: $pkgname $fullver ($arch)"

# Write .PKGINFO
{
    printf '# Generated by necron-makepkg\n'
    printf 'pkgname = %s\n' "$pkgname"
    printf 'pkgbase = %s\n' "$pkgbase"
    printf 'pkgver = %s\n' "$fullver"
    [[ -n "$pkgdesc" ]]  && printf 'pkgdesc = %s\n' "$pkgdesc"
    [[ -n "$url" ]]      && printf 'url = %s\n' "$url"
    printf 'builddate = %s\n' "$builddate"
    printf 'packager = %s\n' "$packager"
    printf 'size = %s\n' "$installed_size"
    printf 'arch = %s\n' "$arch"
    for v in "${licenses[@]}";   do printf 'license = %s\n' "$v"; done
    for v in "${groups[@]}";     do printf 'group = %s\n' "$v"; done
    for v in "${replaces[@]}";   do printf 'replaces = %s\n' "$v"; done
    for v in "${conflicts[@]}";  do printf 'conflict = %s\n' "$v"; done
    for v in "${provides[@]}";   do printf 'provides = %s\n' "$v"; done
    for v in "${depends[@]}";    do printf 'depend = %s\n' "$v"; done
    for v in "${optdepends[@]}"; do printf 'optdepend = %s\n' "$v"; done
    for v in "${backups[@]}";    do printf 'backup = %s\n' "${v#/}"; done
} > "$PKG_ROOT/.PKGINFO"

# Write .BUILDINFO
{
    printf 'format = 2\n'
    printf 'pkgname = %s\n' "$pkgname"
    printf 'pkgbase = %s\n' "$pkgbase"
    printf 'pkgver = %s\n' "$fullver"
    printf 'pkgarch = %s\n' "$arch"
    printf 'packager = %s\n' "$packager"
    printf 'builddate = %s\n' "$builddate"
    printf 'buildtool = necron-makepkg\n'
} > "$PKG_ROOT/.BUILDINFO"

# Generate gzip-compressed .MTREE
MTREE_PLAIN="$WORK_DIR/MTREE.plain"
{
    printf '#mtree\n'
    printf '/set type=file uid=0 gid=0 mode=644\n'
    printf './.BUILDINFO time=%s.0 size=%s md5digest=%s sha256digest=%s\n' \
        "$builddate" "$(file_size "$PKG_ROOT/.BUILDINFO")" "$(md5_file "$PKG_ROOT/.BUILDINFO")" "$(sha256_file "$PKG_ROOT/.BUILDINFO")"
    printf './.PKGINFO time=%s.0 size=%s md5digest=%s sha256digest=%s\n' \
        "$builddate" "$(file_size "$PKG_ROOT/.PKGINFO")" "$(md5_file "$PKG_ROOT/.PKGINFO")" "$(sha256_file "$PKG_ROOT/.PKGINFO")"

    while IFS= read -r entry_rel; do
        [[ -z "$entry_rel" ]] && continue
        entry_rel="${entry_rel#./}"
        [[ "$entry_rel" == "." || "$entry_rel" == ".PKGINFO" || "$entry_rel" == ".BUILDINFO" || "$entry_rel" == ".MTREE" ]] && continue
        full_entry="$PKG_ROOT/$entry_rel"
        escaped="./$(mtree_escape "$entry_rel")"
        if [[ -d "$full_entry" ]]; then
            mtime="${SOURCE_DATE_EPOCH:-$(file_mtime "$full_entry")}"
            printf '%s time=%s.0 mode=755 type=dir\n' "$escaped" "$mtime"
        elif [[ -f "$full_entry" ]]; then
            mtime="${SOURCE_DATE_EPOCH:-$(file_mtime "$full_entry")}"
            sz="$(file_size "$full_entry")"
            m5="$(md5_file "$full_entry")"
            s256="$(sha256_file "$full_entry")"
            printf '%s time=%s.0 size=%s md5digest=%s sha256digest=%s\n' "$escaped" "$mtime" "$sz" "$m5" "$s256"
        fi
    done < <(cd "$PKG_ROOT" && find . -mindepth 1 | LC_ALL=C sort)
} > "$MTREE_PLAIN"

require_cmd gzip
gzip -cn "$MTREE_PLAIN" > "$PKG_ROOT/.MTREE"

mkdir -p "$out_dir"
safe_ver="${fullver//:/_}"
pkg_filename="${pkgname}-${safe_ver}-${arch}.pkg.tar.${compression}"
pkg_out="$out_dir/$pkg_filename"

# Pass metadata dotfiles first, followed by regular payload files and empty directories
payload_files=()
while IFS= read -r rel_item; do
    [[ -z "$rel_item" ]] && continue
    rel_item="${rel_item#./}"
    [[ "$rel_item" == ".PKGINFO" || "$rel_item" == ".BUILDINFO" || "$rel_item" == ".MTREE" ]] && continue
    if [[ -f "$PKG_ROOT/$rel_item" ]]; then
        payload_files+=("$rel_item")
    elif [[ -d "$PKG_ROOT/$rel_item" ]] && [[ -z "$(ls -A "$PKG_ROOT/$rel_item")" ]]; then
        payload_files+=("$rel_item")
    fi
done < <(cd "$PKG_ROOT" && find . -mindepth 1 | LC_ALL=C sort)

if [[ ${#payload_files[@]} -gt 0 ]]; then
    create_tar_archive "$pkg_out" "$PKG_ROOT" "$compression" ".PKGINFO" ".BUILDINFO" ".MTREE" "${payload_files[@]}"
else
    create_tar_archive "$pkg_out" "$PKG_ROOT" "$compression" ".PKGINFO" ".BUILDINFO" ".MTREE"
fi
msg2 "Created package: $pkg_out"

if [[ "$do_sign" == "true" ]]; then
    gpg_detach_sign "$pkg_out" "$gpg_key"
    msg2 "Signed package: ${pkg_out}.sig"
fi

printf '%s\n' "$pkg_out"
