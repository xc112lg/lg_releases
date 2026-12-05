#!/bin/bash
# ==============================================================================
# test_pipeline.sh — Replicates the blossom build-loop + copy_artifacts +
# stage_artifacts + release_and_notify pipeline WITHOUT running repo sync or
# compiling anything.
#
# Runs inside an isolated temp directory ($TEST_WORKDIR, default
# /tmp/blossom_pipeline_test) so it never touches your real out/ directory.
#
# Usage:
#   ./test_pipeline.sh [target] [device] [--dry-run]
#
# Examples:
#   ./test_pipeline.sh crdroid all            # full 5-device loop + real release/notify
#   ./test_pipeline.sh crdroid h870d          # single-device + real release/notify
#   ./test_pipeline.sh crdroid all --dry-run  # simulate git/gh/Telegram calls too
# ==============================================================================
set -uo pipefail
shopt -s nullglob

TARGET="${1:-crdroid}"
DEVICE="${2:-all}"
DRY_RUN=0
for arg in "$@"; do
    if [ "$arg" = "--dry-run" ]; then
        DRY_RUN=1
    fi
done
[ "$DEVICE" = "--dry-run" ] && DEVICE="all"

ORIG_PWD="$(pwd)"
TEST_WORKDIR="${TEST_WORKDIR:-/tmp/blossom_pipeline_test}"
RELEASE_REPO="${RELEASE_REPO:-lg_releases}"
GITHUB_OWNER="${GITHUB_OWNER:-xc112lg}"

declare -A ROM_DEVICES=(
    [lunaris]="h872 h870 us997 h873 h870d"
    [lineage]="h872 h870 us997 h873 h870d h830 h850"
    [evolution]="h872 h870 us997 h873 h870d"
    [derpfest]="h872 h870 us997 h873 h870d"
    [axion]="h872 h870 us997 h873 h870d h830 h850"
    [crdroid]="h872 h870 us997 h873 h870d"
    [shinkai]="h872 h870 us997 h873 h870d"
)

if [ -z "${ROM_DEVICES[$TARGET]+x}" ]; then
    echo "✗ Unknown target: '$TARGET'"
    echo "Usage: $0 [lunaris|lineage|evolution|axion|crdroid|derpfest|shinkai] [all|device] [--dry-run]"
    exit 1
fi

if [ "$DEVICE" != "all" ]; then
    valid_device=0
    for d in ${ROM_DEVICES[$TARGET]}; do
        [ "$d" = "$DEVICE" ] && valid_device=1 && break
    done
    if [ "$valid_device" -ne 1 ]; then
        echo "✗ Unknown device '$DEVICE' for target '$TARGET'"
        exit 1
    fi
fi

# ------------------------------------------------------------------------------
# Environment & git auth (loaded from original working dir before cd)
# ------------------------------------------------------------------------------
setup_git_auth() {
    [ -z "${GH_TOKEN:-}" ] && return
    git config --global --unset-all url."https://github.com/".insteadOf 2>/dev/null || true
    git config --global --unset-all url."https://${GH_TOKEN}@github.com/".insteadOf 2>/dev/null || true
    git config --global --unset-all http.https://github.com/.extraHeader 2>/dev/null || true
    git config --global http.https://github.com/.extraHeader \
        "Authorization: Basic $(printf 'x-access-token:%s' "$GH_TOKEN" | base64)"
    git config --global user.name "xc112lg"
    git config --global user.email "cabreraconte880@gmail.com"
}

load_env() {
    if [ -f "$ORIG_PWD/.env" ]; then
        export $(grep -v '#' "$ORIG_PWD/.env" | xargs)
    elif [ -f "$ORIG_PWD/../.env" ]; then
        export $(grep -v '#' "$ORIG_PWD/../.env" | xargs)
    elif [ "$DRY_RUN" -eq 1 ]; then
        echo "ℹ .env not found (continuing because --dry-run is set)"
    else
        echo "✗ env missing ($ORIG_PWD/.env or $ORIG_PWD/../.env)"
        exit 1
    fi
    setup_git_auth
}

