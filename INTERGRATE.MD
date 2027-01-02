# Necron Package Repository Integration Guide (`INTERGRATE.MD`)

This document is written for **AI coding agents and maintainers** integrating any Necron product repository (private or public) with the **Necron Pacman (`libalpm`) automatic updater** (`necron-bootstrap` + `Necron-Dev/necron-repo`).

---

## 1. System Facts & Architecture Invariants

| Fact | Value |
| :--- | :--- |
| Central Public Package Hub | `Necron-Dev/necron-repo` (`main` = tooling/workflows, `gh-pages` = static repo) |
| Primary Public URL (HTTPS) | `https://repo.nec.moe` |
| Primary China Mirror URL | `https://cn.repo.nec.moe` |
| Secondary Mirror URL | `https://mirrors.pysio.online/necron` |
| Fallback Origin URL | `https://necron-dev.github.io/necron-repo` |
| Official Ed25519 Key Fingerprint | `C30D7333E56DEBDC75AB4149540B3FC52D556CBE` |
| Official Public Key URL | `https://repo.nec.moe/necron-release.asc` |
| All-in-One Client Stub (75 KiB) | `https://cn.repo.nec.moe/stub/necron-bootstrap-stub.jar` (upstream: `https://repo.nec.moe/stub/necron-bootstrap-stub.jar`) |
| Supported Architectures (`arches.txt`) | `fml-1.8.9`, `ornithe-1.8.9`, `fabric-26.1.2`, `fabric-26.2`, `fabric-26.3`, `fabric-26.4.1` |
| Reusable Dispatch Action | `Necron-Dev/necron-repo/.github/actions/trigger-publish@main` |
| Active Pacman Channel | `necron-core` (enabled by default); `necron-extra`, `necron-testing` (optional) |

### Hard Invariants (MUST NOT Violate)
1. **Product repositories NEVER hold the GPG private key.** Only `Necron-Dev/necron-repo` holds `NECRON_GPG_PRIVATE_KEY` and signs `.pkg.tar.*` / `.db`.
2. **Product repositories NEVER run `necron-makepkg.sh`, `necron-repo-add.sh`, or push `gh-pages`.**
3. **Product repositories ONLY:**
   - Build target JAR(s),
   - Upload them to a **published (non-draft)** GitHub Release,
   - Send a lightweight (~1s) `repository_dispatch` (`event_type: "publish-package"`) to `Necron-Dev/necron-repo`.
4. **Never commit or print any token or private key.**
5. **Single file size limit:** GitHub Pages enforces a strict **100 MB per-file limit** (keep packages well under 30–50 MB).

---

## 2. Required Tokens & Permissions (Exact Names)

| Secret Name | Configured In | Token Type & Minimum Permissions | Purpose |
| :--- | :--- | :--- | :--- |
| **`NECRON_REPO_DISPATCH_TOKEN`** | Product repo (or org Secret) | Fine-grained PAT on `Necron-Dev/necron-repo`: **`Contents: Read and write`** | Lets product CI send `POST /repos/Necron-Dev/necron-repo/dispatches` |
| **`NECRON_REPO_READ_TOKEN`** | **`Necron-Dev/necron-repo`** Secrets | Fine-grained PAT on private product repo(s): **`Contents: Read-only`** | Lets the hub download Release assets from private product repos (not needed for public repos) |

### Agent Pre-Flight Checks
- Before enabling the workflow on a private repo, remind the user to verify:
  1. `NECRON_REPO_DISPATCH_TOKEN` exists in the product repo (or org Secrets).
  2. `NECRON_REPO_READ_TOKEN` exists in `Necron-Dev/necron-repo` Secrets and includes read access to this private repo.
- You can check Secret *names* (never values) if `gh` is authenticated:
  ```bash
  gh secret list -R <owner>/<product-repo>
  gh secret list -R Necron-Dev/necron-repo
  ```

---

## 3. Mod Packaging & Runtime Loader Contract

