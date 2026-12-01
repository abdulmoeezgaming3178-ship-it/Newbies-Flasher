#!/usr/bin/env bash
set -euo pipefail

# Fastest multi-core archive extractor for ROM / IMGS packages.
# Extracts multi-file ZIP archives in parallel across all CPU cores (largest-first),
# with automatic fallback to multi-threaded 7z for non-standard compression methods.

usage() {
    echo "Usage: $(basename "$0") <archive_path> <dest_dir> [--delete-src]" >&2
    exit 1
}

[[ $# -ge 2 ]] || usage

ARCHIVE="$1"
DEST="$2"
DELETE_SRC=0
[[ "${3:-}" == "--delete-src" ]] && DELETE_SRC=1

[[ -f "$ARCHIVE" ]] || { echo "Error: Archive not found: $ARCHIVE" >&2; exit 1; }

SCRIPT_DIR="$(cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
export PATH="${REPO_ROOT}/bin:${PATH}"

mkdir -p "$DEST"
log() { echo "[extract] $*"; }

START_TS="$(date +%s)"
MAGIC="$(od -An -tx1 -N6 "$ARCHIVE" | tr -d ' \n')"

extract_zip_parallel() {
    python3 - "$ARCHIVE" "$DEST" <<'PY'
import os
import shutil
import subprocess
import sys
import zipfile
from concurrent.futures import ThreadPoolExecutor, as_completed

archive, dest = sys.argv[1], sys.argv[2]
unzip_bin = shutil.which("unzip")
if not unzip_bin:
    sys.exit(2)

try:
    with zipfile.ZipFile(archive, "r") as zf:
        infos = [i for i in zf.infolist() if not i.is_dir()]
except Exception:
    sys.exit(2)

if len(infos) < 2:
    sys.exit(2)

# Only use parallel unzip for standard Store (0) / Deflate (8) entries without glob characters
for i in infos:
    if i.compress_type not in (0, 8):
        sys.exit(2)
    if any(ch in i.filename for ch in "*?[]\\") or i.filename.startswith("/") or ".." in i.filename.split("/"):
        sys.exit(2)

# Pre-create directories once to prevent race conditions across parallel unzip workers
dirs = set()
for i in infos:
    parent = os.path.dirname(i.filename)
    if parent:
        dirs.add(os.path.join(dest, parent))
for d in dirs:
    os.makedirs(d, exist_ok=True)

# Largest-first scheduling maximizes multi-core utilization across huge .img files
infos.sort(key=lambda i: i.file_size, reverse=True)
workers = min(len(infos), max(2, os.cpu_count() or 4))
print(f"[extract] Extracting {len(infos)} ZIP entries in parallel across {workers} CPU cores...", flush=True)

def run_one(member: str) -> None:
    res = subprocess.run(
        [unzip_bin, "-oq", archive, member, "-d", dest],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE,
        text=True,
    )
    if res.returncode != 0:
        raise RuntimeError(f"unzip failed for {member}: {res.stderr.strip()}")

try:
    with ThreadPoolExecutor(max_workers=workers) as pool:
        futs = [pool.submit(run_one, i.filename) for i in infos]
        for fut in as_completed(futs):
            fut.result()
except Exception as exc:
    print(f"[extract] Parallel unzip fallback triggered ({exc})", flush=True)
    sys.exit(2)
PY
}

case "$MAGIC" in
    504b0304*|504b0506*)
        if ! extract_zip_parallel; then
            log "Extracting ZIP archive with multi-threaded 7z..."
            7z x -mmt=on -y -bd -o"$DEST" "$ARCHIVE" >/dev/null
        fi
        ;;
    28b52ffd*)
        log "Extracting ZSTD archive..."
        TAR_MAGIC="$(zstd -dc "$ARCHIVE" 2>/dev/null | dd bs=1 skip=257 count=5 2>/dev/null || true)"
        if [[ "$TAR_MAGIC" == "ustar" ]]; then
            zstd -T0 -dc "$ARCHIVE" | tar -xf - -C "$DEST"
        else
            zstd -T0 -dc "$ARCHIVE" > "${DEST}/super.img"
        fi
        ;;
    1f8b*)
        log "Extracting GZIP/TAR.GZ archive..."
        if command -v pigz >/dev/null 2>&1; then
            pigz -dc "$ARCHIVE" | tar -xf - -C "$DEST"
        else
            tar -xzf "$ARCHIVE" -C "$DEST"
        fi
        ;;
    fd377a585a00*)
        log "Extracting XZ/TAR.XZ archive (multi-threaded)..."
        xz -T0 -dc "$ARCHIVE" | tar -xf - -C "$DEST"
        ;;
    377abcaf271c*|52617221*)
        log "Extracting 7z/RAR archive with multi-threaded 7z..."
        7z x -mmt=on -y -bd -o"$DEST" "$ARCHIVE" >/dev/null
        ;;
    43724155*)
        log "Detected raw payload.bin (zero-copy move)..."
        mv -f "$ARCHIVE" "${DEST}/payload.bin"
        DELETE_SRC=0
        ;;
    *)
        log "Extracting archive via 7z..."
        7z x -mmt=on -y -bd -o"$DEST" "$ARCHIVE" >/dev/null || tar -xf "$ARCHIVE" -C "$DEST"
        ;;
esac

if (( DELETE_SRC )) && [[ -f "$ARCHIVE" ]]; then
    rm -f "$ARCHIVE"
fi

ELAPSED=$(( $(date +%s) - START_TS ))
log "Extraction complete in ${ELAPSED}s. Extracted contents:"
find "$DEST" -maxdepth 3 -type f -exec ls -lh {} +
