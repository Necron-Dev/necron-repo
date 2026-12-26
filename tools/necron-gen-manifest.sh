#!/usr/bin/env bash
# Generates files.sha256 and lastupdate manifest files at a Necron repository root
# so HTTP-based mirrors (such as necron-mirror-sync.sh) can perform fast, verified, atomic syncs.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

usage() {
    cat <<'EOF'
Usage:
  necron-gen-manifest.sh [options] <repo_root_dir>

Options:
  --nojekyll             Create an empty .nojekyll marker (recommended for GitHub Pages)
  --timestamp <epoch>    Override Unix timestamp written to lastupdate
  -h, --help             Show this help
EOF
}

write_nojekyll="false"
timestamp=""
repo_root=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --nojekyll)  write_nojekyll="true"; shift ;;
        --timestamp) timestamp="$2"; shift 2 ;;
        -h|--help)   usage; exit 0 ;;
        -*)          die "Unknown option: $1" ;;
        *)           repo_root="$1"; shift ;;
    esac
done

[[ -n "$repo_root" ]] || { usage; exit 1; }
[[ -d "$repo_root" ]] || die "Repository root directory does not exist: '$repo_root'"

if [[ -z "$timestamp" ]]; then
    timestamp="${SOURCE_DATE_EPOCH:-$(date +%s)}"
fi

msg "Generating sync manifest in $repo_root"

manifest_tmp="$repo_root/files.sha256.tmp.$$"
lastupdate_tmp="$repo_root/lastupdate.tmp.$$"
cleanup() {
    rm -f "$manifest_tmp" "$lastupdate_tmp"
}
trap cleanup EXIT

: > "$manifest_tmp"
while IFS= read -r rel; do
    [[ -z "$rel" ]] && continue
    rel="${rel#./}"
    case "$rel" in
        files.sha256|lastupdate|.nojekyll|CNAME|.necron-sync.lock|.git|.git/*|*.tmp|*.tmp.*|*.sync.tmp.*)
            continue
            ;;
    esac
    full_path="$repo_root/$rel"
    [[ -f "$full_path" ]] || continue
    hash_val="$(sha256_file "$full_path")"
    printf '%s  %s\n' "$hash_val" "$rel" >> "$manifest_tmp"
done < <(cd "$repo_root" && find . -type f ! -path './.git/*' | LC_ALL=C sort)

mv -f "$manifest_tmp" "$repo_root/files.sha256"

if [[ "$write_nojekyll" == "true" ]]; then
    : > "$repo_root/.nojekyll"
fi

printf '%s\n' "$timestamp" > "$lastupdate_tmp"
mv -f "$lastupdate_tmp" "$repo_root/lastupdate"

msg2 "Wrote files.sha256 and lastupdate ($timestamp)"
