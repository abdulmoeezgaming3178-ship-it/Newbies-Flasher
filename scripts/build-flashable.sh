#!/usr/bin/env bash
set -euo pipefail

# ---------------------------------------------------------------------------
# RapidFlasher Flashable ZIP Builder
# Flashing Script By Mehraan
# ---------------------------------------------------------------------------

SCRIPT_DIR="$(cd -- "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
export PATH="${REPO_ROOT}/bin:${PATH}"

TEMPLATE_DIR="${REPO_ROOT}/template"

WORK_DIR=""
OUTPUT_ZIP=""
DEVICE=""
CODENAME=""
VERSION=""
MAINTAINER=""
ZST_LEVEL="3"
ZIP_LEVEL="0"
VBMETA_MODE="skip"
DELETE_SRC=0

# Known Android logical partitions inside super (AOSP, Xiaomi, OPlus, Transsion, Moto)
LOGICAL_PARTITIONS=(
    "system" "system_ext" "product" "vendor" "odm"
    "system_dlkm" "vendor_dlkm" "odm_dlkm" "vendor_ext"
    "mi_ext"
    "my_bigball" "my_carrier" "my_company" "my_engineering"
    "my_heytap" "my_manifest" "my_preload" "my_product"
    "my_region" "my_stock" "my_version"
    "tr_carrier" "tr_company" "tr_mi" "tr_overlayfs"
    "tr_preload" "tr_product" "tr_region" "tr_theme"
    "tr_manifest" "tr_misc"
)

# Physical partitions that are typically NOT A/B-slotted
NON_SLOTTED_PARTITIONS=(
    "super" "cust" "logo" "recovery" "cache" "persist" "efs"
)

# Images that should never be flashed automatically
SKIP_PARTITIONS=(
    "super_empty" "userdata" "metadata" "cache"
)

log() { echo "[build] $*"; }
die() { echo "[ERROR] $*" >&2; exit 1; }

usage() {
    cat <<EOF
Usage: $(basename "$0") [options]

Options:
  --work-dir <dir>         Directory containing extracted .img files (or payload.bin)
  --output <path>          Output flashable ZIP path
  --device <name>          Device Name
  --codename <codename>    Device Codename (comma-separated for multiple)
  --version <version>      ROM / Firmware Version
  --maintainer <name>      Maintainer Name (optional)
  --zst-level <0-22>       Zstd compression level (0=raw/skip zstd, 1=fastest, 3=default, 19=max)
  --zip-level <0-9>        Zip compression level (0=store/fastest, 1-9=deflate non-.zst files)
  --vbmeta <mode>          AVB vbmeta action: skip (default), enable, or disable
  --delete-src             Delete source .img files after zstd compression to save disk
  -h, --help               Show this help
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --work-dir)    WORK_DIR="$2"; shift 2 ;;
        --output)      OUTPUT_ZIP="$2"; shift 2 ;;
        --device)      DEVICE="$2"; shift 2 ;;
        --codename)    CODENAME="$2"; shift 2 ;;
        --version)     VERSION="$2"; shift 2 ;;
        --maintainer)  MAINTAINER="$2"; shift 2 ;;
        --zst-level)   ZST_LEVEL="$2"; shift 2 ;;
        --zip-level)   ZIP_LEVEL="$2"; shift 2 ;;
        --vbmeta)      VBMETA_MODE="$2"; shift 2 ;;
        --delete-src)  DELETE_SRC=1; shift ;;
        -h|--help)     usage; exit 0 ;;
        *)             die "Unknown option: $1" ;;
    esac
done

[[ -n "$WORK_DIR" && -d "$WORK_DIR" ]] || die "--work-dir must point to an existing directory"
[[ -n "$OUTPUT_ZIP" ]]                 || die "--output is required"
[[ -n "$DEVICE" ]]                     || die "--device is required"
[[ -n "$CODENAME" ]]                   || die "--codename is required"
[[ -n "$VERSION" ]]                    || die "--version is required"

[[ "$ZST_LEVEL" =~ ^[0-9]+$ ]] && (( ZST_LEVEL >= 0 && ZST_LEVEL <= 22 )) \
    || die "--zst-level must be an integer between 0 and 22 (got: $ZST_LEVEL)"
