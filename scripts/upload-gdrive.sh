#!/usr/bin/env bash
set -euo pipefail

# Fastest Google Drive uploader via rclone (128 MiB chunked upload).
# Required env var:  RCLONE_CONF (contents of rclone.conf)
# Optional env vars: GDRIVE_FOLDER_ID (target Drive folder ID or URL), GDRIVE_PATH (subfolder), GDRIVE_REMOTE (remote name)

[[ $# -eq 1 ]] || { echo "Usage: $(basename "$0") <file_path>" >&2; exit 1; }

FILE_PATH="$1"
[[ -f "$FILE_PATH" ]] || { echo "Error: File not found: $FILE_PATH" >&2; exit 1; }
[[ -n "${RCLONE_CONF:-}" ]] || { echo "Error: RCLONE_CONF secret is not set." >&2; exit 1; }

log() { echo "[upload-gdrive] $*"; }

if ! command -v rclone >/dev/null 2>&1; then
    log "Installing latest rclone..."
    TMP_RC="$(mktemp -d)"
    mkdir -p /tmp/rclone_bin
    curl -fsSL "https://downloads.rclone.org/rclone-current-linux-amd64.zip" -o "${TMP_RC}/rclone.zip"
    unzip -oqj "${TMP_RC}/rclone.zip" '*/rclone' -d /tmp/rclone_bin
    chmod 0755 /tmp/rclone_bin/rclone
    export PATH="/tmp/rclone_bin:${PATH}"
    rm -rf "$TMP_RC"
fi

RCLONE_CFG="$(mktemp)"
cleanup() { rm -f "$RCLONE_CFG"; }
trap cleanup EXIT INT TERM
chmod 0600 "$RCLONE_CFG"
printf '%s\n' "$RCLONE_CONF" | tr -d '\r' > "$RCLONE_CFG"

REMOTE="$(printf '%s' "${GDRIVE_REMOTE:-}" | tr -d '\r\n' | sed 's/:$//')"
if [[ -z "$REMOTE" ]]; then
    REMOTE="$(sed -n 's/^\[\([^]]*\)\].*/\1/p' "$RCLONE_CFG" | head -n 1 || true)"
fi
[[ -n "$REMOTE" ]] || { echo "Error: Could not find a [remote] section in RCLONE_CONF." >&2; exit 1; }

FOLDER_ID="$(printf '%s' "${GDRIVE_FOLDER_ID:-}" | tr -d '\r\n ')"
if [[ "$FOLDER_ID" =~ /folders/([^/?#]+) ]]; then
    FOLDER_ID="${BASH_REMATCH[1]}"
fi

DRIVE_PATH="$(printf '%s' "${GDRIVE_PATH:-}" | tr -d '\r\n')"
DRIVE_PATH="${DRIVE_PATH#/}"
DRIVE_PATH="${DRIVE_PATH%/}"

FILE_NAME="$(basename "$FILE_PATH")"
FILE_SIZE="$(stat -c %s "$FILE_PATH" 2>/dev/null || stat -f %z "$FILE_PATH")"
FILE_MD5="$(md5sum "$FILE_PATH" 2>/dev/null | awk '{print $1}' || true)"

DEST="${REMOTE}:"
if [[ -n "$DRIVE_PATH" ]]; then
    DEST="${REMOTE}:${DRIVE_PATH}"
fi

BASE_ARGS=(--config "$RCLONE_CFG")
if [[ -n "$FOLDER_ID" ]]; then
    BASE_ARGS+=(--drive-root-folder-id "$FOLDER_ID")
fi

RCLONE_ARGS=(
    "${BASE_ARGS[@]}"
    --no-traverse
    --drive-chunk-size 128M
    --buffer-size 64M
    --transfers 1
    --retries 5
    --retries-sleep 10s
    --low-level-retries 10
    --stats 15s
    --stats-one-line
)

LINK_TARGET="${DEST}/${FILE_NAME}"
[[ "$DEST" == "${REMOTE}:" ]] && LINK_TARGET="${REMOTE}:${FILE_NAME}"

log "Uploading ${FILE_NAME} to Google Drive (${LINK_TARGET})..."
rclone copyto "$FILE_PATH" "$LINK_TARGET" "${RCLONE_ARGS[@]}"

DOWNLOAD_URL="$(rclone link "$LINK_TARGET" "${BASE_ARGS[@]}" 2>/dev/null || true)"
if [[ -z "$DOWNLOAD_URL" ]]; then
    FILE_ID="$(rclone lsjson "$LINK_TARGET" "${BASE_ARGS[@]}" 2>/dev/null | jq -r '.[0].ID // empty' 2>/dev/null || true)"
    if [[ -n "$FILE_ID" ]]; then
        DOWNLOAD_URL="https://drive.google.com/file/d/${FILE_ID}/view"
    else
        DOWNLOAD_URL="Uploaded to Google Drive: ${LINK_TARGET}"
    fi
fi

log "Upload successful!"
log "Download Link: ${DOWNLOAD_URL}"

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    {
        echo "download_url=${DOWNLOAD_URL}"
        echo "file_name=${FILE_NAME}"
        echo "file_size=${FILE_SIZE}"
        echo "file_md5=${FILE_MD5}"
        echo "upload_host=Google Drive"
    } >> "$GITHUB_OUTPUT"
fi
