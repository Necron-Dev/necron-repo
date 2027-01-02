#!/usr/bin/env bash
# Scans a static Pacman repository tree (<root>/<repo>/<arch>/<repo>.db) and generates
# catalog.json + a searchable static index.html dashboard.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

usage() {
    cat <<'EOF'
Usage:
  necron-gen-index.sh [options] <repo_root_dir>

Options:
  --title <title>        Page title (default: "Necron Package Repository")
  --out-dir <dir>        Output directory for index.html & catalog.json (defaults to <repo_root_dir>)
  -h, --help             Show this help
EOF
}

title="Necron Package Repository"
out_dir=""
repo_root=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --title)   title="$2"; shift 2 ;;
        --out-dir) out_dir="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        -*)        die "Unknown option: $1" ;;
        *)         repo_root="$1"; shift ;;
    esac
done

[[ -n "$repo_root" ]] || { usage; exit 1; }
[[ -d "$repo_root" ]] || die "Repository root directory does not exist: '$repo_root'"
[[ -n "$out_dir" ]] || out_dir="$repo_root"
mkdir -p "$out_dir"

WORK_DIR="$(mktemp -d)"
cleanup() {
    rm -rf "$WORK_DIR"
}
trap cleanup EXIT

json_escape() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\t'/\\t}"
    s="${s//$'\r'/}"
    s="${s//$'\n'/\\n}"
    printf '%s' "$s"
}

parse_desc_to_json_obj() {
    local desc_file="$1" repo="$2" arch_dir="$3"
    awk -v repo="$repo" -v archdir="$arch_dir" '
    function jesc(s) {
        gsub(/\\/, "\\\\", s)
        gsub(/"/, "\\\"", s)
        gsub(/\t/, "\\t", s)
        gsub(/\r/, "", s)
        return s
    }
    BEGIN { sec = "" }
    {
        gsub(/\r$/, "", $0)
        if ($0 ~ /^%[A-Z0-9_]+%$/) {
            sec = substr($0, 2, length($0) - 2)
            next
        }
        if ($0 == "") next
        if (sec == "NAME") name = $0
        else if (sec == "VERSION") version = $0
        else if (sec == "DESC") desc = (desc == "" ? $0 : desc " " $0)
        else if (sec == "ARCH") arch = $0
        else if (sec == "FILENAME") filename = $0
        else if (sec == "CSIZE") csize = $0 + 0
        else if (sec == "ISIZE") isize = $0 + 0
        else if (sec == "SHA256SUM") sha256 = $0
        else if (sec == "BUILDDATE") builddate = $0 + 0
        else if (sec == "DEPENDS") deps[++dep_n] = $0
        else if (sec == "CONFLICTS") confs[++conf_n] = $0
        else if (sec == "GROUPS") groups[++grp_n] = $0
        else if (sec == "PROVIDES") provs[++prov_n] = $0
    }
    END {
        if (name == "") exit 1
        printf "{\"repo\":\"%s\",\"repoArch\":\"%s\",\"name\":\"%s\",\"version\":\"%s\",\"arch\":\"%s\",\"desc\":\"%s\",\"filename\":\"%s\",\"csize\":%d,\"isize\":%d,\"sha256\":\"%s\",\"buildDate\":%d,\"depends\":[",
            jesc(repo), jesc(archdir), jesc(name), jesc(version), jesc(arch ? arch : archdir),
            jesc(desc), jesc(filename), csize, isize, jesc(sha256), builddate
        for (i = 1; i <= dep_n; i++) {
            printf "%s\"%s\"", (i > 1 ? "," : ""), jesc(deps[i])
        }
        printf "],\"conflicts\":["
        for (i = 1; i <= conf_n; i++) {
            printf "%s\"%s\"", (i > 1 ? "," : ""), jesc(confs[i])
        }
        printf "],\"groups\":["
        for (i = 1; i <= grp_n; i++) {
            printf "%s\"%s\"", (i > 1 ? "," : ""), jesc(groups[i])
        }
        printf "],\"provides\":["
        for (i = 1; i <= prov_n; i++) {
            printf "%s\"%s\"", (i > 1 ? "," : ""), jesc(provs[i])
        }
        printf "]}"
    }' "$desc_file"
}

msg "Generating repository catalog from $repo_root"

packages_json=""
first_pkg="true"

while IFS= read -r db_file; do
    rel="${db_file#"$repo_root"/}"
    # Expected layout: <repo>/<arch>/<repo>.db
    repo_name="${rel%%/*}"
    rest="${rel#*/}"
    arch_name="${rest%%/*}"
    [[ -n "$repo_name" && -n "$arch_name" ]] || continue

    extract_dir="$WORK_DIR/ext_${repo_name}_${arch_name}"
    rm -rf "$extract_dir"
    mkdir -p "$extract_dir"
    extract_tar_archive "$db_file" "$extract_dir"

    while IFS= read -r desc_file; do
        obj="$(parse_desc_to_json_obj "$desc_file" "$repo_name" "$arch_name" || true)"
        [[ -n "$obj" ]] || continue
        if [[ "$first_pkg" == "true" ]]; then
            packages_json="$obj"
            first_pkg="false"
        else
            packages_json="${packages_json},${obj}"
        fi
    done < <(find "$extract_dir" -type f -name desc | LC_ALL=C sort)
done < <(find "$repo_root" -mindepth 3 -maxdepth 3 -type f -name '*.db' | LC_ALL=C sort)

generated_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
catalog_tmp="$out_dir/catalog.json.tmp.$$"
printf '{"generatedAt":"%s","title":"%s","packages":[%s]}\n' \
    "$generated_at" "$(json_escape "$title")" "$packages_json" > "$catalog_tmp"