# ------------------------------------------------------------------------------
# Mock build output generator (replaces lunch + make installclean + m bacon)
# ------------------------------------------------------------------------------
mock_build_device() {
    local dev="$1"
    local prod_dir="out/target/product/${dev}"
    local build_date
    build_date="$(date '+%Y%m%d')"

    mkdir -p "${prod_dir}/system"

    cat > "${prod_dir}/system/build.prop" << EOF
ro.build.product=${dev}
ro.build.version.security_patch=2026-12-05
EOF

    local zip_name
    case "$TARGET" in
        crdroid)   zip_name="crDroidAndroid-16.0-${build_date}-${dev}-v12.14.zip" ;;
        evolution) zip_name="EvolutionX-16.0-${build_date}-${dev}-Unofficial.zip" ;;
        lunaris)   zip_name="Lunaris-AOSP-16.2-${build_date}-${dev}.zip" ;;
        axion)     zip_name="axion-23.2-${build_date}-UNOFFICIAL-${dev}.zip" ;;
        lineage)   zip_name="lineage-23.2-${build_date}-UNOFFICIAL-${dev}.zip" ;;
        shinkai)   zip_name="Shinkai-16-${build_date}-${dev}.zip" ;;
        *)         zip_name="${TARGET}-${build_date}-${dev}.zip" ;;
    esac

    dd if=/dev/zero of="${prod_dir}/${zip_name}" bs=1024 count=64 status=none
    dd if=/dev/zero of="${prod_dir}/recovery.img" bs=1024 count=32 status=none

    if [ "$TARGET" = "lineage" ] || [ "$TARGET" = "axion" ]; then
        dd if=/dev/zero of="${prod_dir}/lineage_${dev}-ota.zip" bs=1024 count=16 status=none
    fi

    echo "✓ [mock build] Created ${prod_dir}/${zip_name} and recovery.img"
}

