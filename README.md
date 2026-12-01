# RapidFlasher Automated Flashable ZIP Builder

**Flashing Script By Mehraan**

Automated GitHub Actions pipeline powered by **RapidFlasher** (native Rust multi-threaded ARM64 `update-binary`) and latest static Android partition tools to turn any `imgs.zip` link into a fast recovery-flashable ZIP and upload it directly to Gofile.

## How to Build a Flashable ZIP (GitHub Actions)

1. Open the **Actions** tab in this repository.
2. Select **Build Flashable ZIP** -> **Run workflow**.
3. Fill in the inputs:
   - **IMGS.zip Link**: Any downloadable URL (direct HTTP/HTTPS, Gofile, Pixeldrain, Google Drive, MediaFire, Mega.nz, Dropbox, SourceForge, GitHub Releases).
   - **Device Name**: Display name of the device.
   - **Codename**: Device codename (supports comma-separated list, e.g. `alioth,aliothin`).
   - **Version**: ROM / firmware version string.
   - **Maintainer**: Maintainer name shown in recovery.
   - **Zst Compression**: `0` = raw/no zstd, `1` = fastest, `3` = fast default, `19` = max compression.
   - **Zip Compression**: `0` = fastest (store), `1`-`9` = deflate non-`.zst` files (`.zst` files are never re-compressed).
4. Run the workflow — it downloads `imgs.zip` via 16-connection `aria2c`, extracts with multi-threaded `7z`, builds the RapidFlasher `flashable.zip` with `zstd -T0`, uploads directly to **Gofile**, and prints the download link in the workflow summary.

*(Optional)* Add `GOFILE_TOKEN` and `GOFILE_FOLDER_ID` as repository secrets if you want uploads tied to a specific Gofile account/folder. No secrets are required by default.

## Repository Layout

- `.github/workflows/build-flashable.yml` — Main workflow to download, extract, build, and upload `flashable.zip` to Gofile.
- `.github/workflows/update-tools.yml` — One-click workflow to rebuild the upgraded Rust RapidFlasher `update-binary` and refresh static upstream binaries.
- `rapidflasher/` — Native Rust ARM64 `update-binary` source (multi-threaded buffered writing, direct ZSTD/GZIP/Sparse flashing, dynamic partitions via `lptools`, universal `/dev/block/by-name` resolution).
- `template/` — Prebuilt ARM64 `update-binary` and ARM64 static `lpdump`/`lpmake`/`lptools`.
- `scripts/` — `download.sh`, `build-flashable.sh`, and `upload-gofile.sh`.
- `bin/` — Latest static Linux `x86_64` host tools + ARM64 static `zstd-arm64`.

## Bundled Static Tools

| Tool | Arch | Linkage | Version / Source |
| :--- | :--- | :--- | :--- |
| `update-binary` | `ARM64` | Static | RapidFlasher (Rust multi-threaded recovery flasher) |
| `lpdump`, `lpmake` | `ARM64` | Static | Android ARM64 static partition tools |
| `lptools` | `ARM64` | Recovery | Dynamic partition manager (`clear-cow`, `map`, `unmap`, `create`, `remove`) |
| `extract.erofs`, `mkfs.erofs` | `x86_64` | Static | `erofs-utils 1.9.4` |
| `lpunpack`, `simg2img` | `x86_64` | Static | `android-tools 36.0.1` (Android 16) |
| `ota_extractor` | `x86_64` | Static | LineageOS `24.0` |
| `otaripper` | `x86_64` | Static | `v3.6.0` (Rust parallel `payload.bin` extractor) |
| `zstd` | `x86_64` | Static | Multi-threaded static Zstandard (`update-tools.yml` builds latest `meta/zstd`) |
| `zstd-arm64` | `ARM64` | Static | `v1.6.0` (Android NDK r30) |
| `brotli` | `x86_64` | Static | `v1.2.0` (`update-tools.yml` builds latest `google/brotli`) |

## Local CLI Usage (Linux)

```bash
./scripts/build-flashable.sh \
  --work-dir /path/to/extracted_imgs \
  --output /path/to/flashable.zip \
  --device "My Device" \
  --codename "codename" \
  --version "1.0" \
  --maintainer "Mehraan" \
  --zst-level 3 \
  --zip-level 0
```
