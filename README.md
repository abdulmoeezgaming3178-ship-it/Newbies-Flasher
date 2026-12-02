# Newbies Flasher

Flashing Script By Mehraan.

GitHub Actions builder that takes an `imgs.zip` link, packs it into a recovery-flashable ZIP using RapidFlasher (static ARM64 Rust `update-binary`), and uploads the result to Gofile.

## Usage (GitHub Actions)

1. Go to **Actions -> Build Flashable ZIP -> Run workflow**.
2. Fill in the inputs:
   - **IMGS.zip Link**: Direct link or Gofile, Pixeldrain, Google Drive, MediaFire, Mega, Dropbox, SourceForge URL.
   - **Device Name**: Display name shown in recovery.
   - **Codename**: Device codename (comma-separated if multiple, e.g. `alioth,aliothin`).
   - **Version**: ROM or firmware version.
   - **Maintainer**: Maintainer name shown in recovery.
   - **Zst Compression**: `0` = raw, `1` = fastest, `3` = default, `19` = max (slow).
   - **Zip Compression**: `0` = store (fastest), `1`-`9` = deflate for non-`.zst` files.
   - **AVB Vbmeta**: `skip`, `enable`, or `disable` (verity and verification).
3. Download the built ZIP from the Gofile link in the workflow summary.

Optional repo secrets (`Settings -> Secrets and variables -> Actions`):
- `GOFILE_TOKEN`: Upload to your Gofile account.
- `GOFILE_FOLDER_ID`: Upload into a specific Gofile folder.

## Layout

- `.github/workflows/build-flashable.yml` - downloads, extracts, builds, and uploads the flashable ZIP.
- `.github/workflows/update-tools.yml` - rebuilds `update-binary` and updates `bin/` tools.
- `rapidflasher/` - Rust source for the ARM64 `update-binary`.
- `template/` - prebuilt recovery binaries (`update-binary`, `avbctl`, `lpdump`, `lpmake`, `lptools`).
- `scripts/` - `download.sh`, `gofile_helper.py`, `extract.sh`, `build-flashable.sh`, `upload-gofile.sh`.
- `bin/` - static x86_64 host tools (`zstd`, `simg2img`, `otaripper`).

## Local Usage (Linux)

```bash
./scripts/build-flashable.sh \
  --work-dir /path/to/imgs \
  --output /path/to/flashable.zip \
  --device "Infinix GT 20 Pro" \
  --codename "X6871" \
  --version "1.0" \
  --maintainer "Mehraan" \
  --zst-level 3 \
  --zip-level 0 \
  --vbmeta skip
```
