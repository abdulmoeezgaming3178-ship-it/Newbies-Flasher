#!/usr/bin/env bash
set -euo pipefail

# Ultra-fast universal downloader supporting direct URLs, Gofile, Pixeldrain,
# MediaFire, Google Drive, Dropbox, SourceForge, and Mega.nz.

usage() {
    echo "Usage: $(basename "$0") <url> <output_file>" >&2
    exit 1
}

[[ $# -eq 2 ]] || usage

SCRIPT_DIR="$(cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"

URL="$1"
OUT="$2"
OUT_DIR="$(dirname "$OUT")"
OUT_FILE="$(basename "$OUT")"
mkdir -p "$OUT_DIR"

log() { echo "[download] $*"; }

UA="Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
START_TS="$(date +%s)"

aria2_fetch() {
    local target_url="$1"
    shift || true
    if command -v aria2c >/dev/null 2>&1; then
        aria2c \
            --console-log-level=warn \
            --summary-interval=10 \
            -x 16 -s 16 -j 16 -k 4M \
            --min-split-size=4M \
            --disk-cache=128M \
            --file-allocation=none \
            --stream-piece-selector=geom \
            --disable-ipv6=true \
            --async-dns=true \
            --http-accept-gzip=false \
            --connect-timeout=15 \
            --timeout=60 \
            --max-tries=5 \
            --retry-wait=2 \
            --allow-overwrite=true \
            --auto-file-renaming=false \
            --check-certificate=true \
            -U "$UA" \
            "$@" \
            -d "$OUT_DIR" \
            -o "$OUT_FILE" \
            "$target_url" && return 0
        # If extra auth headers were passed, let caller handle its own fallback
        if (( $# > 0 )); then
            return 1
        fi
        log "aria2c failed, falling back to curl..."
    fi
    if (( $# > 0 )); then
        return 1
    fi
    curl -fSL --http1.1 --tcp-nodelay --connect-timeout 15 --retry 5 --retry-delay 2 \
        -A "$UA" \
        -o "$OUT" "$target_url"
}

case "$URL" in
    *gofile.io/d/*|*gofile.io/\?c=*)
        log "Detected Gofile link, resolving via Gofile helper..."
        GF_JSON="$(python3 "${SCRIPT_DIR}/gofile_helper.py" resolve "$URL")"
        TOKEN="$(echo "$GF_JSON" | jq -r '.token')"
        DIRECT_URL="$(echo "$GF_JSON" | jq -r '.link')"
        GF_NAME="$(echo "$GF_JSON" | jq -r '.name')"
        GF_UA="$(echo "$GF_JSON" | jq -r '.ua')"
        [[ -n "$DIRECT_URL" && "$DIRECT_URL" != "null" ]] \
            || { echo "Failed to resolve file link from Gofile URL: $URL" >&2; exit 1; }
        log "Downloading from Gofile: ${GF_NAME}..."
        aria2_fetch "$DIRECT_URL" \
            -U "$GF_UA" \
            --header="Cookie: accountToken=${TOKEN}" \
            --header="Referer: https://gofile.io/" \
            --header="Origin: https://gofile.io" \
        || curl -fSL --http1.1 --tcp-nodelay --connect-timeout 15 --retry 5 --retry-delay 2 \
            -A "$GF_UA" \
            -H "Cookie: accountToken=${TOKEN}" \
            -H "Referer: https://gofile.io/" \
            -H "Origin: https://gofile.io" \
            -o "$OUT" "$DIRECT_URL"
        ;;

    *pixeldrain.com/u/*)
        FILE_ID="$(echo "$URL" | sed -E 's|.*pixeldrain\.com/u/([^/?#]+).*|\1|')"
        DIRECT_URL="https://pixeldrain.com/api/file/${FILE_ID}?download"
        log "Detected Pixeldrain link, downloading via direct API..."
        aria2_fetch "$DIRECT_URL"
        ;;

    *drive.google.com*|*drive.usercontent.google.com*)
        log "Detected Google Drive link..."
        if ! command -v gdown >/dev/null 2>&1; then
            log "Installing gdown..."
            python3 -m pip install --quiet --no-cache-dir gdown
        fi
        FILE_ID="$(echo "$URL" | sed -nE 's|.*/d/([A-Za-z0-9_-]+).*|\1|p; s|.*[?&]id=([A-Za-z0-9_-]+).*|\1|p' | head -n 1)"
        if [[ -n "$FILE_ID" ]]; then
            gdown "https://drive.google.com/uc?id=${FILE_ID}" -O "$OUT"
        else
            gdown "$URL" -O "$OUT"
        fi
        ;;

    *mediafire.com/file/*)
        log "Detected MediaFire link, resolving direct download URL..."
        DIRECT_URL="$(curl -fsSL -A "$UA" "$URL" \
            | grep -oE 'https://download[0-9]+\.mediafire\.com/[^"'\'' ]+' | head -n 1 || true)"
        [[ -n "$DIRECT_URL" ]] || { echo "Failed to resolve MediaFire direct link" >&2; exit 1; }
        aria2_fetch "$DIRECT_URL"
        ;;

    *mega.nz/*)
        log "Detected Mega.nz link..."
        if ! command -v megadl >/dev/null 2>&1; then
            log "Installing megatools..."
            sudo apt-get update -qq && sudo apt-get install -y -qq --no-install-recommends megatools
        fi
        megadl --path "$OUT" "$URL"
        ;;

    *dropbox.com/*)
        if [[ "$URL" == *"dl=0"* ]]; then
            DIRECT_URL="${URL/dl=0/dl=1}"
        elif [[ "$URL" == *"dl=1"* ]]; then
            DIRECT_URL="$URL"
        elif [[ "$URL" == *"?"* ]]; then
            DIRECT_URL="${URL}&dl=1"
        else
            DIRECT_URL="${URL}?dl=1"
        fi
        log "Detected Dropbox link, downloading..."
        aria2_fetch "$DIRECT_URL"
        ;;

    *sourceforge.net/projects/*)
        log "Detected SourceForge link, resolving mirror..."
        DIRECT_URL="$(curl -fsSLI -A "$UA" -o /dev/null -w '%{url_effective}' "$URL")"
        aria2_fetch "$DIRECT_URL"
        ;;

    *)
        log "Downloading via 16-connection aria2c..."
        aria2_fetch "$URL"
        ;;
esac

[[ -s "$OUT" ]] || { echo "Error: Downloaded file is empty: $OUT" >&2; exit 1; }

# Reject tiny HTML error pages disguised as archives
FILE_SIZE="$(stat -c %s "$OUT" 2>/dev/null || stat -f %z "$OUT")"
if (( FILE_SIZE < 65536 )) && head -c 512 "$OUT" | grep -qiE '<(!doctype )?html'; then
    echo "Error: URL returned an HTML page instead of a downloadable archive (${FILE_SIZE} bytes)." >&2
    exit 1
fi

ELAPSED=$(( $(date +%s) - START_TS ))
(( ELAPSED < 1 )) && ELAPSED=1
SPEED_MBS=$(( FILE_SIZE / 1048576 / ELAPSED ))
HUMAN_SIZE="$(numfmt --to=iec-i --suffix=B "$FILE_SIZE" 2>/dev/null || echo "${FILE_SIZE} bytes")"
log "Download complete: ${HUMAN_SIZE} in ${ELAPSED}s (~${SPEED_MBS} MiB/s)"
