#!/usr/bin/env bash
set -euo pipefail

# Fastest Gofile uploader using Gofile's edge-routed upload fleet.
# Optional env vars: GOFILE_TOKEN, GOFILE_FOLDER_ID.

[[ $# -eq 1 ]] || { echo "Usage: $(basename "$0") <file_path>" >&2; exit 1; }

FILE_PATH="$1"
[[ -f "$FILE_PATH" ]] || { echo "Error: File not found: $FILE_PATH" >&2; exit 1; }

log() { echo "[gofile] $*"; }

upload_to_endpoint() {
    local endpoint="$1"
    local -a curl_args=(
        -fsSL
        --retry 3
        --retry-delay 5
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

log "Uploading $(basename "$FILE_PATH") to Gofile..."
RESPONSE="$(upload_to_endpoint "https://upload.gofile.io/uploadfile" || true)"

STATUS="$(echo "$RESPONSE" | jq -r '.status // empty' 2>/dev/null || true)"
if [[ "$STATUS" != "ok" ]]; then
    log "Primary edge endpoint failed, querying Gofile server list..."
    SERVER="$(curl -fsSL "https://api.gofile.io/servers" \
        | jq -r '([.data.servers[] | select(.zone == "na")][0].name // .data.servers[0].name) // empty')"
    [[ -n "$SERVER" ]] || { echo "Error: Unable to retrieve Gofile server list." >&2; exit 1; }
    log "Retrying upload via server: ${SERVER}..."
    RESPONSE="$(upload_to_endpoint "https://${SERVER}.gofile.io/contents/uploadfile")"
    STATUS="$(echo "$RESPONSE" | jq -r '.status // empty' 2>/dev/null || true)"
fi

if [[ "$STATUS" != "ok" ]]; then
    echo "Error: Gofile upload failed: $RESPONSE" >&2
    exit 1
fi

DOWNLOAD_PAGE="$(echo "$RESPONSE" | jq -r '.data.downloadPage')"
FILE_NAME="$(echo "$RESPONSE" | jq -r '.data.name')"
FILE_MD5="$(echo "$RESPONSE" | jq -r '.data.md5 // empty')"
FILE_SIZE="$(stat -c %s "$FILE_PATH" 2>/dev/null || stat -f %z "$FILE_PATH")"

log "Upload successful!"
log "Download Link: ${DOWNLOAD_PAGE}"

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    {
        echo "download_url=${DOWNLOAD_PAGE}"
        echo "file_name=${FILE_NAME}"
        echo "file_size=${FILE_SIZE}"
        echo "file_md5=${FILE_MD5}"
    } >> "$GITHUB_OUTPUT"
fi
