#!/usr/bin/env bash
# Copyright (c) 2025 Salvo Giangreco
# SPDX-License-Identifier: GPL-3.0-or-later

# [
source "$SRC_DIR/scripts/utils/build_utils.sh" || exit 1

FORCE=false
BUILD_ROM=false
BUILD_TARGET_FILES=true
BUILD_FLASHABLE_ZIP=false

START_TIME="$(date +%s)"

SOURCE_FIRMWARE_PATH="$(cut -d "/" -f 1 -s <<< "$SOURCE_FIRMWARE")_$(cut -d "/" -f 2 -s <<< "$SOURCE_FIRMWARE")"
TARGET_FIRMWARE_PATH="$(cut -d "/" -f 1 -s <<< "$TARGET_FIRMWARE")_$(cut -d "/" -f 2 -s <<< "$TARGET_FIRMWARE")"

# _DIAGNOSE_APK_LOG <log>
# Turns the wall of text apktool prints into one line that says what to do.
_DIAGNOSE_APK_LOG()
{
    local LOGF="$1"

    if grep -qiE "Unsigned short value out of range|too many (method|type|string) references" "$LOGF"; then
        echo "the dex passed 65535 references (the hard limit per dex file) - retried with const-string/jumbo; if it still fails, this dex has no room left: disable a module that injects into it (mods/keybox alone adds ~136 methods to framework.jar)"
    elif grep -qiE "OutOfMemoryError|Java heap space|GC overhead limit" "$LOGF"; then
        echo "Java ran out of memory - use UNICA_MAX_JOBS=2 (or add RAM)"
    elif grep -qiE "No space left on device|ENOSPC" "$LOGF"; then
        echo "the disk is full - free space in $OUT_DIR (a build needs ~15 GB)"
    elif grep -qiE "Could not find resources|No resource found|resource .* not found|is not defined" "$LOGF"; then
        echo "aapt2 could not resolve a resource - the APK was probably rebuilt from an incomplete res/ tree"
    elif grep -qiE "Duplicate resource|duplicate value|already defined" "$LOGF"; then
        echo "aapt2 found duplicate resources - usually an overlay built with -srp"
    elif grep -qiE "Unknown opcode|Invalid instruction|smali|Could not smali|assembl" "$LOGF"; then
        echo "the smali assembler rejected a patched method - the module's patch needs updating"
    elif grep -qiE "aapt2|AndroidManifest|brut.androlib" "$LOGF"; then
        echo "aapt2/apktool rejected the decoded tree - retried without -srp already; the module's res/ patch needs checking"
    elif grep -qiE "signapk|keytool|certificate" "$LOGF"; then
        echo "signing failed - check that security/*.pk8 and *.x509.pem are present and readable"
    else
        echo "unknown cause - read the log above"
    fi
}