[[ "$ZIP_LEVEL" =~ ^[0-9]$ ]] \
    || die "--zip-level must be an integer between 0 and 9 (got: $ZIP_LEVEL)"
case "$VBMETA_MODE" in
    skip|enable|disable) ;;
    *) die "--vbmeta must be one of: skip, enable, disable (got: $VBMETA_MODE)" ;;
esac

for dep in zstd stat; do
    command -v "$dep" >/dev/null 2>&1 || die "Required tool not found: $dep"
done
if ! command -v 7z >/dev/null 2>&1 && ! command -v zip >/dev/null 2>&1; then
    die "Required archiver not found: install 7z (p7zip-full) or zip"
fi

NPROC="$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)"
BUILD_START_TS="$(date +%s)"

WORK_DIR="$(cd -- "$WORK_DIR" && pwd -P)"
mkdir -p "$(dirname "$OUTPUT_ZIP")"
OUTPUT_ZIP="$(cd -- "$(dirname "$OUTPUT_ZIP")" && pwd -P)/$(basename "$OUTPUT_ZIP")"

STAGE_DIR="$(mktemp -d "${WORK_DIR}/.rf_stage.XXXXXX")"
cleanup() { rm -rf "$STAGE_DIR"; }
trap cleanup EXIT INT TERM

in_array() {
    local needle="$1"; shift
    local item
    for item in "$@"; do
        [[ "$item" == "$needle" ]] && return 0
    done
    return 1
}

fast_copy() {
    local src="$1" dest="$2"
    ln -f "$src" "$dest" 2>/dev/null || cp -f "$src" "$dest"
}

is_sparse_img() {
    local file="$1"
    local magic
    magic="$(od -An -tx1 -N4 "$file" 2>/dev/null | tr -d ' \n')"
    [[ "$magic" == "3aff26ed" ]]
}

unsparse_if_needed() {
    local img="$1"
    if is_sparse_img "$img"; then
        command -v simg2img >/dev/null 2>&1 || die "Sparse image detected ($img) but simg2img not found"
        log "Converting sparse image to raw: $(basename "$img")"
        local raw_tmp="${img}.raw.tmp"
        simg2img "$img" "$raw_tmp"
        mv -f "$raw_tmp" "$img"
    fi
}