mv -f "$catalog_tmp" "$out_dir/catalog.json"

html_tmp="$out_dir/index.html.tmp.$$"
cat > "$html_tmp" <<EOF
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width, initial-scale=1" />
<title>$(printf '%s' "$title")</title>
<style>
  :root {
    --bg: #0d1117; --panel: #161b22; --border: #30363d;
    --text: #e6edf3; --muted: #8b949e; --accent: #58a6ff; --green: #3fb950;
  }
  * { box-sizing: border-box; }
  body { margin: 0; font-family: ui-sans-serif, system-ui, -apple-system, sans-serif; background: var(--bg); color: var(--text); }
  header { padding: 24px 32px; border-bottom: 1px solid var(--border); background: var(--panel); display: flex; flex-wrap: wrap; gap: 16px; align-items: center; justify-content: space-between; }
  h1 { margin: 0; font-size: 20px; letter-spacing: -0.02em; }
  .meta { color: var(--muted); font-size: 13px; }
  main { max-width: 1200px; margin: 24px auto; padding: 0 24px; }
  .controls { display: flex; flex-wrap: wrap; gap: 12px; margin-bottom: 16px; }
  input, select { background: var(--panel); border: 1px solid var(--border); color: var(--text); padding: 8px 12px; border-radius: 6px; font-size: 14px; }
  input { flex: 1; min-width: 240px; }
  table { width: 100%; border-collapse: collapse; background: var(--panel); border: 1px solid var(--border); border-radius: 8px; overflow: hidden; }
  th, td { text-align: left; padding: 10px 14px; border-bottom: 1px solid var(--border); font-size: 13px; vertical-align: top; }
  th { color: var(--muted); font-weight: 600; background: rgba(255,255,255,0.02); }
  tr:last-child td { border-bottom: none; }
  .badge { display: inline-block; padding: 2px 8px; border-radius: 999px; font-size: 12px; border: 1px solid var(--border); background: rgba(88,166,255,0.1); color: var(--accent); }
  .ver { color: var(--green); font-family: ui-monospace, SFMono-Regular, monospace; }
  .mono { font-family: ui-monospace, SFMono-Regular, monospace; color: var(--muted); font-size: 12px; }
</style>
</head>
<body>
<header>
  <div>
    <h1>$(printf '%s' "$title")</h1>
    <div class="meta" id="meta">Loading catalog...</div>
  </div>
  <div class="meta"><a href="catalog.json" style="color: var(--accent); text-decoration: none;">catalog.json</a></div>
</header>
<main>
  <div class="controls">
    <input id="search" type="search" placeholder="Search package name, description, or dependency..." />
    <select id="repoFilter"><option value="">All repositories</option></select>
    <select id="archFilter"><option value="">All architectures</option></select>
  </div>
  <table>
    <thead>
      <tr>
        <th>Repo</th>
        <th>Arch</th>
        <th>Package</th>
        <th>Version</th>
        <th>Size</th>
        <th>Description &amp; Dependencies</th>
      </tr>
    </thead>
    <tbody id="rows"></tbody>
  </table>
</main>
<script>
(async () => {
  const res = await fetch('catalog.json');
  const data = await res.json();
  const pkgs = data.packages || [];
  document.getElementById('meta').textContent = pkgs.length + ' packages • Updated ' + data.generatedAt;

  const repoSel = document.getElementById('repoFilter');
  const archSel = document.getElementById('archFilter');
  [...new Set(pkgs.map(p => p.repo))].sort().forEach(r => {
    const o = document.createElement('option'); o.value = r; o.textContent = r; repoSel.appendChild(o);
  });
  [...new Set(pkgs.map(p => p.repoArch))].sort().forEach(a => {
    const o = document.createElement('option'); o.value = a; o.textContent = a; archSel.appendChild(o);
  });

  const fmtSize = b => b > 1048576 ? (b / 1048576).toFixed(2) + ' MiB' : (b / 1024).toFixed(1) + ' KiB';
  const esc = s => String(s || '').replace(/[&<>"]/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c]));

  function render() {
    const q = document.getElementById('search').value.trim().toLowerCase();
    const rf = repoSel.value;
    const af = archSel.value;
    const filtered = pkgs.filter(p =>
      (!rf || p.repo === rf) &&
      (!af || p.repoArch === af) &&
      (!q || p.name.toLowerCase().includes(q) || (p.desc || '').toLowerCase().includes(q) || (p.depends || []).join(' ').toLowerCase().includes(q))
    );
    document.getElementById('rows').innerHTML = filtered.map(p => \`
      <tr>
        <td><span class="badge">\${esc(p.repo)}</span></td>
        <td class="mono">\${esc(p.repoArch)}</td>
        <td><a href="\${esc(p.repo)}/\${esc(p.repoArch)}/\${esc(p.filename)}" style="color: var(--text); font-weight: 600; text-decoration: none;">\${esc(p.name)}</a></td>
        <td class="ver">\${esc(p.version)}</td>
        <td class="mono">\${fmtSize(p.csize)}</td>
        <td>
          <div>\${esc(p.desc)}</div>
          \${p.depends && p.depends.length ? '<div class="mono">deps: ' + esc(p.depends.join(', ')) + '</div>' : ''}
        </td>
      </tr>
    \`).join('');
  }

  document.getElementById('search').addEventListener('input', render);
  repoSel.addEventListener('change', render);
  archSel.addEventListener('change', render);
  render();
})();
</script>
</body>
</html>
EOF
mv -f "$html_tmp" "$out_dir/index.html"
msg2 "Generated $out_dir/catalog.json and $out_dir/index.html"