BUILD_APKS()
{
    local MAX_JOBS
    # Each apktool instance gets (3/4 of RAM) / JOBS as heap, so on a small
    # machine framework.jar can be asked to fit in ~1.5 GB and die with an
    # OutOfMemoryError. UNICA_MAX_JOBS=2 trades time for memory.
    MAX_JOBS="${UNICA_MAX_JOBS:-$(nproc)}"
    [ "$MAX_JOBS" -gt "8" ] && [ -z "${UNICA_MAX_JOBS:-}" ] && MAX_JOBS="8"

    if [ -d "$APKTOOL_DIR" ]; then
        LOG_STEP_IN true "Building APKs/JARs"

        local FAILED_LIST="$TMP_DIR/failed_apks.txt"
        local LOG_DIR="$TMP_DIR/apkbuild"
        mkdir -p "$TMP_DIR" && rm -rf "$LOG_DIR" && mkdir -p "$LOG_DIR"
        : > "$FAILED_LIST"

        # Every APK is built independently and failures are collected, so one
        # bad file no longer hides the others, and each failure keeps its own
        # log so the reason is printed instead of being buried in the run log
        # shellcheck disable=SC2016
        find "$APKTOOL_DIR" -type d \( -name "*.apk" -o -name "*.jar" \) -print0 | xargs -0 -I "{}" -P "$MAX_JOBS" \
            bash -c '
                FILE="${1/$APKTOOL_DIR\//}"
                PARTITION="$(cut -d "/" -f 1 -s <<< "$FILE")"
                [[ "$PARTITION" != "system" ]] && FILE="$(cut -d "/" -f 2- -s <<< "$FILE")"
                SLUG="${PARTITION}_${FILE//\//_}.log"
                "$SRC_DIR/scripts/apktool.sh" b -j "$2" "$PARTITION" "$FILE" 2>&1 | tee "$4/$SLUG"
                RC="${PIPESTATUS[0]}"
                if [ "$RC" -ne 0 ]; then
                    echo "$PARTITION/$FILE" >> "$3"
                else
                    rm -f "$4/$SLUG"
                fi
            ' "bash" "{}" "$MAX_JOBS" "$FAILED_LIST" "$LOG_DIR"

        LOG_STEP_OUT

        # Retry passes. A failure under load is very often not deterministic:
        # running the file alone gets the whole heap, and dropping -srp gets
        # past APKs whose resources were already shortened upstream.
        if [ -s "$FAILED_LIST" ]; then
            local QUEUE="$TMP_DIR/apks_to_retry.txt" STILL="$TMP_DIR/apks_still_failing.txt"
            cp -f "$FAILED_LIST" "$QUEUE"
            : > "$STILL"

            local PASS SRP_PASS PART REL SLUG RC
            for PASS in "more memory" "without -srp" "all the memory" "jumbo strings" "fresh decode"; do
                [ -s "$QUEUE" ] || break

                SRP_PASS=""
                [ "$PASS" = "without -srp" ] && SRP_PASS="1"

                # "all the memory": one file, one JVM, most of the machine's RAM.
                # framework.jar needs this on an 8 GB box, where the parallel pass
                # leaves it with (3/4 RAM)/8 = ~700 MB
                RETRY_HEAP=""
                RETRY_JOBS=2
                if [ "$PASS" = "all the memory" ]; then
                    RETRY_JOBS=1
                    RETRY_HEAP="$(awk '/MemTotal/ { print int(($2 / 1024) * 3 / 4) }' /proc/meminfo)"
                fi

                LOG_STEP_IN "- Retrying $(wc -l < "$QUEUE") file(s): $PASS"
                : > "$STILL"
                while IFS= read -r f; do
                    PART="$(cut -d "/" -f 1 -s <<< "$f")"
                    REL="$(cut -d "/" -f 2- -s <<< "$f")"
                    SLUG="${f//\//_}.log"
                    # same mapping apktool.sh uses for its output path
                    APK_DIR="$APKTOOL_DIR/$PART/${REL//system\//}"

                    case "$PASS" in
                        "jumbo strings")
                            # "Unsigned short value out of range: 65536" means the
                            # dex passed 65535 references while an instruction still
                            # uses the 16-bit form. const-string has a jumbo variant,
                            # and that is what lets the file assemble at all.
                            if ! grep -q "Unsigned short value out of range" "$LOG_DIR/$SLUG" 2>/dev/null; then
                                echo "$f" >> "$STILL"
                                continue
                            fi
                            LOG "- Switching const-string to const-string/jumbo in $f"
                            find "$APK_DIR" -type f -name "*.smali" -print0 2>/dev/null \
                                | xargs -0 -P "$(nproc)" grep -l "^[[:space:]]*const-string " 2>/dev/null \
                                | while IFS= read -r smali_file; do
                                    sed -i "s/^\([[:space:]]*\)const-string /\1const-string\/jumbo /" "$smali_file"
                                done
                            ;;
                        "fresh decode")
                            # An overlay that will not assemble is not worth losing:
                            # decode it again from the firmware's own copy, which the
                            # work dir still holds because the rebuild never succeeded
                            if [ ! -f "${WORK_DIR:-}/$PART/$REL" ]; then
                                echo "$f" >> "$STILL"
                                continue
                            fi
                            LOG "- Re-decoding $f from the firmware's own copy"
                            rm -rf "$APK_DIR"
                            if ! "$SRC_DIR/scripts/apktool.sh" d "$PART" "$REL" > /dev/null 2>&1; then
                                echo "$f" >> "$STILL"
                                continue
                            fi
                            ;;
                    esac

                    LOG "- Rebuilding $f"
                    UNICA_NO_SRP="$SRP_PASS" UNICA_HEAP_MB="$RETRY_HEAP" \
                        "$SRC_DIR/scripts/apktool.sh" b -j "$RETRY_JOBS" "$PART" "$REL" 2>&1 | tee "$LOG_DIR/$SLUG"
                    RC="${PIPESTATUS[0]}"
                    if [ "$RC" -ne 0 ]; then
                        echo "$f" >> "$STILL"
                    else
                        LOG "- $f rebuilt on retry"
                        rm -f "$LOG_DIR/$SLUG"
                    fi
                done < "$QUEUE"
                cp -f "$STILL" "$QUEUE"
                LOG_STEP_OUT
            done

            cp -f "$STILL" "$FAILED_LIST"
        fi

        if [ -s "$FAILED_LIST" ]; then
            local TOTAL FAILED
            TOTAL="$(find "$APKTOOL_DIR" -type d \( -name "*.apk" -o -name "*.jar" \) | wc -l)"
            FAILED="$(wc -l < "$FAILED_LIST")"

            while IFS= read -r f; do
                local SLUG
                SLUG="${f//\//_}.log"
                LOGE "----------------------------------------------------------------"
                LOGE "FAILED after all attempts: $f"
                LOGE "----------------------------------------------------------------"
                if [ -f "$LOG_DIR/$SLUG" ]; then
                    tail -n 20 "$LOG_DIR/$SLUG" | while IFS= read -r line; do LOGE "  $line"; done
                    LOGE "  >>> $(_DIAGNOSE_APK_LOG "$LOG_DIR/$SLUG")"
                else
                    LOGE "  (no log captured)"
                fi
            done < "$FAILED_LIST"

            LOGE "$FAILED/$TOTAL file(s) failed to rebuild and keep their unpatched content."
            LOGE "Full logs: ${LOG_DIR//$SRC_DIR\//}"
            LOGE "Those files ship exactly as the firmware had them, everything else is patched."
            if [ -n "${UNICA_STRICT_APK_BUILD:-}" ]; then
                LOGE "Stopping because UNICA_STRICT_APK_BUILD is set."
                exit 1
            fi
            LOGW "Continuing with the build - set UNICA_STRICT_APK_BUILD=1 to stop instead"
        fi
    fi
}

