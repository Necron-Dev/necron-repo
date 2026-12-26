#!/usr/bin/env bash
# Atomically merges built packages into a local, rclone, or GitHub Pages (orphan branch)
# Pacman repository and generates files.sha256 + lastupdate for mirror synchronization.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

usage() {
    cat <<'EOF'
Usage:
  necron-publish.sh [options] <pkg1.pkg.tar.zst> [...]

Options:
  --repo <name>          Repository name (e.g. necron-core)
  --arch <arch>          Target repo arch directory (e.g. fabric-1.21.1, fml-1.8.9, any)
  --remote <rclone_dst>  rclone destination root, e.g. r2:necron-repo (repeatable)
  --gh-pages <git_url>   Publish as a single orphan commit to GitHub Pages branch
  --gh-branch <branch>   Branch name for --gh-pages (default: gh-pages)
  --cname <domain>       Optional custom domain written to CNAME when using --gh-pages
  --local-only <dir>     Write merged repository into local directory instead of remote upload
  --sign                 Sign database with GPG
  --key <keyid>          GPG signing key ID or fingerprint
  --files                Also maintain <repo>.files database
  --gen-index            Generate static index.html and catalog.json
  --keep-old <N>         Keep only newest N unreferenced package versions per repo/arch
  --dry-run              Pass --dry-run to rclone / skip git push --force
  -h, --help             Show this help
EOF
}

repo=""
arch=""
remotes=()
gh_pages_url=""
gh_branch="gh-pages"
cname_domain=""
local_only_dir=""
do_sign="false"
gpg_key="${GPG_KEY_ID:-}"
with_files="false"
gen_index="false"
keep_old="0"
dry_run="false"
pkgs=()

while [[ $# -gt 0 ]]; do
    case "$1" in
        --repo)       repo="$2"; shift 2 ;;
        --arch)       arch="$2"; shift 2 ;;
        --remote)     remotes+=("$2"); shift 2 ;;
        --gh-pages)   gh_pages_url="$2"; shift 2 ;;
        --gh-branch)  gh_branch="$2"; shift 2 ;;
        --cname)      cname_domain="$2"; shift 2 ;;
        --local-only) local_only_dir="$2"; shift 2 ;;
        --sign)       do_sign="true"; shift ;;
        --key)        gpg_key="$2"; shift 2 ;;
        --files)      with_files="true"; shift ;;
        --gen-index)  gen_index="true"; shift ;;
        --keep-old)   keep_old="$2"; shift 2 ;;
        --dry-run)    dry_run="true"; shift ;;
        -h|--help)    usage; exit 0 ;;
        --)           shift; pkgs+=("$@"); break ;;
        -*)           die "Unknown option: $1" ;;
        *)            pkgs+=("$1"); shift ;;
    esac
done

