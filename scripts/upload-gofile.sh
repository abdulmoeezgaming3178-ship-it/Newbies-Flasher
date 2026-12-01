#!/usr/bin/env bash
set -euo pipefail

# Fastest Gofile uploader using Gofile's edge-routed upload fleet.
# Optional env vars: GOFILE_TOKEN, GOFILE_FOLDER_ID.

[[ $# -eq 1 ]] || { echo "Usage: $(basename "$0") <file_path>" >&2; exit 1; }

SCRIPT_DIR="$(cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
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

BEST_SERVER="$(python3 "${SCRIPT_DIR}/gofile_helper.py" best-server "${GOFILE_ZONE:-auto}" 2>/dev/null || echo "upload")"
if [[ -n "$BEST_SERVER" && "$BEST_SERVER" != "upload" ]]; then
    PRIMARY_URL="https://${BEST_SERVER}.gofile.io/contents/uploadfile"
else
    PRIMARY_URL="https://upload.gofile.io/uploadfile"
fi

log "Uploading $(basename "$FILE_PATH") to Gofile (${PRIMARY_URL})..."
RESPONSE="$(upload_to_endpoint "$PRIMARY_URL" || true)"

STATUS="$(echo "$RESPONSE" | jq -r '.status // empty' 2>/dev/null || true)"
if [[ "$STATUS" != "ok" && "$PRIMARY_URL" != "https://upload.gofile.io/uploadfile" ]]; then
    log "Selected server failed, falling back to upload.gofile.io..."
    RESPONSE="$(upload_to_endpoint "https://upload.gofile.io/uploadfile")"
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
        echo "upload_host=Gofile"
    } >> "$GITHUB_OUTPUT"
fi