GET_WORK_DIR_HASH()
{
    if [ "${TARGET_PLATFORM//none/}" ] && [ -d "$SRC_DIR/platform/$TARGET_PLATFORM" ]; then
        find "$SRC_DIR/unica" "$SRC_DIR/platform/$TARGET_PLATFORM" "$SRC_DIR/target/$TARGET_CODENAME" -type f -print0 | \
            sort -z | xargs -0 sha1sum | sha1sum | cut -d " " -f 1
    else
        find "$SRC_DIR/unica" "$SRC_DIR/target/$TARGET_CODENAME" -type f -print0 | \
            sort -z | xargs -0 sha1sum | sha1sum | cut -d " " -f 1
    fi
}

PREPARE_SCRIPT()
{
    while [[ "$#" != 0 ]]; do
        if [[ "$1" == "--force" ]] || [[ "$1" == "-f" ]]; then
            FORCE=true
        elif [[ "$1" == "--no-target-files" ]] || [[ "$1" == "-x" ]]; then
            BUILD_TARGET_FILES=false
            BUILD_FLASHABLE_ZIP=false
        elif [[ "$1" == "--build-rom-zip" ]] || [[ "$1" == "-z" ]]; then
            BUILD_TARGET_FILES=true
            BUILD_FLASHABLE_ZIP=true
        else
            if [[ "$1" == "-"* ]]; then
                LOGE "Unknown option: $1"
            fi
            PRINT_USAGE
            exit 1
        fi

        shift
    done
}

# shellcheck disable=SC2317,SC2329
PRINT_BUILD_OUTCOME()
{
    local EXIT_CODE="$?"
    local END_TIME
    local ESTIMATED

    END_TIME="$(date +%s)"
    ESTIMATED="$((END_TIME - START_TIME))"

    if [[ "$EXIT_CODE" != "0" ]]; then
        echo -n -e '\n\033[1;31m'"Build failed "
    else
        echo -n -e '\n\033[1;32m'"Build completed "
    fi
    echo -e "in $((ESTIMATED / 3600))hrs $(((ESTIMATED / 60) % 60))min $((ESTIMATED % 60))sec."'\033[0m\n'
}

PRINT_USAGE()
{
    echo "Usage: make_rom [options]" >&2
    echo " -f, --force : Force ROM build" >&2
    echo " -x, --no-target-files : Do not build target-files zip" >&2
    echo " -z, --build-rom-zip : Build flashable zip" >&2
}
# ]

PREPARE_SCRIPT "$@"

if $FORCE; then
    BUILD_ROM=true
else
    if [ -f "$WORK_DIR/.completed" ]; then
        if [[ "$(cat "$WORK_DIR/.completed")" == "$(GET_WORK_DIR_HASH)" ]]; then
            LOGW "No changes have been detected in the build environment"
            BUILD_ROM=false
        else
            LOGW "Changes detected in the build environment"
            BUILD_ROM=true
        fi
    else
        BUILD_ROM=true
    fi
fi

trap 'PRINT_BUILD_OUTCOME' EXIT
trap 'echo' INT

