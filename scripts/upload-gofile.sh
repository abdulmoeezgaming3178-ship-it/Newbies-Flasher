#!/usr/bin/env bash
set -euo pipefail

# Ultra-fast, fault-tolerant Gofile uploader.
# Probes Gofile storage nodes by warm RTT, uploads over HTTP/1.1 + TCP_NODELAY
# (avoiding HTTP/2 flow-control throttling on multi-GB uploads), and automatically
# fails over across the top 3 lowest-latency servers + upload.gofile.io.
# Optional env vars: GOFILE_TOKEN, GOFILE_FOLDER_ID, GOFILE_ZONE.

[[ $# -eq 1 ]] || { echo "Usage: $(basename "$0") <file_path>" >&2; exit 1; }

SCRIPT_DIR="$(cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
FILE_PATH="$1"
[[ -f "$FILE_PATH" ]] || { echo "Error: File not found: $FILE_PATH" >&2; exit 1; }

log() { echo "[gofile] $*"; }

FILE_SIZE="$(stat -c %s "$FILE_PATH" 2>/dev/null || stat -f %z "$FILE_PATH")"
HUMAN_SIZE="$(numfmt --to=iec-i --suffix=B "$FILE_SIZE" 2>/dev/null || echo "${FILE_SIZE} bytes")"

upload_to_endpoint() {
    local endpoint="$1"
    local -a curl_args=(
        -fsSL
        --http1.1
        --tcp-nodelay
        --expect100-timeout 2
        --connect-timeout 15
        --speed-time 30
        --speed-limit 65536
        --retry 2
        --retry-delay 2
        -X POST
        "$endpoint"
        -F "file=@${FILE_PATH}"
    )

    if [[ -n "${GOFILE_TOKEN:-}" ]]; then
        curl_args+=(-H "Authorization: Bearer ${GOFILE_TOKEN}")
    fi
    if [[ -n "${GOFILE_FOLDER_ID:-}" ]]; then
        curl_args+=(-F "folderId=${GOFILE_FOLDER_ID}")
    fi

    curl "${curl_args[@]}"
}

# Build ranked endpoint list: top 3 fastest storage servers + global edge fallback
declare -a ENDPOINTS=()
while IFS= read -r srv; do
    srv="$(printf '%s' "$srv" | tr -d '\r\n ')"
    [[ -z "$srv" ]] && continue
    if [[ "$srv" == "upload" ]]; then
        url="https://upload.gofile.io/uploadfile"
    else
        url="https://${srv}.gofile.io/contents/uploadfile"
    fi
    # Avoid duplicates
    dup=0
    for existing in ${ENDPOINTS[@]+"${ENDPOINTS[@]}"}; do
        [[ "$existing" == "$url" ]] && dup=1 && break
    done
    (( dup == 0 )) && ENDPOINTS+=("$url")
done < <(python3 "${SCRIPT_DIR}/gofile_helper.py" best-servers "${GOFILE_ZONE:-auto}" 3 2>/dev/null || echo "upload")

FALLBACK_URL="https://upload.gofile.io/uploadfile"
dup=0
for existing in ${ENDPOINTS[@]+"${ENDPOINTS[@]}"}; do
    [[ "$existing" == "$FALLBACK_URL" ]] && dup=1 && break
done
(( dup == 0 )) && ENDPOINTS+=("$FALLBACK_URL")

RESPONSE=""
SUCCESS=0
UPLOAD_START_TS=0

for endpoint in "${ENDPOINTS[@]}"; do
    UPLOAD_START_TS="$(date +%s)"
    log "Uploading $(basename "$FILE_PATH") (${HUMAN_SIZE}) to ${endpoint}..."
    RESPONSE="$(upload_to_endpoint "$endpoint" || true)"
    if [[ -n "$RESPONSE" ]] && echo "$RESPONSE" | jq -e '.status == "ok" and (.data.downloadPage | type == "string" and length > 0)' >/dev/null 2>&1; then
        SUCCESS=1
        break
    fi
    log "Upload failed on ${endpoint}, trying next fastest server..."
done

if (( ! SUCCESS )); then
    echo "Error: Gofile upload failed across all endpoints. Last response: $RESPONSE" >&2
    exit 1
fi

ELAPSED=$(( $(date +%s) - UPLOAD_START_TS ))
(( ELAPSED < 1 )) && ELAPSED=1
SPEED_MBS=$(( FILE_SIZE / 1048576 / ELAPSED ))

DOWNLOAD_PAGE="$(echo "$RESPONSE" | jq -r '.data.downloadPage')"
FILE_NAME="$(echo "$RESPONSE" | jq -r '.data.name')"
FILE_MD5="$(echo "$RESPONSE" | jq -r '.data.md5 // empty')"

log "Upload successful in ${ELAPSED}s (~${SPEED_MBS} MiB/s)!"
log "Download Link: ${DOWNLOAD_PAGE}"

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    {
        echo "download_url=${DOWNLOAD_PAGE}"
        echo "file_name=${FILE_NAME}"
        echo "file_size=${FILE_SIZE}"
        echo "file_md5=${FILE_MD5}"
    } >> "$GITHUB_OUTPUT"
fi