# ------------------------------------------------------------------------------
# Identical artifact helpers from a16q1.sh
# ------------------------------------------------------------------------------
get_security_patch() {
    local raw
    raw=$(strings out/target/product/*/system/build.prop 2>/dev/null \
        | grep -m1 '^ro\.build\.version\.security_patch=' \
        | cut -d= -f2)

    if [ -z "$raw" ]; then
        echo "Unknown"
        return
    fi

    date -d "$raw" '+%B %Y' 2>/dev/null || echo "$raw"
}

copy_artifacts() {
    local repo="$RELEASE_REPO"

    if [ "$DRY_RUN" -eq 1 ]; then
        if [ ! -d "$repo/.git" ]; then
            mkdir -p "$repo"
            git -C "$repo" init -q
        fi
    else
        if [ ! -d "$repo/.git" ]; then
            git clone -q "https://github.com/xc112lg/${repo}"
        fi
    fi

    mv out/target/product/*/*.zip "$repo/"

    for img in out/target/product/*/recovery.img; do
        local device
        device=$(basename "$(dirname "$img")")
        cp "$img" "$repo/${device}_recovery.img"
    done

    SECURITY_PATCH="$(get_security_patch)"

    if [ "$TARGET" = "lineage" ] || [ "$TARGET" = "axion" ]; then
        rm -f "$repo"/*-ota.zip
    fi
}

stage_artifacts() {
    local repo="$RELEASE_REPO"

    if [ -z "${SECURITY_PATCH:-}" ] || [ "$SECURITY_PATCH" = "Unknown" ]; then
        SECURITY_PATCH="$(get_security_patch)"
    fi

    cd "$repo"

    if [ "$TARGET" = "lineage" ] || [ "$TARGET" = "axion" ]; then
        rm -f *-ota.zip
    fi
}

release_and_notify() {
    local version_default="$1"
    local banner_image="$2"
    local title="$3"
    local hashtag="$4"
    local issues="$5"
    local fixes="$6"
    local notes="$7"

    local github_repo_default="$RELEASE_REPO"

    local telegram_message
    read -r -d '' telegram_message << TEMPLATE || true
<b>{{TITLE}} | UNOFFICIAL📱</b>

<b>Device:</b>LG G6
<b>👨‍💻 Builder:</b> <a href="http://t.me/xc112lg">xc112lg</a>
<b>🤖 Android Version:</b> 16
<b>📅 Build Date:</b> {{BUILD_DATE}}

{{DOWNLOADS_SECTION}}

<b>📝 Notes:</b>
• Work with both core and basic gapps
• Signed
• {{SECURITY_PATCH}} security patch
• Default Kernel Swan

<b>❤️ Credits &amp; Thanks:</b>
• @Inkypen for bringing it up to make it work on android16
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
    telegram_message="${telegram_message//\{\{HASHTAG\}\}/$hashtag}"
    telegram_message="${telegram_message//\{\{ISSUES\}\}/$issues}"
    telegram_message="${telegram_message//\{\{FIXES\}\}/$fixes}"
    telegram_message="${telegram_message//\{\{NOTES\}\}/$notes}"
    telegram_message="${telegram_message//\{\{SECURITY_PATCH\}\}/${SECURITY_PATCH:-Unknown}}"

    export LC_ALL=en_US.UTF-8
    export LANG=en_US.UTF-8

    local base_version="${custom_version:-$version_default}-test"
    local version="$base_version"

    if [ "$DRY_RUN" -eq 0 ]; then
        if ! command -v gh &> /dev/null; then
            echo "✗ GitHub CLI 'gh' not found."
            exit 1
        fi

        if ! gh auth status &> /dev/null; then
            gh auth login --with-token <<< "$GH_TOKEN"
        else
            echo "Already authenticated with GitHub."
        fi

        local suffix=1
        while gh release view "$version" &> /dev/null; do
            suffix=$((suffix + 1))
            version="${base_version}-${suffix}"
        done

        git tag -a "$version" -m "Release $version"
        git push origin "$version" --force -q

        if ! gh release create "$version" --title "Release $version" --notes "Test release notes"; then
            echo "Error: Failed to create the release."
            exit 1
        fi
    else
        echo "ℹ [dry-run] Would tag & push '$version' and run: gh release create '$version'"
    fi

    declare -a filenames
    filenames=(*.zip *.img *.txt *.json)

    for filename in "${filenames[@]}"; do
        if [ "$DRY_RUN" -eq 0 ]; then
            if ! gh release upload "$version" "$filename" --clobber; then
                echo "⚠ Failed to upload $filename — continuing"
            fi
        else
            echo "ℹ [dry-run] Would upload: $filename"
        fi
    done

    local RELEASE_TAG="$version"
    local GITHUB_REPO="${GITHUB_REPO:-$github_repo_default}"

    declare -a FILE_ENTRIES
    declare -a BBCODE_ROM
    declare -a BBCODE_RECOVERY
    for filename in "${filenames[@]}"; do
        if [ -f "$filename" ]; then
            local download_url="https://github.com/$GITHUB_OWNER/$GITHUB_REPO/releases/download/$RELEASE_TAG/$filename"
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

        local known_devices=( "h870d" "h870" "h871" "h872" "h873" "h930" "us997" "ls993" "vs988" "as993" )
        local device_code=""
        local filename_lower
        filename_lower=$(echo "$filename" | tr '[:upper:]' '[:lower:]')
        for dev in "${known_devices[@]}"; do
            if [[ "$filename_lower" == *"$dev"* ]]; then
                device_code="$dev"
                break
            fi
        done

        local label="File"
        local download_links=""
        if [[ "$filename" == *"recovery"* ]] || [[ "$filename" == *"Recovery"* ]]; then
            label="${device_code:+🔧 ${device_code} Recovery}"
            [ -z "$label" ] && label="🔧 Recovery"
            download_links="<a href=\"${url}\">GitHub</a>"
        elif [[ "$filename" == *.zip ]]; then
            label="${device_code:+📦 ${device_code} ROM}"
            [ -z "$label" ] && label="📦 ROM"
            download_links="<a href=\"${url}\">GitHub</a>"
        elif [[ "$filename" == *.img ]]; then
            label="${device_code:+💾 ${device_code} Image File}"
            [ -z "$label" ] && label="💾 Image File"
            download_links="<a href=\"${url}\">GitHub</a>"
        fi

        DOWNLOADS_SECTION+="
🔹 ${label} - ${download_links} (${size})"

        local bbcode_dev_label="${device_code:-device}"
        if [[ "$filename" == *"recovery"* ]] || [[ "$filename" == *"Recovery"* ]]; then
            BBCODE_RECOVERY+=("[*][B]🔧 ${bbcode_dev_label} Recovery Image[/B] ([SIZE=3]${size}[/SIZE])[URL='${url}']Download[/URL]")
        elif [[ "$filename" == *.zip ]]; then
            BBCODE_ROM+=("[*][B]📦 ${bbcode_dev_label} ROM[/B] ([SIZE=3]${size}[/SIZE])[URL='${url}']Download[/URL]")
        elif [[ "$filename" == *.img ]]; then
            BBCODE_RECOVERY+=("[*][B]💾 ${bbcode_dev_label} Image File[/B] ([SIZE=3]${size}[/SIZE])[URL='${url}']Download[/URL]")
        fi
    done

    DOWNLOADS_SECTION+="
🔹 🎯 GApps Package <a href=\"https://sourceforge.net/projects/nikgapps/files/Releases/Android-16/\">SourceForge</a>"

    local BBCODE_ROM_FILE="$(pwd)/bbcode_${version}_rom.txt"
    local BBCODE_RECOVERY_FILE="$(pwd)/bbcode_${version}_recovery.txt"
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

    telegram_message="${telegram_message//\{\{DOWNLOADS_SECTION\}\}/$DOWNLOADS_SECTION}"
    telegram_message="${telegram_message//\{\{BUILD_DATE\}\}/$(date '+%d/%m/%y')}"

    if [ "$DRY_RUN" -eq 1 ]; then
        echo "ℹ [dry-run] Telegram message preview:"
        echo "----------------------------------------"
        echo "$telegram_message"
        echo "----------------------------------------"
        echo "✓ [dry-run] Generated BBCode files: $BBCODE_ROM_FILE $BBCODE_RECOVERY_FILE"
        return
    fi

    if [ -z "${TELEGRAM_BOT_TOKEN:-}" ] || [ -z "${TELEGRAM_CHAT_ID:-}" ]; then
        echo "⚠ Telegram credentials not set. Skipping Telegram notifications."
        return
    fi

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

    for bb in "$BBCODE_ROM_FILE" "$BBCODE_RECOVERY_FILE"; do
        if [ -s "$bb" ]; then
            tg_post sendMessage \
                --arg chat_id "$TELEGRAM_CHAT_ID" \
                --rawfile text "$bb" \
                '{chat_id:$chat_id, text:$text}'
        fi
    done

    local CAPTION_LIMIT=1000
    local MSG_LENGTH=${#telegram_message}
    if [ "$MSG_LENGTH" -le "$CAPTION_LIMIT" ]; then
        tg_post sendPhoto \
            --arg chat_id "$TELEGRAM_CHAT_ID" \
            --arg photo "$banner_image" \
            --arg caption "$telegram_message" \
            '{chat_id:$chat_id, photo:$photo, caption:$caption, parse_mode:"HTML"}'
    else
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

# ------------------------------------------------------------------------------
# Main execution
# ------------------------------------------------------------------------------
load_env

rm -rf "$TEST_WORKDIR"
mkdir -p "$TEST_WORKDIR"
cd "$TEST_WORKDIR"
echo "▶ Running pipeline replication in $TEST_WORKDIR (target=$TARGET, device=$DEVICE, dry_run=$DRY_RUN)"

devices=(${ROM_DEVICES[$TARGET]})
if [ "$DEVICE" != "all" ]; then
    devices=("$DEVICE")
fi

for dev in "${devices[@]}"; do
    echo "▶ Simulating build for $dev..."
    mock_build_device "$dev"
    copy_artifacts
    rm -rf "out/target/product/${dev}"
done

stage_artifacts

case "$TARGET" in
    crdroid)   release_and_notify "lgcrDroid"   "https://avatars.githubusercontent.com/u/9610671?s=200&v=4"                       "crDroid"        "crDroid"     "NFC not working" "" "" ;;
    evolution) release_and_notify "lgevo"       "https://github.com/Evolution-X/manifest/raw/bka/Banner.png"                      "EvolutionX-16.0" "Evolution-X" "NFC not working" "" "" ;;
    lunaris)   release_and_notify "lglunaris"   "https://avatars.githubusercontent.com/u/193316573?s=200&v=4"                     "Lunaris AOSP"   "LunarisAOSP" "NFC not working" "" "" ;;
    axion)     release_and_notify "lgaxion"     "https://github.com/AxionAOSP.png"                                                "AxionAOSP"      "AxionAOSP"   "NFC not working" "" "" ;;
    lineage)   release_and_notify "lineage-23.2" "https://raw.githubusercontent.com/LineageOS/hudson/main/lineage-banner.png"     "LineageOS 23.2" "LineageOS"   "NFC not working" "" "" ;;
    shinkai)   release_and_notify "lgshinkai"   "https://github.com/ShinkaiProject/.github/blob/main/ShinkaiBanner.png?raw=true" "Shinkai AOSP"   "ShinkaiAOSP" "NFC not working" "" "" ;;
    derpfest)  echo "✗ derpfest not configured"; exit 1 ;;
esac

echo "✓ Pipeline replication finished."
