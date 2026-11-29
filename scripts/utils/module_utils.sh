# Copyright (c) 2025 Salvo Giangreco
# SPDX-License-Identifier: GPL-3.0-or-later

# [
source "$SRC_DIR/scripts/utils/smali_utils.sh"
# ]

# ABORT <message>
# Stops the build process, additionally prints a log message if supplied.
ABORT()
{
    if [ "$1" ]; then
        LOGE "$1"
    fi
    return 1
}

# APPLY_PATCH <partition> <apk/jar> <patch>
# Applies a unified diff patch to the provided APK/JAR decoded directory.
APPLY_PATCH()
{
    _CHECK_NON_EMPTY_PARAM "PARTITION" "$1" || return 1
    _CHECK_NON_EMPTY_PARAM "FILE" "$2" || return 1
    _CHECK_NON_EMPTY_PARAM "PATCH" "$3" || return 1

    local PARTITION="$1"
    local FILE="$2"
    local PATCH="$3"

    if ! IS_VALID_PARTITION_NAME "$PARTITION"; then
        LOGE "\"$PARTITION\" is not a valid partition name"
        return 1
    fi

    if [ ! -f "$PATCH" ]; then
        LOGE "File not found: ${PATCH//$SRC_DIR\//}"
        return 1
    fi

    while [[ "${FILE:0:1}" == "/" ]]; do
        FILE="${FILE:1}"
    done

    DECODE_APK "$PARTITION" "$FILE" || return 1

    LOG "- Applying \"$(grep "^Subject:" "$PATCH" | sed "s/.*PATCH] //")\" to /$PARTITION/$FILE"

    local APKTOOL_PATH="$APKTOOL_DIR/$PARTITION/${FILE//system\//}"

    if EVAL "LC_ALL=C git apply --directory=\"$APKTOOL_PATH\" --verbose --unsafe-paths \"$PATCH\""; then
        CHECK_SMALI_LABELS "$APKTOOL_PATH" "$PATCH" || LOGW "Patch \"$PATCH\" leaves a dangling label, the APK will fail to assemble later"
        return 0
    fi

    # Fallback: GNU patch with fuzz.
    # - git apply requires the surrounding context lines to match exactly, so a
    #   hunk fails as soon as a neighbouring line differs between two firmware
    #   builds of the same One UI version
    # - patch --fuzz=3 drops up to 3 context lines, which lets the same patch
    #   apply on any firmware build that still contains the patched code
    # - Set UNICA_NO_FUZZ=1 to disable this and keep stock strict behaviour
    # - git apply is atomic, patch is not: every file the patch touches is backed
    #   up first and restored if anything is rejected, so a partial apply can
    #   never leak into the ROM
    if [ ! "$UNICA_NO_FUZZ" ] && command -v patch > /dev/null 2>&1; then
        local BACKUP_DIR="$TMP_DIR/patch_backup"
        local TARGET_FILE
        local -a PATCH_FILES=()

        while IFS= read -r TARGET_FILE; do
            [ "$TARGET_FILE" ] || continue
            PATCH_FILES+=("$TARGET_FILE")
        done <<< "$(grep -E "^\+\+\+ b/" "$PATCH" | sed -e "s|^+++ b/||" -e "s|\t.*||")"

        rm -rf "$BACKUP_DIR"
        for TARGET_FILE in "${PATCH_FILES[@]}"; do
            if [ -f "$APKTOOL_PATH/$TARGET_FILE" ]; then
                mkdir -p "$BACKUP_DIR/$(dirname "$TARGET_FILE")"
                cp -a "$APKTOOL_PATH/$TARGET_FILE" "$BACKUP_DIR/$TARGET_FILE"
            fi
        done

        # If literally none of the files the patch touches exist in this build,
        # there is nothing to retry - log it once and move on
        local HAVE_TARGET=false
        for TARGET_FILE in "${PATCH_FILES[@]}"; do
            if [ -f "$APKTOOL_PATH/$TARGET_FILE" ]; then
                HAVE_TARGET=true
                break
            fi
        done
        if ! $HAVE_TARGET; then
            LOGW "Patch targets are not present in this firmware, skipping"
            rm -rf "$BACKUP_DIR"
            LOGE "Patch does not apply to /$PARTITION/$FILE, skipping"
            return 0
        fi

        LOGW "Patch did not apply cleanly, retrying with fuzz"
        # --batch: never prompt. Without it, a hunk whose target file is not
        # there stops at "File to patch:" and the build hangs on stdin forever
        if EVAL "LC_ALL=C patch -p1 -d \"$APKTOOL_PATH\" --fuzz=3 --batch --no-backup-if-mismatch --reject-file=- -i \"$PATCH\" < /dev/null"; then
            LOGW "Patch applied with fuzz"
            rm -rf "$BACKUP_DIR"
            CHECK_SMALI_LABELS "$APKTOOL_PATH" "$PATCH" || LOGW "Patch \"$PATCH\" leaves a dangling label, the APK will fail to assemble later"
            return 0
        fi

        LOGW "Patch rejected, restoring ${#PATCH_FILES[@]} untouched file(s)"
        [ -d "$BACKUP_DIR" ] && cp -a "$BACKUP_DIR/." "$APKTOOL_PATH/"
        rm -rf "$BACKUP_DIR"
    fi

    LOGE "Patch does not apply to /$PARTITION/$FILE, skipping"
    return 0
}

