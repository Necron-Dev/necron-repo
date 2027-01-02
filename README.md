# Necron Package Repository

Official Arch Linux **Pacman (`libalpm`) protocol-compatible** static package repository and release hub for Necron Minecraft modules.

- **Primary URL (custom domain)**: `https://repo.nec.moe`
- **GitHub Pages origin**: `https://necron-dev.github.io/necron-repo`
- **Domestic mirror (Pysio)**: `https://mirrors.pysio.online/necron`
- **Release Signing Key**: `necron-release.asc` (Ed25519 fingerprint: `C30D7333E56DEBDC75AB4149540B3FC52D556CBE`)

## Supported Architectures (`arches.txt`)

- `fml-1.8.9` (Forge 1.8.9)
- `ornithe-1.8.9` (Ornithe 1.8.9 / OneClient 1.8.9)
- `fabric-26.1.2`
- `fabric-26.2`
- `fabric-26.3`
- `fabric-26.4.1`

## Repository Layout (`gh-pages`)

```text
/
├── CNAME                           # repo.nec.moe
├── .nojekyll
├── index.html                      # Static searchable web dashboard
├── catalog.json                    # Machine-readable catalog (also used by stub cold-boot)
├── files.sha256                    # Full SHA-256 sync manifest for downstream mirrors
├── lastupdate                      # Unix epoch updated last on every atomic publish
├── necron-release.asc              # Official Ed25519 OpenPGP public key
├── stub/
│   ├── necron-bootstrap-stub.jar
│   ├── necron-bootstrap-stub.jar.sig
│   ├── necron-bootstrap-stub-0.1.5.jar
│   ├── necron-bootstrap-stub-0.1.5.jar.sig
│   └── necron-bootstrap-stub-0.1.5.jar.sha256
└── necron-core/
    └── <arch>/
        ├── necron-core.db (+ .tar.zst, .sig)
        ├── necron-core.files (+ .tar.zst, .sig)
        ├── necron-keyring-*.pkg.tar.zst (+ .sig)
        ├── necron-bootstrap-stub-*.pkg.tar.zst (+ .sig)
        └── necron-bootstrap-core-*.pkg.tar.gz (+ .sig)
```

## DNS Configuration (`repo.nec.moe`)

Add the following DNS record for `nec.moe`:

| Type | Host | Value |
| :--- | :--- | :--- |
| `CNAME` | `repo` | `necron-dev.github.io` |

## Mirror Synchronization Setup

Copy [`tools/necron-mirror-sync.sh`](tools/necron-mirror-sync.sh) to your mirror server (single standalone file, requires `bash`, `curl`, `sha256sum`/`shasum`, `awk`, `find`, optional `flock`).

### Manual / Cron (every 1 minute)

```bash
/usr/local/bin/necron-mirror-sync.sh \
  --upstream https://necron-dev.github.io/necron-repo \
  --dest /srv/www/necron-repo \
  --delete
```

When `lastupdate` is unchanged, each tick performs only 1 tiny HTTP request and exits immediately. When updated, it verifies SHA-256 of every file in `files.sha256` and commits in strict order: `*.pkg.tar.*` → `*.db*.sig` → `*.db` → `files.sha256` → `--delete` → `lastupdate`.

Ready-to-use `systemd`, `nginx`, and `tunasync` templates are included under [`tools/examples/mirror/`](tools/examples/mirror/).

## Product Repository Integration

See [`INTERGRATE.MD`](INTERGRATE.MD) for the full agent-ready integration guide covering `NECRON_REPO_DISPATCH_TOKEN`, `NECRON_REPO_READ_TOKEN`, single-arch & batch multi-arch publishing via [`trigger-publish`](.github/actions/trigger-publish/action.yml), versioning rules, and verification checks.

## Client Installation

Download `stub/necron-bootstrap-stub.jar` (latest: `necron-bootstrap-stub-0.1.5.jar`, ~75 KiB, or from [GitHub Releases](../../releases)) and place it into your Minecraft `mods/` folder.

- One single stub supports **Forge 1.8.9**, **Ornithe 1.8.9**, and **Fabric 26.x**.
- Automatically respects OS system proxy settings (Windows Registry, macOS `scutil`, env vars, JVM flags) with direct fallback.
- On first launch, the stub fetches, SHA-256 checks, and Ed25519-OpenPGP verifies your arch's `necron-bootstrap-core` package from the repository, then automatically runs `pacman -Syu`.
- Double-click the stub JAR anytime to open the Necron Manager GUI (or run `java -jar necron-bootstrap-stub.jar --help` for Pacman CLI flags).