`necron-bootstrap` installs package payloads into a per-arch virtual sysroot (`%LOCALAPPDATA%\Necron\profiles\default\<arch>\sysroot\` on Windows). Default asset placement when `file_dest` is omitted is `modules/<asset_name>`.

### Supported `sysroot` Paths
- `modules/*.jar` — Managed mod JARs injected directly into the MC loader classpath in dependency-topological order during early startup (`preLaunch` / `ITweaker`).
- `config/...` — Default configs projected non-destructively into `<gameDir>/config/` (never overwrites user-edited configs).
- `resourcepacks/...` — Managed resource packs synced into `<gameDir>/resourcepacks/`.
- `share/...` — Shared data (e.g. `share/necron/keyring/necron-release.asc`).
- `runtime/...` — Reserved for `necron-bootstrap-core.jar`.

### Loader-Specific Requirements
1. **Fabric (`fabric-26.1.2`, `fabric-26.2`, `fabric-26.3`, `fabric-26.4.1`) & Ornithe (`ornithe-1.8.9`)**:
   - Keep standard `fabric.mod.json` inside the JAR with `mixins`, `entrypoints.preLaunch`, `entrypoints.main`, and/or `entrypoints.client`.
   - `necron-bootstrap` automatically detects Ornithe via `osl-core` / `ornithe-*` mod IDs (or `net.ornithemc.osl.*` classes) and routes it to arch `ornithe-1.8.9`.
   - **Jar-in-Jar is supported natively** (`necron-bootstrap-core >= 0.1.3`): standard Loom `include(...)` / `"jars": [{"file": "META-INF/jars/x.jar"}]` entries are extracted recursively (max depth 4, max 256 JARs) into a content-addressed cache `<profile>/<arch>/jij-cache/<outer-sha256>/`, guarded by path-sandbox and size limits. Nested JARs are put on the classpath **before** the JAR that bundles them; duplicate mod IDs keep the highest version (top-level modules always win); nested mods already loaded by the host Fabric loader (e.g. Fabric API modules) are skipped. No flattening/shading needed.
   - Load order during Fabric `preLaunch`: (1) every module + nested JAR is added to `KnotClassLoader`, (2) every Mixin config is registered, (3) **`entrypoints.preLaunch` (`PreLaunchEntrypoint`) are invoked natively** in dependency-topological order (plain class names only; `Class::member` references are skipped with a warning). During `client`, `entrypoints.main` / `entrypoints.client` (and optional `Necron-Entrypoints`) are invoked in the same order.
   - Note: OneClient runs `ornithe-1.8.9` and Fabric 26.x on Java 25, while non-OneClient 1.8.9 instances may use Java 8.
2. **Forge 1.8.9 (`fml-1.8.9`)**:
   - **STRICT Java 8 bytecode (`major version <= 52`).** `necron-makepkg.sh` rejects any `.class` > major 52 inside `modules/*.jar` for `fml-*` and `any` arches.
   - Include standard FML `@Mod` metadata; optional `MixinConfigs` and/or `Necron-Entrypoints` (implementing `dev.necron.bootstrap.module.NecronModuleEntrypoint`) in `META-INF/MANIFEST.MF`.
   - **`FMLCorePlugin` coremods are loaded natively** (`necron-bootstrap-core >= 0.1.3`), mirroring FML `CoreModManager` semantics — works on plain Forge 1.8.9 even without Mixin:
     1. After all module URLs are on `LaunchClassLoader`, the `IFMLLoadingPlugin` class is loaded.
     2. `@TransformerExclusions` are applied first (prevents `ClassCircularityError`).
     3. `injectData` receives `mcLocation`, `coremodList`, `runtimeDeobfuscationEnabled`, `coremodLocation`.
     4. `getASMTransformerClass()` transformers are registered. **`@SortingIndex <= 1000` registers immediately (pre-deobfuscation, notch names); `@SortingIndex > 1000` and `getAccessTransformerClass()` are deferred to a late tweaker that runs after `FMLDeobfTweaker` (MCP/SRG names)** — same as FML. Late deferral requires `necron-bootstrap-stub >= 0.1.2` (older stubs fall back to immediate registration with a warning).
     5. `getSetupClass()` (`IFMLCallHook`) runs with `runtimeDeobfuscationEnabled`, `mcLocation`, `classLoader`, `coremodLocation`, `deobfuscationFileName`.
   - Keep `FMLCorePluginContainsFMLMod: true` when the coremod JAR also contains an `@Mod`.
3. **Migrating Products with Legacy In-Mod Self-Updaters**:
   - Do **not** let a mod overwrite its own JAR inside `mods/` when managed by Necron Bootstrap.
   - When integrating an existing product (e.g. Nexus / Vela / Common), disable the legacy JAR self-updater when loaded from Necron sysroot (or ship a build flag) so Pacman `-Syu` is the single source of truth.

---

## 4. Package Naming, Versioning (`vercmp`), and Dependencies

- **Same `pkgname` across all MC versions.** Example: publish `necron-nexus` to `fml-1.8.9`, `ornithe-1.8.9`, and `fabric-26.4.1` all under `pkgname: "necron-nexus"` (never `necron-nexus-1.21.1`).
- **Pacman `pkgver` rules (`alpm_pkg_vercmp`):**
  - Strip leading `v` (e.g. tag `v1.2.3` → `pkgver: "1.2.3"`).
  - **NO hyphens (`-`) inside `pkgver`!** Hyphens separate `pkgver` from `pkgrel` (`1.2.3-1`). Replace hyphens with dots or compact prerelease tags (e.g. `1.2.0rc1`, `1.2.0.alpha1`). `repo-dispatch-publish.yml` rejects `pkgver` containing `-`.
  - Bump `pkgrel` (`1` → `2`) when repackaging the same upstream version.
  - Data / keyring packages use **`YYYYMMDD`** date versions with `pkgrel: "1"` (e.g. `necron-keyring 20261226-1`).
- **Compression (`compress`):**
  - Use **`zst`** (default) for all normal mod packages.
  - Use **`gz`** only for packages consumed by the pure-JDK-8 stub cold-bootstrapper (like `necron-bootstrap-core`).
- **Dependencies:**
  - Depend on real Necron packages with standard Pacman constraints (e.g. `necron-common>=0.3.0`).
  - Host virtual packages injected **in-game**: `java`, `minecraft`, `fabric-loader`, `ornithe-loader`, `fml`, `forge`, `neoforge`.
  - Host virtual package injected **both in-game and in standalone Manager/CLI** when launched via the stub: `necron-stub-runtime` (version = running `necron-bootstrap-stub` version). Repository packages `necron-bootstrap-core` and `necron-keyring` **MUST prefer ALPM `CONFLICTS`** (e.g. `necron-stub-runtime<0.1.5` or `necron-stub-runtime=0.1.2`) rather than `DEPENDS` (`necron-stub-runtime>=0.1.5`) when enforcing a minimum supported stub version or blocking broken stub versions: older already-installed Cores (`<= 0.1.7-1`) do not inject `necron-stub-runtime` and would reject `DEPENDS` during self-upgrade, whereas `CONFLICTS` allows seamless self-upgrade from `<= 0.1.7-1` while still hard-blocking outdated stubs as `SecurityException` in both Core (`>= 0.1.8-1`, signed `.db.sig`) and Stub (`>= 0.1.5`, `catalog.json` pre-download check).
  - **Important caveat:** The standalone desktop Manager / CLI (`java -jar necron-bootstrap-stub.jar`) runs *outside* Minecraft and does **not** inject those MC host virtual packages. Avoid hard-depending on `minecraft>=...` or `fabric-loader>=...` unless you intend to block standalone GUI/CLI installs.

---

## 5. CI Integration Recipes (Copy-Paste Ready)

### Recipe 1: Single-Arch (or `arch: "all"` Universal/Data Package)

```yaml
name: Release & Publish to Necron Repo

on:
  push:
    tags:
      - 'v*'

jobs:
  release-and-dispatch:
    runs-on: ubuntu-latest
    permissions:
      contents: write
    steps:
      - uses: actions/checkout@v4

      - uses: actions/setup-java@v4
        with:
          distribution: temurin
          java-version: 21

      - name: Build JAR
        run: ./gradlew build

      - name: Extract Pacman pkgver (no hyphens)
        id: meta
        run: |
          raw="${GITHUB_REF_NAME#v}"
          echo "version=${raw//-/.}" >> "$GITHUB_OUTPUT"

      - name: Publish Release & upload asset
        env:
          GH_TOKEN: ${{ secrets.GITHUB_TOKEN }}
          TAG: ${{ github.ref_name }}
          VERSION: ${{ steps.meta.outputs.version }}
        run: |
          JAR="build/libs/my-mod-${VERSION}-fabric-26.4.1.jar"
          gh release view "$TAG" >/dev/null 2>&1 || gh release create "$TAG" --title "$TAG" --generate-notes
          gh release edit "$TAG" --draft=false
          gh release upload "$TAG" "$JAR" --clobber

      - name: Trigger Necron-Dev/necron-repo (~1s)
        uses: Necron-Dev/necron-repo/.github/actions/trigger-publish@main
        with:
          target_repo: 'Necron-Dev/necron-repo'
          token: ${{ secrets.NECRON_REPO_DISPATCH_TOKEN }}
          repo: 'necron-core'          # Use 'necron-testing' first for smoke tests
          arch: 'fabric-26.4.1'        # Or 'all' to publish as arch=any across arches.txt
          pkgname: 'my-mod'
          pkgver: ${{ steps.meta.outputs.version }}
          pkgrel: '1'
          desc: 'Short description of my-mod'
          tag: ${{ github.ref_name }}
          asset_name: 'my-mod-${{ steps.meta.outputs.version }}-fabric-26.4.1.jar'
          depends: 'necron-common>=0.3.0'
          groups: 'necron'
          keep_old: '2'
```

### Recipe 2: Multi-Arch Batch Publish (1 Dispatch, 1 `gh-pages` Push)

Recommended whenever a product compiles multiple MC versions on the same release tag:

```yaml
      - name: Trigger batch multi-arch publish (~1s)
        uses: Necron-Dev/necron-repo/.github/actions/trigger-publish@main
        with:
          target_repo: 'Necron-Dev/necron-repo'
          token: ${{ secrets.NECRON_REPO_DISPATCH_TOKEN }}
          repo: 'necron-core'
          pkgname: 'my-mod'
          pkgver: ${{ steps.meta.outputs.version }}
          pkgrel: '1'
          desc: 'My Necron module'
          tag: ${{ github.ref_name }}
          depends: 'necron-common>=0.3.0'
          groups: 'necron'
          keep_old: '2'
          artifacts_json: |
            [
              {"arch": "fml-1.8.9",     "asset_name": "my-mod-${{ steps.meta.outputs.version }}-fml-1.8.9.jar"},
              {"arch": "ornithe-1.8.9", "asset_name": "my-mod-${{ steps.meta.outputs.version }}-ornithe-1.8.9.jar"},
              {"arch": "fabric-26.1.2", "asset_name": "my-mod-${{ steps.meta.outputs.version }}-fabric-26.1.2.jar"},
              {"arch": "fabric-26.2",   "asset_name": "my-mod-${{ steps.meta.outputs.version }}-fabric-26.2.jar"},
              {"arch": "fabric-26.3",   "asset_name": "my-mod-${{ steps.meta.outputs.version }}-fabric-26.3.jar"},
              {"arch": "fabric-26.4.1", "asset_name": "my-mod-${{ steps.meta.outputs.version }}-fabric-26.4.1.jar"}
            ]
```

> Each object inside `artifacts_json` requires `arch` and `asset_name`, and may optionally override `pkgname`, `pkgver`, `pkgrel`, `epoch`, `desc`, `depends`, `optdepends`, `conflicts`, `provides`, `replaces`, `backups`, `groups`, `compress`, `file_dest`, or `keep_old`.

### Recipe 3: Raw `repository_dispatch` API Payload (`curl`)

> [!IMPORTANT]
> GitHub rejects `POST /repos/{owner}/{repo}/dispatches` with **HTTP 422** when `client_payload` has **more than 10 top-level keys**. Never flatten optional fields at the top level: put them in the nested `defaults` object. The payload below always has exactly **7** top-level keys no matter how many optional fields you use. The reusable `trigger-publish` action (Recipes 1–2) builds this shape automatically and asserts `len(client_payload) <= 10`.

If not using the reusable action, send:

```bash
curl --fail-with-body -sSL -X POST \
  -H "Accept: application/vnd.github+json" \
  -H "Authorization: Bearer ${NECRON_REPO_DISPATCH_TOKEN}" \
  -H "X-GitHub-Api-Version: 2022-11-28" \
  "https://api.github.com/repos/Necron-Dev/necron-repo/dispatches" \
  -d '{
    "event_type": "publish-package",
    "client_payload": {
      "source_repo": "Necron-Dev/my-mod",
      "tag": "v1.2.0",
      "repo": "necron-core",
      "pkgname": "my-mod",
      "pkgver": "1.2.0",
      "defaults": {
        "pkgrel": "1",
        "desc": "My Necron module",
        "compress": "zst",
        "depends": ["necron-common>=0.3.0"],
        "optdepends": ["necron-hud: Optional HUD integration"],
        "backups": ["config/my-mod.toml"],
        "groups": ["necron"],
        "keep_old": "2"
      },
      "artifacts": [
        {"arch": "fml-1.8.9", "asset_name": "my-mod-1.2.0-fml-1.8.9.jar"},
        {"arch": "fabric-26.4.1", "asset_name": "my-mod-1.2.0-fabric-26.4.1.jar"}
      ]
    }
  }'
```

- Use `--fail-with-body` (curl ≥ 7.76), **not** `-f`: `-f` discards GitHub's error JSON, so a 422/403 only shows `curl: (22)` without saying which property or permission is wrong.
- Single artifact: still send `artifacts` with one element, e.g. `[{"arch": "fabric-26.4.1", "asset_name": "my-mod-1.2.0-fabric-26.4.1.jar"}]`.
- Omit any `defaults` field you don't need (empty values fall back to the defaults in the table below).
- Legacy flat payloads (optional fields at the top level, or top-level `arch` + `asset_name`) are still accepted by the hub, but only while they stay within 10 top-level keys.

### Complete `client_payload` Field Reference

**Top level (max 10 keys; the current format uses 7):**

| Field | Required | Notes |
| :--- | :---: | :--- |
| `source_repo` | Yes | `<owner>/<repo>` holding the GitHub Release |
| `tag` | Yes | Published (non-draft) GitHub Release tag |
| `repo` | Yes | Target Pacman channel (`necron-core`, `necron-extra`, `necron-testing`) |
| `pkgname` | Yes | Consistent package name across all MC versions |
| `pkgver` | Yes | Upstream version, **no hyphens** and no leading `v` |
| `defaults` | No | Object holding the optional fields below; applies to every artifact |
| `artifacts` | Yes | Non-empty array of `{arch, asset_name, ...}` (one element for single-arch) |

**`artifacts[]` items:** `arch` (exact arch from `arches.txt`, or `"all"` to build `arch=any` for every arch) and `asset_name` (exact Release asset filename) are required. An item may also override `pkgname`, `pkgver`, or any `defaults` field.

**`defaults` fields** (lookup order for each artifact: item → `defaults` → legacy top-level field → default):

| Field | Default | Notes |
| :--- | :---: | :--- |
| `pkgrel` | `"1"` | Packaging revision integer |
| `epoch` | `""` | Optional Pacman epoch integer |
| `desc` | `""` | Short description shown in Manager GUI & `index.html` |
| `compress` | `"zst"` | `"zst"` or `"gz"` |
| `file_dest` | `""` | Sysroot target path (e.g. `config/foo.toml`); empty places JAR into `modules/<asset_name>` |
| `depends` | `[]` | Array of Pacman depend specs |
| `optdepends` | `[]` | Array of `"pkg: reason"` strings |
| `conflicts` / `provides` / `replaces` | `[]` | Standard Pacman arrays |
| `backups` | `[]` | Relative paths without leading `/` protected with `.pacnew`/`.pacsave` |
| `groups` | `[]` | Package groups (e.g. `["necron"]`) |
| `keep_old` | `"2"` | Unreferenced old versions kept per `<repo>/<arch>` |

> The hub lists Release assets via `/releases/{id}/assets?per_page=100` with pagination, so releases with more than 30 assets are fine.

---

## 6. Agent Verification Checklist

After wiring a product repository and running a release tag:

1. **Check hub workflow execution:**
   ```bash
   gh run list -R Necron-Dev/necron-repo --limit 5
   gh run watch <run-id> -R Necron-Dev/necron-repo
   ```
2. **Verify published catalog entry on `https://repo.nec.moe/`:**
   ```bash
   curl -fsSL https://repo.nec.moe/catalog.json | python3 -c "import json,sys; d=json.load(sys.stdin); print([ (p['repo'],p['repoArch'],p['name'],p['version']) for p in d['packages'] if p['name']=='my-mod' ])"
   ```
3. **Verify real Pacman install & `.MTREE` integrity using the stub:**
   ```bash
   java -jar necron-bootstrap-stub.jar --arch fabric-26.4.1 -Syu my-mod
   java -jar necron-bootstrap-stub.jar --arch fabric-26.4.1 -Qi my-mod
   java -jar necron-bootstrap-stub.jar --arch fabric-26.4.1 -Qk my-mod
   ```
4. **Verify mirror sync readiness (optional):** confirm `lastupdate` incremented and `files.sha256` lists the new `.pkg.tar.*` and `.sig` files.
5. **Channel recommendation:** test brand-new product integrations in `repo: 'necron-testing'` first; once verified in-game, switch to `repo: 'necron-core'`.

---

## 7. Common Failure Modes & Fixes

| Symptom | Cause | Fix |
| :--- | :--- | :--- |
| Dispatch returns `422` (`client_payload` ... too many properties / `No more than 10 properties`) | More than 10 top-level keys in `client_payload` (old flat format, or an outdated copy of `trigger-publish`) | Use `trigger-publish@main` or nest optional fields under `defaults` and always send `artifacts` (see Recipe 3) |
| Dispatch returns `403` / `404` | Missing/expired `NECRON_REPO_DISPATCH_TOKEN` or missing `Contents: Read and write` on `Necron-Dev/necron-repo` | Recreate Fine-grained PAT with `Contents: Read and write` scoped to `Necron-Dev/necron-repo` |
| Hub fails with `Release '<tag>' not found (HTTP 404)` | Release is still Draft, wrong tag name, or `NECRON_REPO_READ_TOKEN` lacks `Contents: Read-only` on the private product repo | Call `gh release edit "$TAG" --draft=false` and add the product repo to `NECRON_REPO_READ_TOKEN` |
| Hub fails with `Asset '...' not found` | Filename mismatch between uploaded Release asset and `asset_name` | Print `gh release view "$TAG" --json assets` and match exact filename |
| Hub fails with `Incompatible bytecode (> Java 8 / major 52)` | `fml-1.8.9` or `any` module contains Java 9+ class files | Compile with Java 8 target (`options.release = 8` / `jvmTarget = 1.8`) |
| Hub fails with `Invalid Pacman pkgver` | Hyphen `-` inside `pkgver` (e.g. `1.2.0-beta.1`) | Replace `-` with `.` or compact tag (e.g. `1.2.0beta1`) |
| Standalone CLI/GUI says dependency not found (`minecraft` / `fabric-loader`) | Hard-depended on MC runtime virtual package | Remove virtual host dep or keep deps strictly on real Necron packages |
| `Cannot satisfy dependency 'necron-stub-runtime>=...'` during self-upgrade | Old installed Core (`<= 0.1.7-1`) does not inject `necron-stub-runtime`, so `DEPENDS` blocks upgrading to the new Core | Declare stub version floors via ALPM **`CONFLICTS`** (`necron-stub-runtime<X.Y.Z`) instead of `DEPENDS` |
| GitHub Pages deploy rejects push | A single `.pkg.tar.*` exceeds 100 MB (or total `gh-pages` approaches 1 GB) | Reduce asset size, keep `keep_old: "1"` or `"2"`, or move huge assets out |