[[ -n "$repo" ]] || die "Missing --repo <name>"
[[ -n "$arch" ]] || die "Missing --arch <arch>"
[[ ${#pkgs[@]} -gt 0 ]] || die "No package files provided"

if [[ -z "$local_only_dir" && ${#remotes[@]} -eq 0 && -z "$gh_pages_url" ]]; then
    die "Specify --local-only <dir>, --gh-pages <git_url>, or at least one --remote <rclone_dest>"
fi

WORK_DIR="$(mktemp -d)"
cleanup() {
    rm -rf "$WORK_DIR"
}
trap cleanup EXIT

if [[ -n "$local_only_dir" ]]; then
    STAGE_ROOT="$local_only_dir"
else
    STAGE_ROOT="$WORK_DIR/repo_root"
fi
mkdir -p "$STAGE_ROOT"

# Pull existing repository state when using --gh-pages (orphan single-commit model)
if [[ -n "$gh_pages_url" ]]; then
    require_cmd git
    if [[ -z "$local_only_dir" ]]; then
        msg "Cloning existing branch '$gh_branch' (depth 1) from $gh_pages_url"
        if git clone --depth 1 --branch "$gh_branch" "$gh_pages_url" "$STAGE_ROOT" >/dev/null 2>&1; then
            rm -rf "$STAGE_ROOT/.git"
        else
            warning "Branch '$gh_branch' does not exist yet; starting a fresh repository root"
        fi
    fi
fi

REPO_ARCH_DIR="$STAGE_ROOT/$repo/$arch"
mkdir -p "$REPO_ARCH_DIR"

db_tar="$REPO_ARCH_DIR/${repo}.db.tar.zst"

# Pull existing database from primary rclone remote (only if not already seeded from --gh-pages)
if [[ -z "$local_only_dir" && -z "$gh_pages_url" && ${#remotes[@]} -gt 0 ]]; then
    require_cmd rclone
    primary="${remotes[0]%/}"
    msg "Fetching existing database from primary remote: $primary/$repo/$arch"
    rclone copy "$primary/$repo/$arch" "$REPO_ARCH_DIR" \
        --include "${repo}.db*" --include "${repo}.files*" || true
fi

# Copy packages + signatures into repo arch dir
staged_pkgs=()
for pkg in "${pkgs[@]}"; do
    [[ -f "$pkg" ]] || die "Package file not found: '$pkg'"
    base="$(basename "$pkg")"
    dest_pkg="$REPO_ARCH_DIR/$base"
    if [[ ! -e "$dest_pkg" ]] || [[ "$(cd "$(dirname "$pkg")" && pwd)/$base" != "$(cd "$(dirname "$dest_pkg")" && pwd)/$base" ]]; then
        cp -f "$pkg" "$dest_pkg"
    fi
    if [[ -f "${pkg}.sig" ]]; then
        dest_sig="$REPO_ARCH_DIR/${base}.sig"
        if [[ ! -e "$dest_sig" ]] || [[ "$(cd "$(dirname "$pkg")" && pwd)/${base}.sig" != "$(cd "$(dirname "$dest_sig")" && pwd)/${base}.sig" ]]; then
            cp -f "${pkg}.sig" "$dest_sig"
        fi
    fi
    staged_pkgs+=("$dest_pkg")
done

# Merge packages into <repo>.db
add_args=()
[[ "$do_sign" == "true" ]] && add_args+=(--sign)
[[ -n "$gpg_key" ]] && add_args+=(--key "$gpg_key")
[[ "$with_files" == "true" ]] && add_args+=(--files)
"$SCRIPT_DIR/necron-repo-add.sh" "${add_args[@]}" "$db_tar" "${staged_pkgs[@]}"

# Optional pruning of older .pkg.tar.* versions not referenced by current DB
if [[ "$keep_old" =~ ^[0-9]+$ ]] && [[ "$keep_old" -gt 0 ]]; then
    DB_INSPECT="$WORK_DIR/db_inspect"
    mkdir -p "$DB_INSPECT"
    extract_tar_archive "$db_tar" "$DB_INSPECT"
    active_files="$WORK_DIR/active_filenames.txt"
    : > "$active_files"
    while IFS= read -r desc_f; do
        awk '/^%FILENAME%$/{getline; gsub(/\r$/, ""); print; exit}' "$desc_f" >> "$active_files"
    done < <(find "$DB_INSPECT" -type f -name desc)
    # Keep active + latest N unreferenced files by mtime
    mapfile_idx=0
    while IFS= read -r candidate; do
        bname="$(basename "$candidate")"
        if grep -Fxq "$bname" "$active_files"; then
            continue
        fi
        mapfile_idx=$((mapfile_idx + 1))
        if [[ "$mapfile_idx" -gt "$keep_old" ]]; then
            rm -f "$candidate" "${candidate}.sig"
        fi
    done < <(ls -1t "$REPO_ARCH_DIR"/*.pkg.tar.* 2>/dev/null | grep -v '\.sig$' || true)
fi

if [[ "$gen_index" == "true" ]]; then
    "$SCRIPT_DIR/necron-gen-index.sh" "$STAGE_ROOT"
fi

if [[ -n "$cname_domain" ]]; then
    printf '%s\n' "$cname_domain" > "$STAGE_ROOT/CNAME"
fi

# Generate files.sha256 + lastupdate (plus .nojekyll for GitHub Pages)
manifest_args=()
[[ -n "$gh_pages_url" ]] && manifest_args+=(--nojekyll)
"$SCRIPT_DIR/necron-gen-manifest.sh" "${manifest_args[@]}" "$STAGE_ROOT"

# Atomic upload order via rclone to every configured remote mirror
if [[ ${#remotes[@]} -gt 0 ]]; then
    require_cmd rclone
    rclone_extra=()
    [[ "$dry_run" == "true" ]] && rclone_extra+=(--dry-run)

    for remote in "${remotes[@]}"; do
        remote="${remote%/}"
        msg "Syncing to rclone remote: $remote"

        # 1. Immutable packages & package signatures
        rclone copy "$REPO_ARCH_DIR" "$remote/$repo/$arch" \
            --include "*.pkg.tar.*" \
            --header-upload "Cache-Control: public, max-age=31536000, immutable" \
            "${rclone_extra[@]}"

        # 2. Database signatures first
        rclone copy "$REPO_ARCH_DIR" "$remote/$repo/$arch" \
            --include "${repo}.db*.sig" \
            --include "${repo}.files*.sig" \
            --header-upload "Cache-Control: no-cache" \
            "${rclone_extra[@]}"

        # 3. Database archives
        rclone copy "$REPO_ARCH_DIR" "$remote/$repo/$arch" \
            --include "${repo}.db" \
            --include "${repo}.db.tar.*" \
            --include "${repo}.files" \
            --include "${repo}.files.tar.*" \
            --exclude "*.sig" \
            --header-upload "Cache-Control: no-cache" \
            "${rclone_extra[@]}"

        # 4. Static web catalog (if generated)
        if [[ "$gen_index" == "true" ]]; then
            rclone copy "$STAGE_ROOT" "$remote" \
                --include "index.html" \
                --include "catalog.json" \
                --header-upload "Cache-Control: no-cache" \
                "${rclone_extra[@]}"
        fi

        # 5. Sync manifest last so polling mirrors see a complete snapshot
        rclone copy "$STAGE_ROOT" "$remote" \
            --include "files.sha256" \
            --include "lastupdate" \
            --header-upload "Cache-Control: no-cache" \
            "${rclone_extra[@]}"
    done
fi

# Push single orphan commit to GitHub Pages branch (prevents binary Git history bloat)
if [[ -n "$gh_pages_url" ]]; then
    require_cmd git
    msg "Publishing orphan commit to Git branch '$gh_branch'"
    git_stage="$STAGE_ROOT"
    if [[ -n "$local_only_dir" ]]; then
        git_stage="$WORK_DIR/gh_pages_stage"
        mkdir -p "$git_stage"
        cp -R "$STAGE_ROOT"/. "$git_stage"/
        rm -rf "$git_stage/.git"
    fi

    git init -q "$git_stage"
    git -C "$git_stage" checkout -q -b "$gh_branch"
    git -C "$git_stage" config user.name "${GIT_AUTHOR_NAME:-Necron Bot}"
    git -C "$git_stage" config user.email "${GIT_AUTHOR_EMAIL:-ci@necron.dev}"
    git -C "$git_stage" add -A
    git -C "$git_stage" commit -q -m "publish: ${repo}/${arch} $(date -u +%Y-%m-%dT%H:%M:%SZ)"

    if [[ "$dry_run" == "true" ]]; then
        msg2 "[dry-run] Skipping git push --force to $gh_pages_url ($gh_branch)"
    else
        git -C "$git_stage" push --force "$gh_pages_url" "HEAD:refs/heads/$gh_branch"
        msg2 "Pushed orphan snapshot to $gh_pages_url ($gh_branch)"
    fi
fi

if [[ -n "$local_only_dir" ]]; then
    msg "Published locally to $REPO_ARCH_DIR"
fi

msg "Publish complete!"
