#!/bin/bash
# Android 17 build and release dispatcher for the LG G6 and G5.
# Based on a16q1.sh. Run from the root of an Android 17 build checkout.
#
# Usage:
#   ./a17.sh lineage
#   ./a17.sh crdroid build h872
#   ./a17.sh evolution upload h870
#   curl -fsSL <raw-url-to-this-file> | bash -s -- lineage build h872
#
# Load credentials from .env in the checkout or its parent, or from the
# environment. Upload mode uses built ROMs in out/target/product.

shopt -s nullglob

TARGET="${1:-}"
MODE="${2:-build}"
DEVICE="${3:-all}"
SOURCE_ROOT="$PWD"

declare -A ROM_DEVICES=(
    [lineage]="h872 h870 us997 h873 h870d h830 h850"
    [crdroid]="h872 h870 us997 h873 h870d"
    [evolution]="h872 h870 us997 h873 h870d"
    [axion]="h872 h870 us997 h873 h870d h830 h850"
    [shinkai]="h872 h870 us997 h873 h870d"
)

usage() {
    echo "Usage: $0 <lineage|crdroid|evolution|axion|shinkai> [build|upload] [device|all]"
    echo "  build    Sync Android 17 sources, build selected devices, and publish."
    echo "  upload   Publish Android 17 artifacts already in out/target/product."
    echo "  device   Defaults to all devices supported by the selected ROM."
    local rom
    for rom in lineage crdroid evolution axion shinkai; do
        printf '    %-10s %s\n' "$rom" "${ROM_DEVICES[$rom]}"
    done
}

die() {
    printf 'Error: %s\n' "$*" >&2
    exit 1
}

case "$TARGET" in
    -h|--help) usage; exit 0 ;;
    lineage|crdroid|evolution|axion|shinkai) ;;
    lunaris|derpfest) die "$TARGET has no configured Android 17 build." ;;
    *) usage >&2; exit 1 ;;
esac