# CHECK_SMALI_LABELS <apktool-path> <patch>
# A smali patch that deletes a label which another instruction still branches to
# assembles into "Cannot get the location of a label that hasn't been placed
# yet" - but only hours later, at the APK build stage. This checks the files the
# patch just touched, so the offending patch is named while it is being applied.
CHECK_SMALI_LABELS()
{
    local APKTOOL_PATH="$1"
    local PATCH="$2"
    local F LABEL FOUND=0

    while IFS= read -r F; do
        [ -f "$APKTOOL_PATH/$F" ] || continue
        [[ "$F" == *.smali ]] || continue

        while IFS= read -r LABEL; do
            [ "$LABEL" ] || continue
            LOGW "Dangling label $LABEL in $F"
            LOGW "  something still branches to it but the patch removed its definition"
            FOUND=1
        done < <(awk '
            /^[ \t]*:[A-Za-z0-9_]+[ \t]*$/ { l = $0; gsub(/[ \t:]/, "", l); def[l] = 1; next }
            {
                s = $0
                while (match(s, /:[A-Za-z0-9_]+/)) {
                    pre = (RSTART > 1) ? substr(s, RSTART - 1, 1) : ""
                    lbl = substr(s, RSTART + 1, RLENGTH - 1)
                    rest = substr(s, RSTART + RLENGTH, 1)
                    # "->mMode:I", ":Ljava/lang/String;" and friends are type
                    # descriptors, not labels
                    if (pre !~ /[A-Za-z0-9_]/ && rest != ";" && rest != "/" && lbl !~ /^[IZBSCFDJV]$/)
                        ref[lbl] = 1
                    s = substr(s, RSTART + RLENGTH)
                }
            }
            END { for (l in ref) if (!(l in def)) print l }
        ' "$APKTOOL_PATH/$F" | LC_ALL=C sort)
    done <<< "$(grep -E "^(\+\+\+|---) [ab]/.*\.smali" "$PATCH" | sed -e "s|^[+-][+-][+-] [ab]/||" -e "s|\t.*||" | LC_ALL=C sort -u)"

    return "$FOUND"
}

# DECODE_APK <partition> <apk/jar>
# Same usage as `run_cmd apktool d <partition> <apk/jar>`.
DECODE_APK()
{
    _CHECK_NON_EMPTY_PARAM "PARTITION" "$1" || return 1
    _CHECK_NON_EMPTY_PARAM "FILE" "$2" || return 1

    if [ ! -d "$APKTOOL_DIR/$1/${2//system\/}" ]; then
        "$SRC_DIR/scripts/apktool.sh" d "$1" "$2"
        return $?
    fi

    return 0
}

# GET_GALAXY_STORE_DOWNLOAD_URL "<package name/id>"
# Returns a URL to download the desired app from Samsung servers.
GET_GALAXY_STORE_DOWNLOAD_URL()
{
    _CHECK_NON_EMPTY_PARAM "PACKAGE" "$1" || return 1

    local PACKAGE="$1"
    local DEVICES
    local OS
    local ONEUI
    local SYSTEMID
    local ATTEMPTS
    local PROTOCOL

    # Galaxy S25 Ultra EUR_OPENX
    # Galaxy S22 Ultra GBL_OPENX
    # Galaxy S25 Ultra KOR_SINGLEX
    DEVICES=("SM-S938B" "SM-S901E" "SM-S938N")

    OS="$(GET_PROP "system" "ro.build.version.sdk")"
    ONEUI="$(GET_PROP "system" "ro.build.version.oneui")"
    SYSTEMID="$(date "+%s")"

    if [ ! "$OS" ]; then
        # Fallback to Android 16
        OS="36"
    fi
    if [ ! "$ONEUI" ]; then
        # Fallback to One UI 8.0
        ONEUI="80000"
    fi

    ATTEMPTS=("$OS:$ONEUI")
    if [ "$OS" -gt "36" ]; then
        # Fall back to Android 16 / One UI 8.0 if Galaxy Store has no One UI 9 entry yet
        ATTEMPTS+=("36:80000")
    fi

    local ATTEMPT_OS
    local ATTEMPT_ONEUI
    local OUT
    local REQUEST
    for a in "${ATTEMPTS[@]}"; do
        ATTEMPT_OS="${a%%:*}"
        ATTEMPT_ONEUI="${a##*:}"

        PROTOCOL="<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\" ?>"
        PROTOCOL+="<SamsungProtocol networkType=\"0\" openApiVersion=\"$ATTEMPT_OS\" deviceModel=\"DEVICE\""
        PROTOCOL+=" mcc=\"262\" mnc=\"01\" csc=\"EUX\" version=\"7.7\" systemId=\"$SYSTEMID\""
        PROTOCOL+=" deviceFeature=\"locale=en_GB||abi32=armeabi-v7a:armeabi||abi64=arm64-v8a||oneUiVersion=$ATTEMPT_ONEUI\">"
        PROTOCOL+="<request id=\"2303\" numParam=\"2\">"
        PROTOCOL+="<param name=\"stduk\">0</param>"
        PROTOCOL+="<param name=\"productID\">PRODUCTID</param>"
        PROTOCOL+="</request>"
        PROTOCOL+="</SamsungProtocol>"

        for i in "${DEVICES[@]}"; do
            if [[ "$PACKAGE" =~ ^[+-]?[0-9]+$ ]]; then
                OUT="$PACKAGE"
            else
                OUT="$(curl -L -s "https://vas.samsungapps.com/stub/stubUpdateCheck.as?appId=$PACKAGE&versionCode=0&deviceId=$i&mcc=262&mnc=01&csc=EUX&sdkVer=$ATTEMPT_OS&oneUiVersion=$ATTEMPT_ONEUI&systemId=$SYSTEMID")"
                OUT="$(grep -o -P "(?<=<productId>)[^<]+" <<< "$OUT")"
                if [ ! "$OUT" ]; then
                    continue
                fi
            fi

            REQUEST="$PROTOCOL"
            REQUEST="${REQUEST//DEVICE/$i}"
            REQUEST="${REQUEST//PRODUCTID/$OUT}"

            OUT="$(curl -L -s "https://uk-odc.samsungapps.com/ods.as" -H "Content-Type: text/plain" -d "$REQUEST")"
            OUT="$(grep -o -P "(?<=<value name=\"downLoadURI\">)[^<]+" <<< "$OUT")"
            if [ "$OUT" ]; then
                echo "${OUT//amp;/}"
                return 0
            fi
        done
    done

    LOGE "No download URI found for app \"$PACKAGE\""
    return 1
}

# GET_FLOATING_FEATURE_CONFIG "<file>" "<config>"
# Returns the supplied config value, file can be omitted.
GET_FLOATING_FEATURE_CONFIG()
{
    local FILE
    if [ "$2" ]; then
        FILE="$1"
        shift
    else
        FILE="$WORK_DIR/system/system/etc/floating_feature.xml"
    fi

    _CHECK_NON_EMPTY_PARAM "CONFIG" "$1" || return 1

    local CONFIG="$1"

    if [ ! -f "$FILE" ]; then
        LOGE "File not found: ${FILE//$WORK_DIR/}"
        return 1
    fi

    grep -o -P "(?<=<$CONFIG>)[^<]+" "$FILE" 2> /dev/null || true
}

# HEX_PATCH "<file>" "<old pattern>" "<new pattern>"
# Applies the supplied hex patch to the desired file.
HEX_PATCH()
{
    _CHECK_NON_EMPTY_PARAM "FILE" "$1" || return 1
    _CHECK_NON_EMPTY_PARAM "FROM" "$2" || return 1
    _CHECK_NON_EMPTY_PARAM "TO" "$3" || return 1

    local FILE="$1"
    local FROM="$2"
    local TO="$3"

    if [ ! -f "$FILE" ]; then
        LOGE "File not found: ${FILE//$WORK_DIR/}"
        return 1
    fi

    FROM="${FROM// /}"
    TO="${TO// /}"

    FROM="$(tr "[:upper:]" "[:lower:]" <<< "$FROM")"
    TO="$(tr "[:upper:]" "[:lower:]" <<< "$TO")"

    if ! xxd -p -c 0 "$FILE" | grep -q "$FROM"; then
        LOGE "No \"$FROM\" match in ${FILE//$WORK_DIR/}"
        return 1
    fi

    if [[ "$(echo -n "$FROM" | wc -c)" != "$(echo -n "$TO" | wc -c)" ]]; then
        LOGE "Byte strings length must be equal"
        return 1
    fi

    LOG "- Patching \"$FROM\" to \"$TO\" in ${FILE//$WORK_DIR/}"
    xxd -p -c 0 "$FILE" | sed "s/$FROM/$TO/" | xxd -r -p > "$FILE.tmp"
    mv "$FILE.tmp" "$FILE"

    return 0
}

# HEX_PATCH_ANY <file> <from_1> <to_1> [<from_n> <to_n> ...]
# Patches the first byte pattern that is present in <file>.
# - A compiled binary differs between One UI builds, so a single hardcoded
#   pattern only matches the firmware it was taken from
# - Never fails the build: an unknown binary is reported and skipped, the
#   caller keeps its pre-patch behaviour
HEX_PATCH_ANY()
{
    _CHECK_NON_EMPTY_PARAM "FILE" "$1" || return 1

    local FILE="$1"
    shift

    if [ ! -f "$FILE" ]; then
        LOGW "File not found: ${FILE//$WORK_DIR/}"
        return 0
    fi

    local FROM
    local TO

    while [[ "$#" -ge 2 ]]; do
        FROM="${1// /}"
        TO="$2"
        shift 2

        if xxd -p -c 0 "$FILE" | grep -q "$(tr "[:upper:]" "[:lower:]" <<< "$FROM")"; then
            HEX_PATCH "$FILE" "$FROM" "$TO"
            return 0
        fi
    done

    LOGW "No known byte pattern matched in ${FILE//$WORK_DIR/}, skipping"
    return 0
}

# SET_FLOATING_FEATURE_CONFIG "<config>" "<value>"
# Sets the supplied config to the desired value.
# "-d" or "--delete" can be passed as value to delete the config.
SET_FLOATING_FEATURE_CONFIG()
{
    _CHECK_NON_EMPTY_PARAM "CONFIG" "$1" || return 1
    _CHECK_NON_EMPTY_PARAM "VALUE" "$2" || return 1

    local CONFIG="$1"
    local VALUE="$2"
    local FILE="$WORK_DIR/system/system/etc/floating_feature.xml"

    if [ ! -f "$FILE" ]; then
        LOGE "File not found: ${FILE//$WORK_DIR/}"
        return 1
    fi

    if grep -q "<$CONFIG>" "$FILE"; then
        if [[ "$VALUE" == "-d" ]] || [[ "$VALUE" == "--delete" ]]; then
            LOG "- Deleting \"$CONFIG\" config in /system/system/etc/floating_feature.xml"
            sed -i "/<$CONFIG>/d" "$FILE"
        else
            LOG "- Replacing \"$CONFIG\" config with \"$VALUE\" in /system/system/etc/floating_feature.xml"
            sed -i "$(sed -n "/<${CONFIG}>/=" "$FILE") c\ \ \ \ <${CONFIG}>${VALUE}</${CONFIG}>" "$FILE"
        fi
    elif [[ "$VALUE" != "-d" ]] && [[ "$VALUE" != "--delete" ]]; then
        LOG "- Adding \"$CONFIG\" config with \"$VALUE\" in /system/system/etc/floating_feature.xml"
        sed -i "/<\/SecFloatingFeatureSet>/d" "$FILE"
        if ! grep -q "Added by scripts" "$FILE"; then
            echo "    <!-- Added by scripts/utils/module_utils.sh -->" >> "$FILE"
        fi
        echo "    <${CONFIG}>${VALUE}</${CONFIG}>" >> "$FILE"
        echo "</SecFloatingFeatureSet>" >> "$FILE"
    fi

    return 0
}

# SET_PROP_IF_DIFF "<partition>" "<prop>" "<value>"
# Calls SET_PROP if the current prop value does not match, partition name CANNOT be omitted.
SET_PROP_IF_DIFF()
{
    _CHECK_NON_EMPTY_PARAM "PARTITION" "$1" || return 1
    _CHECK_NON_EMPTY_PARAM "PROP" "$2" || return 1
    _CHECK_NON_EMPTY_PARAM "EXPECTED" "$3" || return 1

    local PARTITION="$1"
    local PROP="$2"
    local EXPECTED="$3"

    if ! IS_VALID_PARTITION_NAME "$PARTITION"; then
        LOGE "\"$PARTITION\" is not a valid partition name"
        return 1
    fi

    local CURRENT
    CURRENT="$(GET_PROP "$PARTITION" "$PROP")"
    [ -z "$CURRENT" ] || [ "$CURRENT" = "$EXPECTED" ] || SET_PROP "$PARTITION" "$PROP" "$EXPECTED"
}