unsparse_many() {
    local -a sparse_list=()
    local img
    for img in "$@"; do
        if is_sparse_img "$img"; then
            sparse_list+=("$img")
        fi
    done
    (( ${#sparse_list[@]} > 0 )) || return 0

    command -v simg2img >/dev/null 2>&1 || die "Sparse image detected (${sparse_list[0]}) but simg2img not found"
    log "Converting ${#sparse_list[@]} sparse image(s) to raw in parallel..."

    local -a pids=()
    local running=0
    for img in "${sparse_list[@]}"; do
        (
            local raw_tmp="${img}.raw.tmp"
            simg2img "$img" "$raw_tmp"
            mv -f "$raw_tmp" "$img"
        ) &
        pids+=("$!")
        running=$((running + 1))
        if (( running >= NPROC )); then
            wait "${pids[0]}" || die "simg2img failed"
            pids=("${pids[@]:1}")
            running=$((running - 1))
        fi
    done
    local pid
    for pid in "${pids[@]}"; do
        wait "$pid" || die "simg2img failed"
    done
}

compress_zst() {
    local src="$1" dst="$2" threads="${3:-0}"
    local -a zargs=("-T${threads}" "-q" "-f")
    if (( ZST_LEVEL >= 20 )); then
        zargs+=("--ultra" "-${ZST_LEVEL}")
    else
        zargs+=("-${ZST_LEVEL}")
    fi
    zstd "${zargs[@]}" "$src" -o "$dst"
    if (( DELETE_SRC )); then
        rm -f "$src"
    fi
}

get_size() {
    stat -c %s "$1" 2>/dev/null || stat -f %z "$1"
}

# 1. If payload.bin is present and no .img files exist yet, unpack it with otaripper
if ! find "$WORK_DIR" -maxdepth 3 -name "*.img" -print -quit | grep -q .; then
    PAYLOAD_BIN="$(find "$WORK_DIR" -maxdepth 3 -name "payload.bin" -print -quit || true)"
    if [[ -n "$PAYLOAD_BIN" ]]; then
        command -v otaripper >/dev/null 2>&1 || die "payload.bin found but otaripper not installed"
        log "Extracting payload.bin using otaripper..."
        otaripper -o "$WORK_DIR" "$PAYLOAD_BIN"
        (( DELETE_SRC )) && rm -f "$PAYLOAD_BIN"
    fi
fi

# 2. Discover all .img files (supports flat or nested directories inside imgs.zip)
declare -A IMG_MAP=()
while IFS= read -r -d '' img_path; do
    base="$(basename "$img_path" .img)"
    if in_array "$base" "${SKIP_PARTITIONS[@]}"; then
        log "Skipping excluded image: ${base}.img"
        continue
    fi
    if [[ -z "${IMG_MAP[$base]:-}" ]]; then
        IMG_MAP["$base"]="$img_path"
    fi
done < <(find "$WORK_DIR" -maxdepth 4 -not -path "${STAGE_DIR}/*" -type f -name "*.img" -print0 | sort -z)

(( ${#IMG_MAP[@]} > 0 )) || die "No .img files found in $WORK_DIR"
log "Found ${#IMG_MAP[@]} partition image(s): ${!IMG_MAP[*]}"

# 3. Classify into super mode vs logical partitions mode + physical images
USE_SUPER_IMG=0
declare -a FOUND_LOGICAL=()
declare -a FOUND_PHYSICAL=()

if [[ -n "${IMG_MAP[super]:-}" ]]; then
    USE_SUPER_IMG=1
    log "Mode: Full super.img flashing"
fi

for part in "${!IMG_MAP[@]}"; do
    [[ "$part" == "super" ]] && continue
    if in_array "$part" "${LOGICAL_PARTITIONS[@]}"; then
        if (( ! USE_SUPER_IMG )); then
            FOUND_LOGICAL+=("$part")
        fi
    else
        FOUND_PHYSICAL+=("$part")
    fi
done

# Sort arrays deterministically for clean output
if (( ${#FOUND_LOGICAL[@]} > 0 )); then
    mapfile -t FOUND_LOGICAL < <(printf '%s\n' "${FOUND_LOGICAL[@]}" | sort)
fi
if (( ${#FOUND_PHYSICAL[@]} > 0 )); then
    mapfile -t FOUND_PHYSICAL < <(printf '%s\n' "${FOUND_PHYSICAL[@]}" | sort)
fi

# 4. Stage RapidFlasher META-INF
META_ANDROID="${STAGE_DIR}/META-INF/com/google/android"
mkdir -p "$META_ANDROID"
cp -f "${TEMPLATE_DIR}/META-INF/com/google/android/update-binary" "${META_ANDROID}/update-binary"
chmod 0755 "${META_ANDROID}/update-binary"

if [[ "$VBMETA_MODE" != "skip" && -f "${TEMPLATE_DIR}/META-INF/bin/avbctl" ]]; then
    mkdir -p "${STAGE_DIR}/META-INF/bin"
    cp -f "${TEMPLATE_DIR}/META-INF/bin/avbctl" "${STAGE_DIR}/META-INF/bin/avbctl"
    chmod 0755 "${STAGE_DIR}/META-INF/bin/avbctl"
    log "Bundled avbctl for vbmeta mode: ${VBMETA_MODE}"
fi

# 5. Stage physical/boot/firmware images (hardlink = instant, 0 extra space)
if (( ${#FOUND_PHYSICAL[@]} > 0 )); then
    mkdir -p "${STAGE_DIR}/images"
    for part in "${FOUND_PHYSICAL[@]}"; do
        fast_copy "${IMG_MAP[$part]}" "${STAGE_DIR}/images/${part}.img"
    done
    log "Staged ${#FOUND_PHYSICAL[@]} physical/boot/firmware image(s)"
fi

# 6. Prepare super / logical partitions & compress with zstd -T0
SUPER_IS_SPARSE=0
declare -A LOGICAL_SIZES=()

if (( USE_SUPER_IMG )); then
    SUPER_SRC="${IMG_MAP[super]}"
    if (( ZST_LEVEL == 0 )); then
        if is_sparse_img "$SUPER_SRC"; then
            SUPER_IS_SPARSE=1
        fi
        fast_copy "$SUPER_SRC" "${STAGE_DIR}/super.img"
        log "Staged super.img (raw/sparse, zstd skipped)"
    else
        unsparse_if_needed "$SUPER_SRC"
        log "Compressing super.img with zstd -T0 -${ZST_LEVEL}..."
        compress_zst "$SUPER_SRC" "${STAGE_DIR}/super.img.zst"
    fi
elif (( ${#FOUND_LOGICAL[@]} > 0 )); then
    # Bundle ARM64 static lptools for dynamic partition management
    mkdir -p "${STAGE_DIR}/META-INF/bin/lptools"
    cp -f "${TEMPLATE_DIR}/META-INF/bin/lptools/lpdump"  "${STAGE_DIR}/META-INF/bin/lptools/lpdump"
    cp -f "${TEMPLATE_DIR}/META-INF/bin/lptools/lpmake"  "${STAGE_DIR}/META-INF/bin/lptools/lpmake"
    cp -f "${TEMPLATE_DIR}/META-INF/bin/lptools/lptools" "${STAGE_DIR}/META-INF/bin/lptools/lptools"
    chmod 0755 "${STAGE_DIR}/META-INF/bin/lptools/"*

    # Emit prep_super.sh (unmounts mounted logical partitions, clears Virtual A/B COW & opposite slot)
    cat > "${STAGE_DIR}/META-INF/bin/prep_super.sh" <<'EOF'
#!/sbin/sh
LPTOOLS="/tmp/lptools/lptools"
chmod 0755 "$LPTOOLS" 2>/dev/null || true
[ -x "$LPTOOLS" ] || exit 0

for mp in /system /system_root /system_ext /product /vendor /odm \
          /system_dlkm /vendor_dlkm /odm_dlkm /mi_ext \
          /my_bigball /my_carrier /my_company /my_engineering \
          /my_heytap /my_manifest /my_preload /my_product \
          /my_region /my_stock /my_version \
          /tr_carrier /tr_company /tr_mi /tr_overlayfs \
          /tr_preload /tr_product /tr_region /tr_theme \
          /tr_manifest /tr_misc; do
    umount "$mp" 2>/dev/null || true
done

"$LPTOOLS" clear-cow >/dev/null 2>&1 || true

for part in "$@"; do
    for suf in "_a" "_b" ""; do
        "$LPTOOLS" unmap "${part}${suf}" >/dev/null 2>&1 || true
        "$LPTOOLS" remove "${part}${suf}" >/dev/null 2>&1 || true
    done
done
rm -f /tmp/prep_super.sh 2>/dev/null || true
exit 0
EOF
    chmod 0755 "${STAGE_DIR}/META-INF/bin/prep_super.sh"

    # Unsparse any sparse logical images in parallel before reading raw sizes
    declare -a LOGICAL_SRCS=()
    for part in "${FOUND_LOGICAL[@]}"; do
        LOGICAL_SRCS+=("${IMG_MAP[$part]}")
    done
    unsparse_many "${LOGICAL_SRCS[@]}"

    # Build dynamic_partitions_op_list in deterministic sorted order
    OP_LIST="${STAGE_DIR}/dynamic_partitions_op_list"
    echo "auto_detect_active_slot" > "$OP_LIST"

    for part in "${FOUND_LOGICAL[@]}"; do
        src="${IMG_MAP[$part]}"
        sz="$(get_size "$src")"
        LOGICAL_SIZES["$part"]="$sz"
        echo "resize ${part} ${sz}" >> "$OP_LIST"
    done

    if (( ZST_LEVEL == 0 )); then
        for part in "${FOUND_LOGICAL[@]}"; do
            fast_copy "${IMG_MAP[$part]}" "${STAGE_DIR}/${part}.img"
            log "Staged ${part}.img (${LOGICAL_SIZES[$part]} bytes, zstd skipped)"
        done
    else
        # Sort compression queue largest-first to eliminate multi-core tail stalls
        mapfile -t COMPRESS_ORDER < <(
            for part in "${FOUND_LOGICAL[@]}"; do
                printf '%s\t%s\n' "${LOGICAL_SIZES[$part]}" "$part"
            done | sort -rn | cut -f2
        )

        # At high CPU-bound levels (>=12) on >=4 cores, run 2 concurrent zstd jobs
        # to eliminate end-of-file thread starvation; at fast levels (<12), run zstd -T0 sequentially.
        if (( ZST_LEVEL >= 12 && NPROC >= 4 && ${#COMPRESS_ORDER[@]} >= 2 )); then
            PER_JOB_THREADS=$(( (NPROC + 1) / 2 ))
            log "Compressing ${#COMPRESS_ORDER[@]} partition(s) (2 parallel zstd -T${PER_JOB_THREADS} -${ZST_LEVEL} jobs, largest-first)..."
            declare -a ZPIDS=()
            for part in "${COMPRESS_ORDER[@]}"; do
                src="${IMG_MAP[$part]}"
                log "Compressing ${part}.img (${LOGICAL_SIZES[$part]} bytes) with zstd -T${PER_JOB_THREADS} -${ZST_LEVEL}..."
                compress_zst "$src" "${STAGE_DIR}/${part}.img.zst" "$PER_JOB_THREADS" &
                ZPIDS+=("$!")
                if (( ${#ZPIDS[@]} >= 2 )); then
                    done_pid=""
                    if (( BASH_VERSINFO[0] > 5 || (BASH_VERSINFO[0] == 5 && BASH_VERSINFO[1] >= 1) )); then
                        wait -n -p done_pid || die "zstd compression failed"
                    else
                        done_pid="${ZPIDS[0]}"
                        wait "$done_pid" || die "zstd compression failed"
                    fi
                    declare -a ALIVE=()
                    for pid in "${ZPIDS[@]}"; do
                        [[ "$pid" != "$done_pid" ]] && ALIVE+=("$pid")
                    done
                    ZPIDS=("${ALIVE[@]}")
                fi
            done
            for pid in "${ZPIDS[@]}"; do
                wait "$pid" || die "zstd compression failed"
            done
        else
            for part in "${COMPRESS_ORDER[@]}"; do
                src="${IMG_MAP[$part]}"
                log "Compressing ${part}.img (${LOGICAL_SIZES[$part]} bytes) with zstd -T0 -${ZST_LEVEL}..."
                compress_zst "$src" "${STAGE_DIR}/${part}.img.zst" 0
            done
        fi
    fi
fi

# 7. Generate RapidFlasher updater-script (Flashing Script By Mehraan, NO logo)
esc() { printf '%s' "${1//\"/\\\"}"; }
UPDATER_SCRIPT="${META_ANDROID}/updater-script"
{
    echo 'ui_print "============================================"'
    echo 'ui_print "Flashing Script By Mehraan"'
    echo "ui_print \"Device     : $(esc "$DEVICE")\""
    echo "ui_print \"Codename   : $(esc "$CODENAME")\""
    echo "ui_print \"Version    : $(esc "$VERSION")\""
    if [[ -n "$MAINTAINER" ]]; then
        echo "ui_print \"Maintainer : $(esc "$MAINTAINER")\""
    fi
    if [[ "$VBMETA_MODE" != "skip" ]]; then
        echo "ui_print \"Vbmeta     : ${VBMETA_MODE}\""
    fi
    echo 'ui_print "============================================"'
    echo 'ui_print " "'
    echo ""
    echo "verify_device \"$(esc "$CODENAME")\""
    echo ""

    if (( USE_SUPER_IMG )); then
        echo 'show_progress "0.1" "2"'
        echo 'ui_print "- Flashing super..."'
        echo 'show_progress "0.7" "40"'
        if (( ZST_LEVEL == 0 )); then
            if (( SUPER_IS_SPARSE )); then
                echo 'package_flash_partition "2" "super.img" "/dev/block/by-name/super"'
            else
                echo 'package_extract_file "super.img" "/dev/block/by-name/super"'
            fi
        else
            echo 'package_flash_partition "0" "super.img.zst" "/dev/block/by-name/super"'
        fi
        echo ""
    elif (( ${#FOUND_LOGICAL[@]} > 0 )); then
        echo 'show_progress "0.1" "5"'
        echo 'ui_print "- Preparing dynamic partitions..."'
        echo 'package_extract_file "META-INF/bin/lptools/lptools" "/tmp/lptools/lptools"'
        echo 'package_extract_file "META-INF/bin/prep_super.sh" "/tmp/prep_super.sh"'
        printf 'run_program "/tmp/prep_super.sh"'
        for part in "${FOUND_LOGICAL[@]}"; do
            printf ' "%s"' "$part"
        done
        printf '\n'
        echo 'update_dynamic_partitions "dynamic_partitions_op_list"'
        echo ""

        echo 'show_progress "0.7" "40"'
        for part in "${FOUND_LOGICAL[@]}"; do
            echo "ui_print \"- Flashing ${part}...\""
            if (( ZST_LEVEL == 0 )); then
                echo "package_extract_file \"${part}.img\" \"/dev/block/mapper/${part}\${SLOT}\""
            else
                echo "package_flash_partition \"0\" \"${part}.img.zst\" \"/dev/block/mapper/${part}\${SLOT}\""
            fi
        done
        echo ""
    fi

    if (( ${#FOUND_PHYSICAL[@]} > 0 )); then
        echo 'show_progress "0.9" "10"'
        echo 'ui_print "- Flashing boot & firmware images..."'
        for part in "${FOUND_PHYSICAL[@]}"; do
            echo "ui_print \"- Flashing ${part}...\""
            if in_array "$part" "${NON_SLOTTED_PARTITIONS[@]}"; then
                echo "package_extract_file \"images/${part}.img\" \"/dev/block/by-name/${part}\""
            else
                echo "package_extract_file \"images/${part}.img\" \"/dev/block/by-name/${part}\${SLOT}\""
            fi
        done
        echo ""
    fi

    if [[ "$VBMETA_MODE" == "disable" ]]; then
        echo 'show_progress "0.95" "2"'
        echo 'ui_print "- Disabling AVB vbmeta..."'
        echo 'disable_vbmeta'
        echo ""
    elif [[ "$VBMETA_MODE" == "enable" ]]; then
        echo 'show_progress "0.95" "2"'
        echo 'ui_print "- Enabling AVB vbmeta..."'
        echo 'enable_vbmeta'
        echo ""
    fi

    echo 'show_progress "1.0" "1"'
    echo 'ui_print " "'
    echo 'ui_print "============================================"'
    echo 'ui_print "Flashing completed successfully!"'
    echo 'ui_print "============================================"'
} > "$UPDATER_SCRIPT"

# 8. Pack final flashable.zip (multi-threaded 7z with META-INF first; never re-compress .zst)
PACK_START_TS="$(date +%s)"
log "Packaging ${OUTPUT_ZIP} (zip level: -${ZIP_LEVEL})..."
rm -f "$OUTPUT_ZIP"
(
    cd "$STAGE_DIR"
    if command -v 7z >/dev/null 2>&1; then
        shopt -s nullglob
        declare -a NON_ZST_ITEMS=("META-INF")
        declare -a ZST_ITEMS=()
        for item in *; do
            [[ "$item" == "META-INF" ]] && continue
            if [[ "$item" == *.zst ]]; then
                ZST_ITEMS+=("$item")
            else
                NON_ZST_ITEMS+=("$item")
            fi
        done

        OUT_DIR="$(dirname "$OUTPUT_ZIP")"
        if (( ZIP_LEVEL == 0 )); then
            7z a -tzip -mx=0 -mmt=on -bd -w"$OUT_DIR" "$OUTPUT_ZIP" "${NON_ZST_ITEMS[@]}" ${ZST_ITEMS[@]+"${ZST_ITEMS[@]}"} >/dev/null
        else
            7z a -tzip -mm=Deflate -mx="${ZIP_LEVEL}" -mmt=on -bd -w"$OUT_DIR" "$OUTPUT_ZIP" "${NON_ZST_ITEMS[@]}" >/dev/null
            if (( ${#ZST_ITEMS[@]} > 0 )); then
                7z a -tzip -mx=0 -mmt=on -bd -w"$OUT_DIR" "$OUTPUT_ZIP" "${ZST_ITEMS[@]}" >/dev/null
            fi
        fi
    else
        zip "-${ZIP_LEVEL}" -r -q -n .zst "$OUTPUT_ZIP" .
    fi
)

PACK_ELAPSED=$(( $(date +%s) - PACK_START_TS ))
BUILD_ELAPSED=$(( $(date +%s) - BUILD_START_TS ))
FINAL_SIZE="$(get_size "$OUTPUT_ZIP")"
log "Built flashable ZIP: ${OUTPUT_ZIP} ($(numfmt --to=iec-i --suffix=B "$FINAL_SIZE" 2>/dev/null || echo "${FINAL_SIZE} bytes")) [pack: ${PACK_ELAPSED}s, total build: ${BUILD_ELAPSED}s]"