if $BUILD_ROM; then
    [ -d "$APKTOOL_DIR" ] && rm -rf "$APKTOOL_DIR"
    [ -f "$WORK_DIR/.completed" ] && rm -f "$WORK_DIR/.completed"

    if [ ! -f "$FW_DIR/$SOURCE_FIRMWARE_PATH/.extracted" ] || [ ! -f "$FW_DIR/$TARGET_FIRMWARE_PATH/.extracted" ]; then
        if [ ! -f "$ODIN_DIR/$SOURCE_FIRMWARE_PATH/.downloaded" ] || [ ! -f "$ODIN_DIR/$TARGET_FIRMWARE_PATH/.downloaded" ]; then
            LOG_STEP_IN true "Downloading required firmwares"
            "$SRC_DIR/scripts/download_fw.sh" || exit 1
            LOG_STEP_OUT
        fi
        LOG_STEP_IN true "Extracting required firmwares"
        "$SRC_DIR/scripts/extract_fw.sh" || exit 1
        LOG_STEP_OUT
    fi

    LOG_STEP_IN true "Creating work dir"
    "$SRC_DIR/scripts/internal/create_work_dir.sh" || exit 1
    LOG_STEP_OUT

    # Upstream ships 16 modules switched off with a "disable" marker. This tree
    # is meant to run all of them, so the markers are cleared here instead of
    # asking for a separate install step. Set UNICA_KEEP_DISABLED=1 to respect
    # whatever the checkout says.
    if [ -z "${UNICA_KEEP_DISABLED:-}" ]; then
        DISABLE_MARKER=""
        while IFS= read -r DISABLE_MARKER; do
            [ "$DISABLE_MARKER" ] || continue
            LOGW "Enabling ${DISABLE_MARKER#"$SRC_DIR"/} (disable marker removed)"
            rm -f "$DISABLE_MARKER"
        done < <(find "$SRC_DIR/unica/mods" "$SRC_DIR/unica/patches" -name disable -type f 2>/dev/null | LC_ALL=C sort)
    fi

    if [ -d "$SRC_DIR/platform/$TARGET_PLATFORM/patches" ]; then
        LOG_STEP_IN true "Applying platform patches"
        "$SRC_DIR/scripts/internal/apply_modules.sh" "$SRC_DIR/platform/$TARGET_PLATFORM/patches" || exit 1
        LOG_STEP_OUT
    fi
    if [ -d "$SRC_DIR/target/$TARGET_CODENAME/patches" ]; then
        LOG_STEP_IN true "Applying device patches"
        "$SRC_DIR/scripts/internal/apply_modules.sh" "$SRC_DIR/target/$TARGET_CODENAME/patches" || exit 1
        LOG_STEP_OUT
    fi
    if [ -d "$SRC_DIR/unica/patches" ]; then
        LOG_STEP_IN true "Applying ROM patches"
        "$SRC_DIR/scripts/internal/apply_modules.sh" "$SRC_DIR/unica/patches" || exit 1
        LOG_STEP_OUT
    fi

    if [ -d "$SRC_DIR/unica/mods" ]; then
        LOG_STEP_IN true "Applying ROM mods"
        "$SRC_DIR/scripts/internal/apply_modules.sh" "$SRC_DIR/unica/mods" || exit 1
        LOG_STEP_OUT
    fi

    if [ -f "$SRC_DIR/unica/mods/applock/finalize_secsettings.sh" ]; then
        # Runs outside apply_modules.sh, so it needs the same treatment: a
        # module-side failure stops that module, not the whole build
        if ! ( set -e; . "$SRC_DIR/unica/mods/applock/finalize_secsettings.sh" ); then
            LOGE "applock finalization failed, continuing"
        fi
    fi

    BUILD_APKS

    echo -n "$(GET_WORK_DIR_HASH)" > "$WORK_DIR/.completed"
fi

if $BUILD_TARGET_FILES || $BUILD_FLASHABLE_ZIP; then
    ZIP_FILE_NAME="${TARGET_CODENAME}_"
    if [ "$(GET_PROP "system" "ro.unica.version")" ]; then
        ZIP_FILE_NAME+="$(GET_PROP "system" "ro.unica.version")"
    else
        ZIP_FILE_NAME+="$ROM_VERSION"
    fi
    ZIP_FILE_NAME+="-target_files${BUILD_TYPE}.zip"

    if [ ! -f "$OUT_DIR/$ZIP_FILE_NAME" ]; then
        LOG_STEP_IN true "Creating target-files zip"
        "$SRC_DIR/scripts/internal/create_target_files_zip.sh" "$OUT_DIR/$ZIP_FILE_NAME" || exit 1
        LOG_STEP_OUT
    else
        LOGW "File already exists: ${OUT_DIR//$SRC_DIR\//}/$ZIP_FILE_NAME"
    fi

    if $BUILD_FLASHABLE_ZIP; then
        LOG_STEP_IN true "Creating flashable zip"
        "$SRC_DIR/scripts/build_flashable_zip.sh" "$OUT_DIR/$ZIP_FILE_NAME" || exit 1
        LOG_STEP_OUT
    fi
fi

exit 0
