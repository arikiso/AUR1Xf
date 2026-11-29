SOURCE_PRODUCT_NAME="$(GET_PROP "system" "ro.product.system.name")"
TARGET_PRODUCT_NAME="$(GET_PROP "vendor" "ro.product.vendor.name")"

if [[ "$SOURCE_PRODUCT_NAME" == "$TARGET_PRODUCT_NAME" ]]; then
    LOG "\033[0;33m! Nothing to do\033[0m"
    unset SOURCE_PRODUCT_NAME TARGET_PRODUCT_NAME
    return 0
fi

_LOG() { if $DEBUG; then LOGW "$1"; else ABORT "$1"; fi }

# CHECK_ARRAY_ITEMS <res-dir>
# aapt2 fails the whole APK with "could not parse array item" for entries it
# cannot interpret. Catching them here costs a second; the build stage costs
# an hour to reach the same conclusion.
CHECK_ARRAY_ITEMS()
{
    local RES_DIR="$1"
    local F BAD

    [ -d "$RES_DIR/values" ] || return 0

    while IFS= read -r F; do
        BAD="$(grep -nE "<item[[:space:]]*/>|<item>[[:space:]]*</item>|<item>[^<]*[&][^a-z#]" "$F" 2>/dev/null | head -5)"
        if [ "$BAD" ]; then
            LOGW "aapt2 will reject these entries in ${F//$SRC_DIR\//}:"
            while IFS= read -r l; do LOGW "  $l"; done <<< "$BAD"
            LOGW "  empty <item></item>, a bare <item/> or an unescaped & in a value"
        fi
    done < <(find "$RES_DIR/values" -type f -name "*.xml")
}

while IFS= read -r f; do
    f="$(basename "$f")"

    DECODE_APK "product" "overlay/$f"
    LOG_STEP_IN "- Renaming $f to ${f//$SOURCE_PRODUCT_NAME/$TARGET_PRODUCT_NAME}"
    # Rename rather than delete: if this overlay fails to rebuild later, the ROM
    # still ships the firmware's own overlay (same name, original values) instead
    # of losing the file entirely. A successful rebuild overwrites it anyway.
    EVAL "mv -f \"$WORK_DIR/product/overlay/$f\" \"$WORK_DIR/product/overlay/${f//$SOURCE_PRODUCT_NAME/$TARGET_PRODUCT_NAME}\""
    EVAL "mv -f \"$APKTOOL_DIR/product/overlay/$f\" \"$APKTOOL_DIR/product/overlay/${f//$SOURCE_PRODUCT_NAME/$TARGET_PRODUCT_NAME}\""
    EVAL "sed -i \"s/${SOURCE_PRODUCT_NAME}/${TARGET_PRODUCT_NAME}/g\" \"$APKTOOL_DIR/product/overlay/${f//$SOURCE_PRODUCT_NAME/$TARGET_PRODUCT_NAME}/apktool.yml\""
    SET_METADATA "product" "overlay/${f//$SOURCE_PRODUCT_NAME/$TARGET_PRODUCT_NAME}" 0 0 644 "u:object_r:system_file:s0"

    if [[ "$f" == "framework-res"* ]] && [ -n "${UNICA_SKIP_TARGET_OVERLAY:-}" ]; then
        # Escape hatch: keep the firmware's own resources instead of injecting
        # the target overlay. The overlay still ships (renamed), it just keeps
        # the donor values. Use it when the target overlay's XML upsets aapt2.
        LOGW "- Keeping the firmware's own resources for $f (UNICA_SKIP_TARGET_OVERLAY)"
    elif [[ "$f" == "framework-res"* ]]; then
        if [ ! -d "$SRC_DIR/target/$TARGET_CODENAME/overlay" ]; then
            _LOG "Folder not found: target/$TARGET_CODENAME/overlay"
            continue
        fi
        LOG_STEP_IN "- Applying target product overlay"
        EVAL "rm -rf \"$APKTOOL_DIR/product/overlay/${f//$SOURCE_PRODUCT_NAME/$TARGET_PRODUCT_NAME}/res\""
        EVAL "cp -a \"$SRC_DIR/target/$TARGET_CODENAME/overlay\" \"$APKTOOL_DIR/product/overlay/${f//$SOURCE_PRODUCT_NAME/$TARGET_PRODUCT_NAME}/res\""
        CHECK_ARRAY_ITEMS "$APKTOOL_DIR/product/overlay/${f//$SOURCE_PRODUCT_NAME/$TARGET_PRODUCT_NAME}/res"
        if [ "$(GET_FLOATING_FEATURE_CONFIG "SEC_FLOATING_FEATURE_LCD_SUPPORT_EXTRA_BRIGHTNESS")" ] && \
                ! grep -q -w "config_Extra_Brightness_Display_Solution_Brightness_Value" "$SRC_DIR/target/$TARGET_CODENAME/overlay/values/arrays.xml" 2> /dev/null; then
            _LOG "SEC_FLOATING_FEATURE_LCD_SUPPORT_EXTRA_BRIGHTNESS is set but \"config_Extra_Brightness_Display_Solution_Brightness_Value\" is missing in arrays.xml"
        fi
        if [[ "$(GET_FLOATING_FEATURE_CONFIG "SEC_FLOATING_FEATURE_FRAMEWORK_CONFIG_AOD_ITEM")" =~ activeclock|clocktransition ]] && \
                ! grep -q -w "physical_power_button_center_screen_location_y" "$SRC_DIR/target/$TARGET_CODENAME/overlay/values/dimens.xml" 2> /dev/null; then
            _LOG "AOD Clock Transition is enabled but \"physical_power_button_center_screen_location_y\" is missing in dimens.xml"
        fi
        LOG_STEP_OUT
    elif [[ "$f" == "SystemUI"* ]]; then
        EVAL "rm -f \"$APKTOOL_DIR/product/overlay/${f//$SOURCE_PRODUCT_NAME/$TARGET_PRODUCT_NAME}/res/values/public.xml\""
        if $TARGET_CAMERA_SUPPORT_CUTOUT_PROTECTION && \
                ! grep -q "config_enableDisplayCutoutProtection" "$APKTOOL_DIR/product/overlay/${f//$SOURCE_PRODUCT_NAME/$TARGET_PRODUCT_NAME}/res/values/bools.xml" 2> /dev/null; \
                then
            LOG "- Enabling camera cutout protection"
            EVAL "sed -i \"/<resources>/a \\\ \\\ \\\ \\\ <bool name=\\\"config_enableDisplayCutoutProtection\\\">true</bool>\" \"$APKTOOL_DIR/product/overlay/${f//$SOURCE_PRODUCT_NAME/$TARGET_PRODUCT_NAME}/res/values/bools.xml\""
        elif ! $TARGET_CAMERA_SUPPORT_CUTOUT_PROTECTION && \
                grep -q "config_enableDisplayCutoutProtection" "$APKTOOL_DIR/product/overlay/${f//$SOURCE_PRODUCT_NAME/$TARGET_PRODUCT_NAME}/res/values/bools.xml" 2> /dev/null; \
                then
            LOG "- Disabling camera cutout protection"
            EVAL "sed -i \"/config_enableDisplayCutoutProtection/d\" \"$APKTOOL_DIR/product/overlay/${f//$SOURCE_PRODUCT_NAME/$TARGET_PRODUCT_NAME}/res/values/bools.xml\""
        fi
    fi

    LOG_STEP_OUT
done < <(find "$WORK_DIR/product/overlay" -maxdepth 1 -type f -name "*$SOURCE_PRODUCT_NAME*.apk")

unset SOURCE_PRODUCT_NAME TARGET_PRODUCT_NAME
unset -f _LOG