[[ "$MODE" == build || "$MODE" == upload ]] || die "Unknown mode: $MODE"
(( $# <= 3 )) || die "Expected at most three arguments."
read -r -a devices <<< "${ROM_DEVICES[$TARGET]}"
if [[ "$DEVICE" != all ]]; then
    [[ " ${devices[*]} " == *" $DEVICE "* ]] ||
        die "Unknown device $DEVICE for $TARGET. Choose one of: ${devices[*]}"
    devices=("$DEVICE")
fi

load_env() {
    local env_file
    for env_file in .env ../.env; do
        if [[ -f "$env_file" ]]; then
            set -a
            source "$env_file" || die "Could not load $env_file."
            set +a
            break
        fi
    done

    RELEASE_REPO="${RELEASE_REPO:-lg_releases}"
    GITHUB_OWNER="${GITHUB_OWNER:-xc112lg}"
    GITHUB_REPO="${GITHUB_REPO:-$RELEASE_REPO}"
    [[ "$GITHUB_REPO" == */* ]] || GITHUB_REPO="$GITHUB_OWNER/$GITHUB_REPO"

    command -v gh >/dev/null || die "Install the GitHub CLI (gh)."
    gh auth status --hostname github.com >/dev/null 2>&1 ||
        die "Set GH_TOKEN or authenticate gh with github.com."
    if [[ -n "${TELEGRAM_BOT_TOKEN:-}" && -n "${TELEGRAM_CHAT_ID:-}" ]]; then
        command -v jq >/dev/null || die "Install jq to send Telegram notifications."
    fi
}

init_sources() {
    local url branch overlay_branch=ll
    case "$TARGET" in
        lineage)   url=https://github.com/LineageOS/android.git; branch=lineage-24.0 ;;
        crdroid)
            url=https://github.com/crdroidandroid/android.git
            branch=17.0
            overlay_branch=crdroid-17
            ;;
        evolution) url=https://github.com/Evolution-X/manifest.git; branch=cnb ;;
        axion)     url=https://github.com/AxionAOSP/android.git; branch=lineage-24.0 ;;
        shinkai)   url=https://github.com/ShinkaiProject/shinkai_manifest.git; branch=heptakaideka ;;
    esac

    if [[ -n "${GH_TOKEN:-}" ]]; then
        # Pass GitHub credentials to Repo's subprocesses without persisting them in Git config.
        local config_index="${GIT_CONFIG_COUNT:-0}"
        local auth
        auth=$(printf 'x-access-token:%s' "$GH_TOKEN" | base64 -w 0) ||
            die "Could not prepare GitHub credentials."
        # Reset inherited headers so GitHub gets only one Authorization header.
        export "GIT_CONFIG_KEY_${config_index}=http.https://github.com/.extraHeader"
        export "GIT_CONFIG_VALUE_${config_index}="
        config_index=$((config_index + 1))
        export "GIT_CONFIG_KEY_${config_index}=http.https://github.com/.extraHeader"
        export "GIT_CONFIG_VALUE_${config_index}=Authorization: Basic $auth"
        export GIT_CONFIG_COUNT=$((config_index + 1))
    fi

    command -v repo >/dev/null || die "Install the Android Repo launcher."
    repo init -u "$url" -b "$branch" --git-lfs --depth=1 ||
        die "Could not initialize $TARGET ($branch)."
    mkdir -p .repo/local_manifests || die "Could not create the local manifest directory."

    local overlay="$stage_dir/lg-manifests"
    git clone --quiet --depth 1 -b "$overlay_branch" https://github.com/xc112lg/local_manifests.git "$overlay" ||
        die "Could not fetch the LG $overlay_branch local manifest."
    prepare_local_manifest "$overlay/local_manifests.xml" "$stage_dir/local_manifests.xml" ||
        die "Could not adapt the $overlay_branch manifest for Android 17."
    mv -- "$stage_dir/local_manifests.xml" .repo/local_manifests/local_manifests.xml ||
        die "Could not install the Android 17 local manifest."

    repo sync -c -j"${SYNC_JOBS:-16}" --force-sync --no-clone-bundle --no-tags --prune --optimized-fetch ||
        die "Android 17 source sync failed."
}

prepare_local_manifest() {
    python3 - "$1" "$2" "$TARGET" <<'PY'
import sys
from xml.etree import ElementTree as ET

source, output, target = sys.argv[1:]
manifest = ET.parse(source)
root = manifest.getroot()
projects = {project.get("path"): project for project in root.findall("project")}
revision = "lineage-24.0"
qcom_common = "hardware/qcom-caf/common"
msm8996 = "hardware/qcom-caf/msm8996"

# Keep the ll device, vendor, and kernel forks. Update the hardware trees
# that are tied to the Android platform release.
projects["hardware/lge"].set("revision", revision)
common = projects[qcom_common]
common_removal = root.find(f"remove-project[@path='{qcom_common}']")

# The Android 17 msm8996 tree supplies its own pickup files. Evolution still
# includes legacy HALs in its upstream manifest, so replace those when present.
if target == "evolution":
    common.attrib.update(remote="gh", revision=revision)
    for link in common.findall("linkfile"):
        if link.get("dest") in (f"{msm8996}/Android.bp", f"{msm8996}/Android.mk"):
            common.remove(link)
    ET.SubElement(
        common, "linkfile", src="os_pickup_qssi.bp", dest="hardware/qcom-caf/sm8850/Android.bp"
    )
else:
    # Keep upstream Qualcomm namespace linkfiles, including crDroid's SM8850.
    root.remove(common_removal)
    root.remove(common)

hal_paths = [f"{msm8996}/{hal}" for hal in ("audio", "display", "media")]
insert_at = list(root).index(projects[hal_paths[0]])
for path in hal_paths:
    removal = ET.Element("remove-project", path=path, optional="true")
    removal.tail = "\n  "
    root.insert(insert_at, removal)
    insert_at += 1

project = ET.Element("project", {
    "path": msm8996,
    "name": "Inkypen79/android_hardware_qcom-caf_msm8996",
    "remote": "gh",
    "revision": revision,
    "groups": "qcom",
    "clone-depth": "1",
})
project.tail = "\n  "
root.insert(insert_at, project)
for path in hal_paths[:2]:
    projects[path].set("revision", revision)

if target == "evolution":
    projects["vendor/lineage-priv/keys"].attrib.update(
        name="xc112lg/key17", path="vendor/evolution-priv/keys", revision="evo"
    )

manifest.write(output, encoding="UTF-8", xml_declaration=True)
PY
}

prepare_sources() {
    local board=hardware/qcom-caf/common/BoardConfigQcom.mk
    if [[ -f "$board" ]] &&
        grep -Fq 'hardware/qcom-caf/wlan/qcwcn' "$board" &&
        ! grep -Fq 'ifeq ($(BOARD_WLAN_DEVICE),qcwcn)' "$board"; then
        sed -i '/# Add wlan to PRODUCT_SOONG_NAMESPACES/,/hardware\/qcom-caf\/wlan\/qcwcn/{
            /# Add wlan to PRODUCT_SOONG_NAMESPACES/i\
ifeq ($(BOARD_WLAN_DEVICE),qcwcn)
            /hardware\/qcom-caf\/wlan\/qcwcn$/a\
endif
        }' "$board" || return 1
    fi

    case "$TARGET" in
        crdroid)
            # Use the same Soong memory and GC settings as the blossom build.
            local soong_patch="$stage_dir/blossom-soong-memory.patch"
            curl -fsSL https://github.com/xc112lg/build_soong/commit/79778bd182d3d06aadf8be9e6d8b3abae15bdb77.patch \
                -o "$soong_patch" || return 1
            if ! git -C build/soong apply --reverse --check "$soong_patch" 2>/dev/null; then
                git -C build/soong apply "$soong_patch" || return 1
            fi
            # Android 17 ships AIDL System Suspend from base_system.mk and has
            # removed Configstore, so neither legacy package is needed.
            local product_makefile=device/lge/msm8996-common/msm8996.mk
            [[ -f "$product_makefile" ]] || return 1
            if grep -Eq '^[[:blank:]]+(disable_configstore|android\.system\.suspend@1\.0)$' "$product_makefile"; then
                sed -i -E '/^# (Configstore|System Suspend)$/{N;N;/\nPRODUCT_PACKAGES \+= \\\n[[:blank:]]+(disable_configstore|android\.system\.suspend@1\.0)$/d;}' \
                    "$product_makefile" || return 1
            fi
            # The msm8996 policy has no vendor_persist_camera_prop type.
            local flags_policy=device/lge/msm8996-common/sepolicy/vendor/flags_health_check.te
            local stale_rule='get_prop(flags_health_check, vendor_persist_camera_prop)'
            if grep -Fxq "$stale_rule" "$flags_policy"; then
                sed -i '/^get_prop(flags_health_check, vendor_persist_camera_prop)$/d' "$flags_policy" ||
                    return 1
            fi
            # Android 17 provides the level 6 framework compatibility matrix
            # for this legacy set of HALs.
            local device_manifest=device/lge/msm8996-common/manifest.xml
            if grep -Eq '^<manifest .*target-level="5"' "$device_manifest"; then
                sed -i '/^<manifest /s/target-level="5"/target-level="6"/' "$device_manifest" ||
                    return 1
            fi

            # LGDoze still shows this dialog, but Android 17's shared
            # DeviceSettings library no longer supplies its strings.
            local doze_values=device/lge/msm8996-common/doze/res/values
            if [[ ! -f "$doze_values/legacy_doze_help.xml" ]]; then
                mkdir -p "$doze_values" || return 1
                cat > "$doze_values/legacy_doze_help.xml" <<'EOF' || return 1
<?xml version="1.0" encoding="utf-8"?>
<resources>
    <string name="doze_settings_help_title">Help</string>
    <string name="doze_settings_help_text">These features use sensor events to launch a doze notification pulse. The chosen sensor is only enabled when the device receives a notification, this helps to reduce battery usage. There is also an option to enable the chosen sensor as soon as the screen turns off, this will cause higher battery usage.</string>
</resources>
EOF
            fi

            sed -i 's|"${MAINTAINER:-}"|"xc112lg"|' vendor/lineage/build/tools/createjson.sh
            ;;
        shinkai)
            local dev
            for dev in "${devices[@]}"; do
                sed -i 's#$(call inherit-product, vendor/lineage/config/common_full_phone.mk)#$(call inherit-product, vendor/custom/config/common_full_phone.mk)#' \
                    "device/lge/$dev/lineage_$dev.mk" || return 1
            done
            export SHINKAI_MAINTAINER=xc112lg
            ;;
    esac
}

build_rom() {
    export WITH_GMS=false TARGET_USES_PICO_GAPPS=true
    export TARGET_INCLUDE_BCR=false TARGET_PREBUILT_BCR=false
    export TARGET_ENABLE_BLUR=false AXION_MAINTAINER=xc112lg
    export USE_CCACHE=1 CCACHE_MAXSIZE=50G SKIP_ABI_CHECKS=true

    local rbe_config="$stage_dir/rbe_env.sh"
    curl -fsSL https://raw.githubusercontent.com/xc112lg/lg_releases/refs/heads/main/rbe_env.sh -o "$rbe_config" ||
        die "Could not fetch the RBE setup."
    source "$rbe_config" || die "Could not load the RBE setup."
    [[ "${USE_RBE:-}" == 1 && "${USE_REWRAPPER:-}" == true &&
        -n "${RBE_DIR:-}" && -x "$RBE_DIR/rewrapper" && -x "$RBE_DIR/reproxy" ]] ||
        die "The RBE setup did not enable a working reclient."
    printf 'RBE enabled with client at %s\n' "$RBE_DIR"

    prepare_sources || die "Could not apply the $TARGET device adjustments."
    source build/envsetup.sh || die "Could not load the Android build environment."

    if [[ "$TARGET" == axion ]]; then
        gk -s || die "Axion key setup failed."
    fi

    local dev goal=bacon
    [[ "$TARGET" == evolution ]] && goal=evolution
    for dev in "${devices[@]}"; do
        if [[ "$TARGET" == axion ]]; then
            axion "$dev" userdebug va || die "Axion lunch failed for $dev."
            m installclean || die "Installclean failed for $dev."
            ax -br || die "Axion build failed for $dev."
        else
            lunch "lineage_$dev" cp2a userdebug || die "Lunch failed for $dev."
            m installclean || die "Installclean failed for $dev."
            m "$goal" || die "Build failed for $dev."
        fi
        stage_device "$dev"
    done
}

stage_device() {
    local dev="$1"
    local product="out/target/product/$dev"
    local build_prop="$product/system/build.prop"
    local patch
    local packages=()

    grep -Eq '^ro\.(system\.)?build\.version\.release=17(\.0)*$' "$build_prop" 2>/dev/null ||
        die "Could not verify Android 17 in $build_prop."

    case "$TARGET" in
        lineage|axion|shinkai) packages=("$product"/lineage-24.*.zip) ;;
        crdroid) packages=("$product"/crDroidAndroid-17.*.zip) ;;
        evolution) packages=("$product"/EvolutionX-17.*.zip) ;;
    esac
    (( ${#packages[@]} > 0 )) || die "No ROM ZIP found for $dev in $product."
    cp -- "${packages[@]}" "$stage_dir/" || die "Could not stage the ROM for $dev."
    if [[ -f "$product/recovery.img" ]]; then
        cp -- "$product/recovery.img" "$stage_dir/${dev}_recovery.img" ||
            die "Could not stage recovery for $dev."
    fi

    if [[ -z "$SECURITY_PATCH" ]]; then
        patch=$(sed -n 's/^ro\.build\.version\.security_patch=//p' "$build_prop" | head -n 1)
        if [[ -n "$patch" ]]; then
            SECURITY_PATCH=$(date -d "$patch" '+%B %Y' 2>/dev/null || printf '%s' "$patch")
        fi
    fi
}

release_and_notify() {
    local title version_default banner_image
    local release_devices="LG G6"
    case " ${devices[*]} " in
        *" h830 "*|*" h850 "*) release_devices="LG G5 / LG G6" ;;
    esac
    case "$DEVICE" in
        h830|h850) release_devices="LG G5" ;;
    esac
    case "$TARGET" in
        lineage)
            title="LineageOS 24.0"
            version_default=lineage-24.0
            banner_image=https://raw.githubusercontent.com/LineageOS/hudson/main/lineage-banner.png
            ;;
        crdroid)
            title=crDroid
            version_default=lgcrDroid-a17
            banner_image="https://avatars.githubusercontent.com/u/9610671?s=200&v=4"
            ;;
        evolution)
            title="Evolution X 17.0"
            version_default=lgevo-a17
            banner_image=https://github.com/Evolution-X.png
            ;;
        axion)
            title=AxionAOSP
            version_default=lgaxion-a17
            banner_image=https://github.com/AxionAOSP.png
            ;;
        shinkai)
            title="Shinkai AOSP"
            version_default=lgshinkai-a17
            banner_image="https://github.com/ShinkaiProject/.github/blob/main/ShinkaiBanner.png?raw=true"
            ;;
    esac

    local telegram_message
    read -r -d '' telegram_message << TEMPLATE || true
<b>{{TITLE}} | UNOFFICIAL📱</b>

<b>Device:</b> $release_devices
<b>👨‍💻 Builder:</b> <a href="http://t.me/xc112lg">xc112lg</a>
<b>🤖 Android Version:</b> 17
<b>📅 Build Date:</b> {{BUILD_DATE}}

{{DOWNLOADS_SECTION}}

<b>📝 Notes:</b>
• {{SECURITY_PATCH}} security patch

<b>❤️ Credits &amp; Thanks:</b>
• @Inkypen for bringing up the LG devices
• npjohnson
• @Anna_Choudhary for build server
• lineageOS dev team
• ROMSG for kernel
• Thanks to crave.io
• Thanks to all other devs

<b>🌐 Stay Updated:</b>
📢 @LGG6_group
📢 @LGG6_releases

#LGG6 #UNOFFICIAL
TEMPLATE

    telegram_message="${telegram_message//\{\{TITLE\}\}/$title}"
    telegram_message="${telegram_message//\{\{SECURITY_PATCH\}\}/${SECURITY_PATCH:-Unknown}}"

    local base_version="${custom_version:-$version_default}"
    local version="$base_version"
    local suffix=1

    while gh release view "$version" --repo "$GITHUB_REPO" >/dev/null 2>&1; do
        suffix=$((suffix + 1))
        version="${base_version}-${suffix}"
    done

    local filenames=(*.zip *.img)
    gh release create "$version" "${filenames[@]}" --repo "$GITHUB_REPO" \
        --draft --title "Release $version" --notes "Unofficial Android 17 build." ||
        die "Failed to create the draft release or upload its assets."
    gh release edit "$version" --repo "$GITHUB_REPO" --draft=false ||
        die "Failed to publish draft release $version."

    # ============================================
    # TELEGRAM NOTIFICATION
    # ============================================

    local RELEASE_TAG="$version"

    declare -a FILE_ENTRIES
    declare -a BBCODE_ROM
    declare -a BBCODE_RECOVERY
    for filename in "${filenames[@]}"; do
        if [ -f "$filename" ]; then
            local download_url="https://github.com/$GITHUB_REPO/releases/download/$RELEASE_TAG/$filename"
            local file_size
            file_size=$(du -h "$filename" 2>/dev/null | cut -f1)
            FILE_ENTRIES+=("${filename}|${download_url}|${file_size}")
        fi
    done

    local DOWNLOADS_SECTION="
<b>📥 Downloads:</b>"

    for file_entry in "${FILE_ENTRIES[@]}"; do
        local filename="${file_entry%%|*}"
        local remaining="${file_entry#*|}"
        local url="${remaining%%|*}"
        local size="${remaining##*|}"

        # Known device codenames to detect in the filename (add more as needed)
        known_devices=( "h830" "h850" "h870d" "h870" "h871" "h872" "h873" "h930" "us997" "ls993" "vs988" "as993")
        device_code=""
        filename_lower=$(echo "$filename" | tr '[:upper:]' '[:lower:]')
        for dev in "${known_devices[@]}"; do
            if [[ "$filename_lower" == *"$dev"* ]]; then
                device_code="$dev"
                break
            fi
        done

        # Create label based on filename but don't show actual filename
        label="File"
        download_links=""

        if [[ "$filename" == *"Vanilla"* ]] || [[ "$filename" == *"vanilla"* ]]; then
            if [ -n "$device_code" ]; then
                label="📱 ${device_code} Vanilla"
            else
                label="📱 Vanilla"
            fi
            download_links="<a href=\"${url}\">GitHub</a>"
        elif [[ "$filename" == *"GApps"* ]] || [[ "$filename" == *"gapps"* ]]; then
            label="🎯 GApps Package"
            download_links="<a href=\"${url}\">GitHub</a>"
        elif [[ "$filename" == *"recovery"* ]] || [[ "$filename" == *"Recovery"* ]]; then
            if [ -n "$device_code" ]; then
                label="🔧 ${device_code} Recovery"
            else
                label="🔧 Recovery"
            fi
            download_links="<a href=\"${url}\">GitHub</a>"
        elif [[ "$filename" == *"boot"* ]] || [[ "$filename" == *"Boot"* ]]; then
            if [ -n "$device_code" ]; then
                label="🔧 ${device_code} boot"
            else
                label="🔧 boot"
            fi
            download_links="<a href=\"${url}\">GitHub</a>"
        elif [[ "$filename" == *.zip ]]; then
            if [ -n "$device_code" ]; then
                label="📦 ${device_code} ROM"
            else
                label="📦 ROM"
            fi
            download_links="<a href=\"${url}\">GitHub</a>"
        elif [[ "$filename" == *.img ]]; then
            if [ -n "$device_code" ]; then
                label="💾 ${device_code} Image File"
            else
                label="💾 Image File"
            fi
            download_links="<a href=\"${url}\">GitHub</a>"
        fi

        # Only show label and links, NO original full filename anywhere
        DOWNLOADS_SECTION+="
🔹 ${label} - ${download_links} (${size})"

        # --- XDA BBCode entries (same file_entry data, formatted for xdaforums.com) ---
        bbcode_dev_label="${device_code:-device}"
        if [[ "$filename" == *"Vanilla"* ]] || [[ "$filename" == *"vanilla"* ]]; then
            BBCODE_ROM+=("[*][B]📱 ${bbcode_dev_label} Vanilla ROM[/B] ([SIZE=3]${size}[/SIZE])[URL='${url}']Download[/URL]")
        elif [[ "$filename" == *"recovery"* ]] || [[ "$filename" == *"Recovery"* ]]; then
            BBCODE_RECOVERY+=("[*][B]🔧 ${bbcode_dev_label} Recovery Image[/B] ([SIZE=3]${size}[/SIZE])[URL='${url}']Download[/URL]")
        elif [[ "$filename" == *"boot"* ]] || [[ "$filename" == *"Boot"* ]]; then
            BBCODE_RECOVERY+=("[*][B]🔧 ${bbcode_dev_label} Boot Image[/B] ([SIZE=3]${size}[/SIZE])[URL='${url}']Download[/URL]")
        elif [[ "$filename" == *.zip ]]; then
            BBCODE_ROM+=("[*][B]📦 ${bbcode_dev_label} ROM[/B] ([SIZE=3]${size}[/SIZE])[URL='${url}']Download[/URL]")
        elif [[ "$filename" == *.img ]]; then
            BBCODE_RECOVERY+=("[*][B]💾 ${bbcode_dev_label} Image File[/B] ([SIZE=3]${size}[/SIZE])[URL='${url}']Download[/URL]")
        fi

    done

    # ============================================
    # XDA BBCODE OUTPUT: two files, ROM list and recovery list, each pasteable
    # as its own xdaforums.com post
    # ============================================
    local BBCODE_ROM_FILE="$SOURCE_ROOT/bbcode_${version}_rom.txt"
    local BBCODE_RECOVERY_FILE="$SOURCE_ROOT/bbcode_${version}_recovery.txt"
    rm -f "$BBCODE_ROM_FILE" "$BBCODE_RECOVERY_FILE"

    if [ ${#BBCODE_ROM[@]} -gt 0 ]; then
        {
            echo "[LIST]"
            printf '%s\n' "${BBCODE_ROM[@]}"
            echo "[/LIST]"
        } > "$BBCODE_ROM_FILE"
    fi

    if [ ${#BBCODE_RECOVERY[@]} -gt 0 ]; then
        {
            echo "[LIST]"
            printf '%s\n' "${BBCODE_RECOVERY[@]}"
            echo "[/LIST]"
        } > "$BBCODE_RECOVERY_FILE"
    fi

    # Fill in the downloads and build date.
    telegram_message="${telegram_message//\{\{DOWNLOADS_SECTION\}\}/$DOWNLOADS_SECTION}"
    telegram_message="${telegram_message//\{\{BUILD_DATE\}\}/$(date '+%d/%m/%y')}"

    if [ -z "${TELEGRAM_BOT_TOKEN:-}" ] || [ -z "${TELEGRAM_CHAT_ID:-}" ]; then
        echo "⚠ Telegram credentials not set. Skipping Telegram notifications."
        return 0
    fi

    # POST a JSON body built by jq; print Telegram's reply and report errors
    tg_post() {
        local method="$1"; shift
        local resp
        resp=$(curl -s -X POST \
            -H "Content-Type: application/json" \
            -d "$(jq -n "$@")" \
            "https://api.telegram.org/bot$TELEGRAM_BOT_TOKEN/$method")
        if echo "$resp" | jq -e '.ok == true' >/dev/null 2>&1; then
            echo "✓ Telegram $method ok"
            return 0
        fi
        echo "✗ Telegram $method failed: $resp"
        return 1
    }

    # 1) BBCode: ROM list and recovery list, each sent as its own plain-text
    #    message (no parse_mode, so [brackets] are sent as-is)
    for bb in "$BBCODE_ROM_FILE" "$BBCODE_RECOVERY_FILE"; do
        if [ -s "$bb" ]; then
            tg_post sendMessage \
                --arg chat_id "$TELEGRAM_CHAT_ID" \
                --rawfile text "$bb" \
                '{chat_id:$chat_id, text:$text}'
        fi
    done

    # 2) Main announcement. Photo captions are capped at 1024 characters, so
    #    use a caption only when it fits with margin; otherwise send the banner
    #    and the text as two messages.
    local CAPTION_LIMIT=1000
    local MSG_LENGTH=${#telegram_message}

    if [ "$MSG_LENGTH" -le "$CAPTION_LIMIT" ]; then
        tg_post sendPhoto \
            --arg chat_id "$TELEGRAM_CHAT_ID" \
            --arg photo "$banner_image" \
            --arg caption "$telegram_message" \
            '{chat_id:$chat_id, photo:$photo, caption:$caption, parse_mode:"HTML"}'
    else
        echo "ℹ Message is $MSG_LENGTH chars (caption limit $CAPTION_LIMIT): sending banner, then text"
        tg_post sendPhoto \
            --arg chat_id "$TELEGRAM_CHAT_ID" \
            --arg photo "$banner_image" \
            '{chat_id:$chat_id, photo:$photo}'
        tg_post sendMessage \
            --arg chat_id "$TELEGRAM_CHAT_ID" \
            --arg text "$telegram_message" \
            '{chat_id:$chat_id, text:$text, parse_mode:"HTML", disable_web_page_preview:true}'
    fi
}

# Load credentials from the source root or its parent.
load_env
SECURITY_PATCH=""
stage_dir=$(mktemp -d) || die "Could not create an artifact staging directory."
trap 'rm -rf -- "$stage_dir"' EXIT

if [[ "$MODE" == build ]]; then
    init_sources
    build_rom
else
    for dev in "${devices[@]}"; do
        stage_device "$dev"
    done
fi

[[ -n "$SECURITY_PATCH" ]] || SECURITY_PATCH=Unknown
cd "$stage_dir" || die "Could not enter the artifact staging directory."
release_and_notify
