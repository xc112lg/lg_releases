#!/bin/bash
# ==============================================================================
# blossom superscript — unified build + release dispatcher for Xiaomi "blossom"
#
# Usage:
#   ./build.sh lunaris     # or lineage / evolution / axion / crdroid / derpfest / shinkai
#   ./build.sh axion upload   # skip the build, only stage + release + notify
#                              # (uses whatever is already in out/target/product/*/*.zip)
#   curl -sf <raw-url-to-this-file> | bash -s lunaris
#   curl -sf <raw-url-to-this-file> | bash -s -- lineage
#
# Every ROM builds the same 5 sub-devices in a single pass: h872 / h870 /
# us997 / h873 / h870d. Use the 3rd arg to scope which of them get built:
#   ./build.sh crdroid build            # all 5 devices (default)
#   ./build.sh crdroid build all        # same as above, explicit
#   ./build.sh crdroid build h872       # just h872 (single-device build)
#   ./build.sh lunaris build h870       # same idea for any other ROM
# Naming a device not in that ROM's list is rejected.
#
# One script does the whole pipeline per target (build → package → GitHub
# release → Telegram announce):
#   1. Build the ROM for device "blossom".
#   2. Stage the resulting zip/img/tar into the release repo
#   3. Create/replace the GitHub release + tag and upload the artifacts
#   4. Send the Telegram messages (ROM BBCode, recovery BBCode, announcement)
#
# All ROMs release into ONE shared GitHub repo: lg_releases (must already
# exist on GitHub under xc112lg). Each ROM keeps its own release tag/version
# string so releases never collide in the shared repo.
#
# Override the release repo without editing the script:
#   RELEASE_REPO=some_other_repo ./build.sh lunaris
# ==============================================================================
set +x
#set -euo pipefail
shopt -s nullglob

# ------------------------------------------------------------------------------
# Log redaction and Ctrl+C handling (ported from the other blossom script).
# All script output goes through redact_build_output, which replaces exported
# values, .env values and token-shaped strings before they reach the terminal
# or a log, and drops lines that print exports or env assignments.
# ------------------------------------------------------------------------------
redact_build_output() {
    python3 -u /dev/fd/3 3<<'PY'
import base64
import os
from pathlib import Path
import re
import shlex
import signal
import sys

# Ctrl+C is delivered to the whole process group, including this filter. Ignore
# it so redaction keeps running until the script's output pipe closes.
signal.signal(signal.SIGINT, signal.SIG_IGN)
signal.signal(signal.SIGTERM, signal.SIG_IGN)

secret_name = re.compile(
    r"(?:TOKEN|SECRET|PASSWORD|CREDENTIALS?|API[_-]?KEY|ACCESS[_-]?KEY|PRIVATE[_-]?KEY|AUTHORIZATION)(?:$|_)|^RBE_remote_headers$",
    re.IGNORECASE,
)
secrets = set()
short_values = set()
exported_names = set(os.environ)


def remember(name, value):
    # Cover every exported value, not just names ending in TOKEN or SECRET.
    # Very short/common values are also removed as standalone tokens.
    # This deliberately favors confidentiality over unmodified diagnostics.
    if not value:
        return
    for part in (value, *value.splitlines()):
        if len(part) >= 4:
            secrets.add(part)
        elif part:
            short_values.add(part)
    if secret_name.search(name):
        if name.upper() in ("GH_TOKEN", "GITHUB_TOKEN"):
            secrets.add(base64.b64encode(f"x-access-token:{value}".encode()).decode())
        # RBE headers sometimes expose the API key without its header prefix.
        for key in re.findall(r"(?i)x-buildbuddy-api-key\s*[:=]\s*([^,;\s]+)", value):
            secrets.add(key.strip("'\""))


for name, value in os.environ.items():
    remember(name, value)

env_file = next((path for path in (Path(".env"), Path("../.env")) if path.is_file()), None)
if env_file:
    for line in env_file.read_text().splitlines():
        entry = re.match(r"\s*(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*=(.*)", line)
        if not entry:
            continue
        try:
            fields = shlex.split(entry[2], comments=True)
        except ValueError:
            continue
        exported_names.add(entry[1])
        remember(entry[1], " ".join(fields))

# Ninja/Soong can print a failed shell command with every export embedded in
# one long line. Drop the entire line, not just the first assignment.
ansi = re.compile(r"\x1b\[[0-?]*[ -/]*[@-~]")
export_command = re.compile(
    r"\bexport\s*(?=\s|$)|\b(?:declare|typeset)\s+-[A-Za-z]*x[A-Za-z]*(?=\s|$)"
)
bare_assignment = re.compile(
    r"^\s*(?:[+]+\s*)?(?:['\"])?[A-Za-z_][A-Za-z0-9_]*\s*="
)
env_command = re.compile(r"\b(?:env|printenv)\b[^\n]*\b[A-Za-z_][A-Za-z0-9_]*\s*=")
secret_assignment = re.compile(
    r"(?i)\b(?:[A-Za-z0-9_]*(?:TOKEN|SECRET|PASSWORD|CREDENTIALS?|API[_-]?KEY|ACCESS[_-]?KEY|PRIVATE[_-]?KEY)|"
    r"RBE_remote_headers|x-buildbuddy-api-key)\s*[:=]"
)
exported_assignment = re.compile(
    r"(?<![\w])(?:" + "|".join(re.escape(name) for name in sorted(exported_names, key=len, reverse=True))
    + r")\s*="
)
token_formats = re.compile(
    r"\b(?:gh[pousr]_[A-Za-z0-9_]+|github_pat_[A-Za-z0-9_]+|"
    r"[0-9]{7,12}:[A-Za-z0-9_-]{25,})\b"
)
auth_headers = re.compile(r"(?i)(Authorization:\s*(?:Basic|Bearer)\s+)[A-Za-z0-9+/=_-]+")
secrets = sorted(filter(None, secrets), key=len, reverse=True)
# One regex avoids repeatedly scanning every line for every value.
value_pattern = re.compile("|".join(re.escape(value) for value in secrets)) if secrets else None
short_pattern = (
    re.compile(r"(?<![A-Za-z0-9_])(?:" + "|".join(re.escape(v) for v in sorted(short_values, key=len, reverse=True)) + r")(?![A-Za-z0-9_])")
    if short_values else None
)

# A multiline export can contain a quoted literal or a backslash continuation.
# Keep dropping its continuation lines until the shell quoting is closed.
quote = None
continued = False

def continuation_state(line, quote):
    escaped = False
    for ch in line.rstrip("\r\n"):
        if escaped:
            escaped = False
        elif ch == "\\" and quote != "'":
            escaped = True
        elif quote:
            if ch == quote:
                quote = None
        elif ch in ("'", '"'):
            quote = ch
    return quote, escaped

for line in sys.stdin:
    plain = ansi.sub("", line)
    # Do not emit raw export/declare commands, environment dumps, or a failed
    # build command containing an exported variable assignment.
    if continued or quote or export_command.search(plain) or bare_assignment.search(plain) or env_command.search(plain) or exported_assignment.search(plain) or secret_assignment.search(plain):
        quote, continued = continuation_state(plain, quote)
        continue

    # Also scrub sensitive values when tools print them without a variable name.
    if plain.strip() in short_values:
        continue
    if value_pattern:
        line = value_pattern.sub("[redacted]", line)
    if short_pattern:
        line = short_pattern.sub("[redacted]", line)
    line = token_formats.sub("[redacted]", line)
    line = auth_headers.sub(r"\1[redacted]", line)
    sys.stdout.write(line)

PY
}

on_interrupt() {
    trap '' INT TERM
    printf '\nBuild cancelled.\n'
    exit "$1"
}
trap 'on_interrupt 130' INT
trap 'on_interrupt 143' TERM

TARGET="${1:-}"
MODE="${2:-build}"
DEVICE="${3:-all}"

# Set repo name globally to ensure consistency across all functions
RELEASE_REPO="${RELEASE_REPO:-lg_releases}"
GITHUB_OWNER="${GITHUB_OWNER:-xc112lg}"

# Every ROM builds one or more sub-devices in a single pass; DEVICE selects
# among a given ROM's list (see the run_* functions below).
declare -A ROM_DEVICES=(
    [lunaris]="h872 h870 us997 h873 h870d h830 h850"
    [lineage]="h872 h870 us997 h873 h870d h830 h850"
    [evolution]="h872 h870 us997 h873 h870d"
    [derpfest]="h872 h870 us997 h873 h870d"
    [axion]="h872 h870 us997 h873 h870d h830 h850"
    [crdroid]="h872 h870 us997 h873 h870d"
    [shinkai]="h872 h870 us997 h873 h870d"
    #[crdroid]="h872 h870d"
    # [lunaris]="h872"
    # [evolution]="h872"
)

usage() {
    echo "Usage: $0 <lunaris|lineage|evolution|axion|crdroid|derpfest|shinkai> [build|upload] [device]"
    echo "   or: curl -sf <url> | bash -s <lunaris|lineage|evolution|axion|crdroid|derpfest|shinkai> [build|upload] [device]"
    echo ""
    echo "  build   (default) run the full pipeline: build + stage + release + notify"
    echo "  upload  skip the build, only stage + release + notify using whatever is"
    echo "          already in out/target/product/*/*.zip"
    echo ""
    echo "  device  'all' (default) builds every device for that ROM, or name one"
    echo "          of them for a single-device build. Valid devices per ROM:"
    for rom in "${!ROM_DEVICES[@]}"; do
        echo "            $rom: ${ROM_DEVICES[$rom]}"
    done
    exit 1
}

[ -z "$TARGET" ] && usage

case "$TARGET" in
    lunaris|lineage|evolution|axion|crdroid|derpfest|shinkai) ;;
    *)
        echo "✗ Unknown target: '$TARGET'"
        usage
        ;;
esac

case "$MODE" in
    build|upload) ;;
    *)
        echo "✗ Unknown mode: '$MODE'"
        usage
        ;;
esac

if [ "$DEVICE" != "all" ]; then
    valid_device=0
    for d in ${ROM_DEVICES[$TARGET]}; do
        [ "$d" = "$DEVICE" ] && valid_device=1 && break
    done
    if [ "$valid_device" -ne 1 ]; then
        echo "✗ Unknown device '$DEVICE' for target '$TARGET'"
        echo "  Valid devices for $TARGET: all, ${ROM_DEVICES[$TARGET]}"
        usage
    fi
fi

# ------------------------------------------------------------------------------
# Shared setup
# ------------------------------------------------------------------------------

# Configure git to authenticate against github.com via a request header
# instead of embedding the token in the URL. URL-embedded tokens get stripped
# by git on GitHub's redirect, which is why we were getting "Username for
# 'https://github.com':" prompts. The header survives redirects and applies
# to every git/repo operation.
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
    if [ -f .env ]; then
        export $(cat .env | grep -v '#' | xargs)
    elif [ -f ../.env ]; then
        export $(cat ../.env | grep -v '#' | xargs)
    else
        echo env missing
        exit 1
    fi
    # Notification credentials are interpolated by this shell, so build tools
    # do not need them in their environment.
    export -n TELEGRAM_BOT_TOKEN TELEGRAPH_TOKEN
    # Runs in both build and upload modes — ensures auth is set before any
    # git clone / git push, even when common_prep() is skipped (upload mode).
    setup_git_auth
}

common_prep() {
    load_env
    rm -rf .repo/local_manifests/
    rm -rf device/lge vendor/lineage-priv/keys
    rm -rf vendor/lge/ kernel/lge/msm8996 vendor/extras
    rm -rf hardware/qcom-caf device/axion
}

common_env_exports() {
    export TARGET_USES_PICO_GAPPS=true
    export SELINUX_IGNORE_NEVERALLOWS=true
    export WITH_GMS=false
    export TARGET_INCLUDE_BCR=false
    export TARGET_PREBUILT_BCR=false
    export TARGET_ENABLE_BLUR=false
    export AXION_MAINTAINER=xc112lg
    export TARGET_INCLUDE_BCR=false
    export USE_CCACHE=1
    export CCACHE_MAXSIZE="50G"
    export SKIP_ABI_CHECKS=true

    #ource <(curl -sf https://raw.githubusercontent.com/xc112lg/scripts/refs/heads/lunaris/rbe8.sh) >/dev/null 2>&1
    source <(curl -sf https://raw.githubusercontent.com/xc112lg/lg_releases/refs/heads/main/rbe_env.sh) >/dev/null 2>&1
    set +x
    # Restart the filter so it also learns the RBE variables exported above.
    exec > >(redact_build_output) 2>&1
}

fixesdev() {

#grep -q 'errno != EINVAL && errno != ENOSYS' bionic/libc/upstream-openbsd/android/include/arc4random.h && echo "already applied, skipping" || curl -sL https://raw.githubusercontent.com/xc112lg/evolutiion_lgg6/refs/heads/main/arc4random_wipeonfork1.patch | patch -p1

sed -i '/# Add wlan to PRODUCT_SOONG_NAMESPACES/,/hardware\/qcom-caf\/wlan\/qcwcn/{
  /# Add wlan to PRODUCT_SOONG_NAMESPACES/i\
ifeq ($(BOARD_WLAN_DEVICE),qcwcn)
  /hardware\/qcom-caf\/wlan\/qcwcn$/a\
endif
}' hardware/qcom-caf/common/BoardConfigQcom.mk

grep -q '^[[:space:]]*# props\.append("ro\.adb\.secure=1")' build/soong/scripts/gen_build_prop.py ||
sed -i 's/^\([[:space:]]*\)props\.append("ro\.adb\.secure=1")/\1# props.append("ro.adb.secure=1")/' build/soong/scripts/gen_build_prop.py

            cat >> device/lge/msm8996-common/vendor_prop.mk << 'EOF'

# Enable blurs, hidden under dev option
PRODUCT_PROPERTY_OVERRIDES += \
    ro.sf.blurs_are_expensive=1 \
    ro.surface_flinger.supports_background_blur=1 \
    persist.sys.sf.disable_blurs=1 \
    ro.launcher.blur.appLaunch=0 \
    debug.renderengine.blur_algorithm=kawase2
EOF

sed -i '/<\/resources>/i\
\
    <!-- Default for Settings.Global.DISABLE_WINDOW_BLURS -->\
    <integer name="def_disable_window_blurs">1</integer>' device/lge/msm8996-common/overlay-lineage/lineage-sdk/packages/LineageSettingsProvider/res/values/defaults.xml

}

# ------------------------------------------------------------------------------
# Variant: Evolution X
# ------------------------------------------------------------------------------
run_evolution() {
    common_prep
        repo init -u https://github.com/Evolution-X/manifest -b bka --git-lfs --depth=1
         git clone https://github.com/xc112lg/local_manifests --depth 1 -b evo16 .repo/local_manifests
         curl -sf https://raw.githubusercontent.com/xc112lg/lg_releases/refs/heads/main/resync.sh | bash
    common_env_exports
    fixesdev
        curl -sf https://raw.githubusercontent.com/xc112lg/lg_releases/refs/heads/main/blur.sh | bash
     #   sed -i '$a -include vendor/evolution-priv/keys/keys.mk' device/lge/msm8996-common/msm8996.mk
       sed -i '\|vendor/extras/prebuilt/product/fonts,\$(TARGET_COPY_OUT_PRODUCT)/fonts|d' vendor/extras/evolution.mk
    sed -i '/<string-array name="emoji_style_entries">/,/<\/string-array>/{/emoji_style_stock/!{/<item>/d}}' packages/apps/Evolver/res/values/evolution_arrays.xml
    sed -i '/<string-array name="emoji_style_values">/,/<\/string-array>/{/<item>android<\/item>/!{/<item>/d}}' packages/apps/Evolver/res/values/evolution_arrays.xml
    sed -i '/fonts_customization_emoji_\(ios\|samsung\|swiftui\|facebook\)\.xml/d' vendor/extras/evolution.mk

    . build/envsetup.sh

    local devices=(${ROM_DEVICES[evolution]})
    if [ "$DEVICE" != "all" ]; then
        devices=("$DEVICE")
    fi

    for dev in "${devices[@]}"; do
        lunch "lineage_${dev}-bp4a-userdebug"
        make installclean
        m evolution
        if [ $? -ne 0 ]; then
            echo "✗ Build failed for $dev — aborting, skipping upload."
            exit 1
        fi

    copy_artifacts

    rm -rf out/target/product/${dev}
    done

    run_upload_evolution
}

# ------------------------------------------------------------------------------
# Variant: crDroid (built on the crDroid 16.0 source tree with crDroid's
# feature-flag overlay files layered on top)
# ------------------------------------------------------------------------------
run_crdroid() {
    common_prep
       repo init -u https://github.com/crdroidandroid/android.git -b 16.0 --git-lfs --no-clone-bundle --depth=1
       git clone https://github.com/xc112lg/local_manifests --depth 1 -b ll .repo/local_manifests
       cd frameworks/base;git reset --hard 71eec03e;cd -
       curl -sf https://raw.githubusercontent.com/xc112lg/lg_releases/refs/heads/main/resync.sh | bash
    common_env_exports
    fixesdev
        grep -q "OPTION_CHECK_BRACKETS" frameworks/base/core/java/android/database/sqlite/SQLiteTokenizer.java 2>/dev/null && echo "already patched, skipping" || curl -L https://github.com/Evolution-X/frameworks_base/commit/5fc391bd5ab762123490a83c405d0ed0e23b7802.patch | git -C frameworks/base am
        curl -sf https://raw.githubusercontent.com/xc112lg/lg_releases/refs/heads/main/blur.sh | bash
        curl -sf https://raw.githubusercontent.com/xc112lg/lg_releases/refs/heads/main/crdframework16.sh | bash

      #  curl -sL https://raw.githubusercontent.com/xc112lg/evolutiion_lgg6/refs/heads/main/init.qcom.usb.rc.patch | patch -d device/lge/msm8996-common -p0
        sed -i 's|"maintainer": "\${MAINTAINER:-}"|"maintainer": "xc112lg"|' vendor/lineage/build/tools/createjson.sh
        sed -i 's|https://raw\.githubusercontent\.com/crdroidandroid|https://raw.githubusercontent.com/xc112lg|g' packages/apps/Settings/src/com/android/settings/deviceinfo/firmwareversion/BuildMaintainerPreference.kt

        # sed -i 's/vendor\.usb\.rndis\.func\.name=rnsis_bam/vendor.usb.rndis.func.name=rndis_bam \\/' device/lge/msm8996-common/vendor_prop.mk
        # sed -i '/vendor\.usb\.rndis\.func\.name=rndis_bam \\/a\    persist.vendor.usb.config.extra=none' device/lge/msm8996-common/vendor_prop.mk

     . build/envsetup.sh

    local devices=(${ROM_DEVICES[crdroid]})
    if [ "$DEVICE" != "all" ]; then
        devices=("$DEVICE")
    fi

    for dev in "${devices[@]}"; do
        lunch "lineage_${dev}-bp4a-userdebug"
        make installclean
        m bacon
        if [ $? -ne 0 ]; then
            echo "✗ Build failed for $dev — aborting, skipping upload."
            exit 1
        fi

    copy_artifacts
    rm -rf out/target/product/${dev}    
    done

    run_upload_crdroid
}

# ------------------------------------------------------------------------------
# Variant: Lunaris AOSP (lineage-derived, same lunch/bacon flow as crDroid)
# ------------------------------------------------------------------------------
run_lunaris() {
    common_prep
       repo init -u https://github.com/Lunaris-AOSP/android -b 16.2 --git-lfs --depth=1
       git clone https://github.com/xc112lg/local_manifests --depth 1 -b ll .repo/local_manifests
       curl -sf https://raw.githubusercontent.com/xc112lg/lg_releases/refs/heads/main/resync.sh | bash
    common_env_exports
    fixesdev
        curl -sf https://raw.githubusercontent.com/xc112lg/lg_releases/refs/heads/main/blur.sh | bash

   cat >> device/lge/msm8996-common/vendor_prop.mk << 'EOF'


PRODUCT_PROPERTY_OVERRIDES += \
    ro.lunaris.maintainer=xc112lg
EOF

# sed -i '\|vendor/extras/product/fonts,\$(TARGET_COPY_OUT_PRODUCT)/fonts|d' vendor/extras/config.mk
# sed -i '/fonts_customization_emoji_\(ios\|samsung\|swiftui\|facebook\)\.xml/d' vendor/extras/config.mk
    export WITH_ADB_INSECURE=true

    grep -q "OPTION_CHECK_BRACKETS" frameworks/base/core/java/android/database/sqlite/SQLiteTokenizer.java 2>/dev/null && echo "already patched, skipping" || curl -L https://github.com/Evolution-X/frameworks_base/commit/5fc391bd5ab762123490a83c405d0ed0e23b7802.patch | git -C frameworks/base am
     . build/envsetup.sh

    local devices=(${ROM_DEVICES[lunaris]})
    if [ "$DEVICE" != "all" ]; then
        devices=("$DEVICE")
    fi

    for dev in "${devices[@]}"; do
        lunch "lineage_${dev}-bp4a-userdebug"
        make installclean
        m bacon
        if [ $? -ne 0 ]; then
            echo "✗ Build failed for $dev — aborting, skipping upload."
            exit 1
        fi
    copy_artifacts
    rm -rf out/target/product/${dev}
    done

    run_upload_lunaris
}

# ------------------------------------------------------------------------------
# Variant: AxionAOSP (https://github.com/AxionAOSP/android/tree/lineage-23.2)
# Build flow per the AxionAOSP README: axion <device> <type> <gms-variant>,
# then ax -br -j<n>. Keys are generated once with gk -s.
# ------------------------------------------------------------------------------
run_axion() {
    common_prep
       repo init -u https://github.com/AxionAOSP/android.git -b lineage-23.2 --git-lfs
       git clone https://github.com/xc112lg/local_manifests --depth 1 -b ax .repo/local_manifests
       curl -sf https://raw.githubusercontent.com/xc112lg/lg_releases/refs/heads/main/resync.sh | bash
    common_env_exports
    fixesdev
        curl -sf https://raw.githubusercontent.com/xc112lg/lg_releases/refs/heads/main/blur.sh | bash


sed -i '/^cc_prebuilt_library_shared {$/{N;/name: "libbinder-v32",/{:a;N;/\n}$/!ba;d}}' hardware/lineage/compat/Android.bp


perl -0pi -e 's/^.*vendor_sysfs_.*\n//mg; s/^ifdef\(`HAS_KGSL_MAX_GPUCLK.*?^\x27\)\n//msg; s/\n{3,}/\n\n/g; s/\A\n+//; s/\A(?!#)/# sysfs_* types only; vendor_sysfs_* are not declared in this tree\n/ if $ARGV=~m{kernel_manager}' device/axion/common/sepolicy/vendor/qcom/ax_kernel_manager.te && grep -c vendor_sysfs device/axion/common/sepolicy/vendor/qcom/ax_kernel_manager.te
perl -0pi -e 's/^# battery, devfreq, graphics, kgsl sysfs.*\n//mg; s/^allow ax_diagnostics sysfs_(battery_supply|devfreq|graphics|kgsl)\b.*\n//mg; s/\n{3,}/\n\n/g' device/axion/common/sepolicy/private/ax_diagnostics.te && grep -c 'sysfs_devfreq\|sysfs_battery_supply\|sysfs_graphics\|sysfs_kgsl' device/axion/common/sepolicy/private/ax_diagnostics.te

    . build/envsetup.sh

    # One-time private key generation (required by AxionOS before building)
    gk -s

    local devices=(${ROM_DEVICES[axion]})
    if [ "$DEVICE" != "all" ]; then
        devices=("$DEVICE")
    fi

    for dev in "${devices[@]}"; do
        # axion <device_codename> [user|userdebug|eng] [gms|pico|core|full|va]
        axion "$dev" userdebug va
        if [ $? -ne 0 ]; then
            echo "✗ axion lunch failed for $dev — aborting, skipping upload."
            exit 1
        fi
        ax -br -j"$(nproc)"
        if [ $? -ne 0 ]; then
            echo "✗ Build failed for $dev — aborting, skipping upload."
            exit 1
        fi
    done

    run_upload_axion
}

# ------------------------------------------------------------------------------
# Variant: DerpFest (not yet configured — add the manifest/repo init steps here
# following the same pattern as the other ROMs, then remove this stub)
# ------------------------------------------------------------------------------
run_derpfest() {
    echo "✗ derpfest build is not configured yet. Add its repo init and lunch/build steps to run_derpfest()."
    exit 1
}

# ------------------------------------------------------------------------------
# Variant: Shinkai AOSP (ShinkaiProject/shinkai_manifest, hekkaideka branch)
# ------------------------------------------------------------------------------
run_shinkai() {
    common_prep
       repo init -u https://github.com/ShinkaiProject/shinkai_manifest -b hekkaideka --git-lfs --depth=1
       git clone https://github.com/xc112lg/local_manifests --depth 1 -b shin .repo/local_manifests
       curl -sf https://raw.githubusercontent.com/xc112lg/lg_releases/refs/heads/main/resync.sh | bash
    common_env_exports
    fixesdev
        curl -sf https://raw.githubusercontent.com/xc112lg/lg_releases/refs/heads/main/blur.sh | bash

    sed -i 's#$(call inherit-product, vendor/lineage/config/common_full_phone.mk)#$(call inherit-product, vendor/custom/config/common_full_phone.mk)#' device/lge/h870/lineage_h870.mk
    sed -i 's#$(call inherit-product, vendor/lineage/config/common_full_phone.mk)#$(call inherit-product, vendor/custom/config/common_full_phone.mk)#' device/lge/h870d/lineage_h870d.mk
    sed -i 's#$(call inherit-product, vendor/lineage/config/common_full_phone.mk)#$(call inherit-product, vendor/custom/config/common_full_phone.mk)#' device/lge/h872/lineage_h872.mk
    sed -i 's#$(call inherit-product, vendor/lineage/config/common_full_phone.mk)#$(call inherit-product, vendor/custom/config/common_full_phone.mk)#' device/lge/h873/lineage_h873.mk
    sed -i 's#$(call inherit-product, vendor/lineage/config/common_full_phone.mk)#$(call inherit-product, vendor/custom/config/common_full_phone.mk)#' device/lge/us997/lineage_us997.mk
    sed -i '$a SHINKAI_MAINTAINER := "xc112lg"' device/lge/msm8996-common/BoardConfigCommon.mk

    . build/envsetup.sh

    local devices=(${ROM_DEVICES[shinkai]})
    if [ "$DEVICE" != "all" ]; then
        devices=("$DEVICE")
    fi

    for dev in "${devices[@]}"; do
        lunch "lineage_${dev}-bp4a-userdebug"
        make installclean
        m bacon
        if [ $? -ne 0 ]; then
            echo "✗ Build failed for $dev — aborting, skipping upload."
            exit 1
        fi
    done

    run_upload_shinkai
}

# ------------------------------------------------------------------------------
# Read (never set) the security patch date baked into the freshly built image.
# Pulled straight from out/target/product/*/system/build.prop, formatted as
# "Month Year" (e.g. "August 2026"); falls back to the raw value if `date`
# can't parse it, or "Unknown" if build.prop / the prop isn't found.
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

# ------------------------------------------------------------------------------
# Stage 1: clone the target repo and copy build output into it. Changes into
# the cloned repo directory when finished.
# ------------------------------------------------------------------------------
copy_artifacts() {
    local repo="$RELEASE_REPO"

    # local built_zips=(out/target/product/*/*.zip)
    # if [ ${#built_zips[@]} -eq 0 ]; then
    #     echo "✗ No built zip found under out/target/product/*/ — did the build succeed?"
    #     exit 1
    # fi

   # rm -rf "$repo"
    git clone -q "https://github.com/xc112lg/${repo}" >/dev/null 2>&1

    mv out/target/product/*/*.zip "$repo/"

    for img in out/target/product/*/recovery.img; do
        device=$(basename "$(dirname "$img")")
        cp "$img" "$repo/${device}_recovery.img"
    done

    # for img in out/target/product/*/boot.img; do
    #     device=$(basename "$(dirname "$img")")
    #     cp "$img" "$repo/${device}_boot.img"
    # done

    # Global on purpose (no 'local') — read now while out/ is still relative
    # to the source root, before we cd into $repo below. release_and_notify
    # uses this to fill in {{SECURITY_PATCH}}.
    SECURITY_PATCH="$(get_security_patch)"

   # cd "$repo"

    # Drop the stock recovery/OTA package before uploading
    if [ "$TARGET" = "lineage" ] || [ "$TARGET" = "axion" ]; then
        rm -f *-ota.zip
    fi


}



stage_artifacts() {
    local repo="$RELEASE_REPO"

    SECURITY_PATCH="$(get_security_patch)"

    cd "$repo"

    # Drop the stock recovery/OTA package before uploading
    if [ "$TARGET" = "lineage" ] || [ "$TARGET" = "axion" ]; then
        rm -f *-ota.zip
    fi
}

# ------------------------------------------------------------------------------
# Stage 2: GitHub release + Telegram notify. Only the handful of fields that
# differ between ROMs (title, banner, issues/fixes/notes bullets, hashtag) are
# passed in; everything else comes from the one shared TEMPLATE below.
# ------------------------------------------------------------------------------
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

    if ! command -v gh &> /dev/null; then
        echo "GitHub CLI 'gh' not found. Downloading and installing..."
        wget -q https://github.com/cli/cli/releases/download/v2.40.1/gh_2.40.1_linux_amd64.tar.gz
        tar -xf gh_2.40.1_linux_amd64.tar.gz
        sudo mv gh_*_linux_amd64/bin/gh /usr/local/bin/ >/dev/null 2>&1
        echo "GitHub CLI 'gh' installed successfully."
    else
        echo "GitHub CLI 'gh' is already installed."
    fi

    if ! gh auth status &> /dev/null; then
        gh auth login --with-token "$GH_TOKEN" >/dev/null 2>&1
    else
        echo "Already authenticated with GitHub."
    fi

    local base_version="${custom_version:-$version_default}"
    local version="$base_version"
    local suffix=1

    while gh release view "$version" &> /dev/null; do
        suffix=$((suffix + 1))
        version="${base_version}-${suffix}"
    done

    git tag -a "$version" -m "Release $version"
    git push origin "$version" --force -q >/dev/null 2>&1

    declare -a filenames
    filenames=(*.zip *.img *.txt *.json)

    if ! gh release create "$version" --title "Release $version" --notes "Release notes" >/dev/null 2>&1; then
        echo "Error: Failed to create the release."
        exit 1
    fi

    for filename in "${filenames[@]}"; do
        if ! gh release upload "$version" "$filename" --clobber >/dev/null 2>&1; then
            echo "⚠ Failed to upload $filename — continuing"
        fi
    done

    echo "Files uploaded successfully."

    # ============================================
    # TELEGRAM NOTIFICATION
    # ============================================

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

    local CHANGELOG_URL="https://t.me/ProjectInfinityX/1882"

    if [ -n "${TELEGRAPH_TOKEN:-}" ]; then
        local CHANGELOG_CONTENT
        CHANGELOG_CONTENT=$(curl -fsSL \
            "https://raw.githubusercontent.com/Evolution-X/changelog/refs/heads/bka/changelogs/LATEST.txt" 2>/dev/null)

        if [ -n "$CHANGELOG_CONTENT" ]; then
            local TELEGRAPH_RESPONSE
            TELEGRAPH_RESPONSE=$(curl -s \
                -X POST "https://api.telegra.ph/createPage" \
                -d "access_token=$TELEGRAPH_TOKEN" \
                --data-urlencode "title=Changelog $(date '+%Y-%m-%d')" \
                --data-urlencode "author_name=xc112lg" \
                --data-urlencode "content=[{\"tag\":\"pre\",\"children\":[$(jq -Rs . <<< "$CHANGELOG_CONTENT")]}]")

            CHANGELOG_URL=$(echo "$TELEGRAPH_RESPONSE" | jq -r '.result.url // empty')
            if [ -n "$CHANGELOG_URL" ]; then
                echo "✓ Changelog uploaded: $CHANGELOG_URL"  > /dev/null
            else
                CHANGELOG_URL="https://t.me/ProjectInfinityX/1882"
                echo "⚠ Failed to create Telegraph page"
            fi
        fi
    fi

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
            download_links="<a href=\"${url}\">GitHub</a> | <a href=\"https://sourceforge.net/projects/nikgapps/files/Releases/Android-16/\">SourceForge</a>"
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

    # GApps line shown once, not repeated per entry
    DOWNLOADS_SECTION+="
🔹 🎯 GApps Package <a href=\"https://sourceforge.net/projects/nikgapps/files/Releases/Android-16/\">SourceForge</a>"

    # ============================================
    # XDA BBCODE OUTPUT: two files, ROM list and recovery list, each pasteable
    # as its own xdaforums.com post
    # ============================================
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

    # Substitute placeholders now that CHANGELOG_URL/DOWNLOADS_SECTION are known
    telegram_message="${telegram_message//\{\{CHANGELOG_URL\}\}/$CHANGELOG_URL}"
    telegram_message="${telegram_message//\{\{DOWNLOADS_SECTION\}\}/$DOWNLOADS_SECTION}"
    telegram_message="${telegram_message//\{\{BUILD_DATE\}\}/$(date '+%d/%m/%y')}"

    if [ -z "${TELEGRAM_BOT_TOKEN:-}" ] || [ -z "${TELEGRAM_CHAT_ID:-}" ]; then
        echo "⚠ Telegram credentials not set. Skipping Telegram notifications."
        return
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

# ------------------------------------------------------------------------------
# Variant configs
# ------------------------------------------------------------------------------
run_upload_evolution() {
    stage_artifacts
    release_and_notify \
        "lgevo" \
        "https://github.com/Evolution-X/manifest/raw/bka/Banner.png" \
        "EvolutionX-16.0" \
        "Evolution-X" \
        "NFC not working" \
        "NFC wont spawn on non NFC variant
Remove font showing up on setting" \
        "Deleted additional fonts to save more space
Debloated
Reintroduce Sandbox cause someone need to hide apps from wife
Work with both core and basic gapps
Signed
Includes MIUI Camera,Lunari Dolby
July security patch
Default Kernel Sashimi"
}

run_upload_lunaris() {
    stage_artifacts
    release_and_notify \
        "lglunaris" \
        "https://avatars.githubusercontent.com/u/193316573?s=200&v=4" \
        "Lunaris AOSP" \
        "LunarisAOSP" \
        "NFC not working" \
        "NFC wont spawn on non NFC variant
Remove font showing up on setting" \
        "Deleted additional fonts to save more space
Debloated
Reintroduce Sandbox cause someone need to hide apps from wife
Work with both core and basic gapps
Signed
Includes MIUI Camera,Lunari Dolby
July security patch
Default Kernel Sashimi"
}

run_upload_crdroid() {
    stage_artifacts
    release_and_notify \
        "lgcrDroid" \
        "https://avatars.githubusercontent.com/u/9610671?s=200&v=4" \
        "crDroid" \
        "crDroid" \
        "NFC not working" \
        "NFC wont spawn on non NFC variant
Remove font showing up on setting" \
        "Deleted additional fonts to save more space
Debloated
Reintroduce Sandbox cause someone need to hide apps from wife
Work with both core and basic gapps
Signed
Includes MIUI Camera,Lunari Dolby
July security patch
Default Kernel Sashimi"
}

run_upload_axion() {
    stage_artifacts
    release_and_notify \
        "lgaxion" \
        "https://github.com/AxionAOSP.png" \
        "AxionAOSP" \
        "AxionAOSP" \
        "NFC not working" \
        "NFC wont spawn on non NFC variant
Remove font showing up on setting" \
        "Debloated
Work with both core and basic gapps
Signed
July security patch"
}

run_upload_derpfest() {
    echo "✗ derpfest upload is not configured yet. Add its release config to run_upload_derpfest()."
    exit 1
}

run_upload_lineage() {
    stage_artifacts
    release_and_notify \
        "lineage-23.2" \
        "https://raw.githubusercontent.com/LineageOS/hudson/main/lineage-banner.png" \
        "LineageOS 23.2" \
        "LineageOS" \
        "NFC not working" \
        "NFC wont spawn on non NFC variant
Remove font showing up on setting" \
        "Deleted additional fonts to save more space
Debloated
Work with both core and basic gapps
Signed
July security patch
Default Kernel Swan"
}

# ------------------------------------------------------------------------------
# Variant configs (Shinkai)
# ------------------------------------------------------------------------------
run_upload_shinkai() {
    stage_artifacts
    release_and_notify \
        "lgshinkai" \
        "https://github.com/ShinkaiProject/.github/blob/main/ShinkaiBanner.png?raw=true" \
        "Shinkai AOSP" \
        "ShinkaiAOSP" \
        "NFC not working" \
        "NFC wont spawn on non NFC variant
Remove font showing up on setting" \
        "Deleted additional fonts to save more space
Debloated
Work with both core and basic gapps
Signed
July security patch"
}

# ------------------------------------------------------------------------------
# Variant: LineageOS 23.2 (https://github.com/LineageOS/android/tree/lineage-23.2)
# ------------------------------------------------------------------------------
run_lineage() {
    common_prep
       repo init -u https://github.com/LineageOS/android.git -b lineage-23.2 --git-lfs --depth=1
       git clone https://github.com/xc112lg/local_manifests --depth 1 -b ll .repo/local_manifests
       curl -sf https://raw.githubusercontent.com/xc112lg/lg_releases/refs/heads/main/resync.sh | bash
    common_env_exports
    fixesdev
        curl -sf https://raw.githubusercontent.com/xc112lg/lg_releases/refs/heads/main/blur.sh | bash

    grep -q "OPTION_CHECK_BRACKETS" frameworks/base/core/java/android/database/sqlite/SQLiteTokenizer.java 2>/dev/null && echo "already patched, skipping" || curl -L https://github.com/Evolution-X/frameworks_base/commit/5fc391bd5ab762123490a83c405d0ed0e23b7802.patch | git -C frameworks/base am

sed -E -i '/^cc_prebuilt_library_shared \{$/{N; /\n    name: "libprotobuf-cpp-(full|lite)-(3\.9\.1|21\.12)-vendorcompat",$/{:a; N; /\n\}$/!ba; d}}' hardware/lineage/compat/Android.bp
    . build/envsetup.sh

    local devices=(${ROM_DEVICES[lineage]})
    if [ "$DEVICE" != "all" ]; then
        devices=("$DEVICE")
    fi

    for dev in "${devices[@]}"; do
        lunch "lineage_${dev}-bp4a-userdebug"
        make installclean
        m bacon
        if [ $? -ne 0 ]; then
            echo "✗ Build failed for $dev — aborting, skipping upload."
            exit 1
        fi
    copy_artifacts
    rm -rf out/target/product/${dev}
    done

    run_upload_lineage
}

# ------------------------------------------------------------------------------
# Dispatch
# ------------------------------------------------------------------------------
if ! command -v python3 >/dev/null; then
    echo "Python 3 is required to redact build output."
    exit 1
fi
exec > >(redact_build_output) 2>&1
load_env
set +x
exec > >(redact_build_output) 2>&1

if [ "$MODE" = "upload" ]; then
    echo "▶ Starting blossom upload-only: $TARGET"
    case "$TARGET" in
        evolution) run_upload_evolution ;;
        lineage)   run_upload_lineage ;;
        lunaris)   run_upload_lunaris ;;
        axion)     run_upload_axion ;;
        crdroid)   run_upload_crdroid ;;
        derpfest)  run_upload_derpfest ;;
        shinkai)   run_upload_shinkai ;;
    esac
    echo "✓ Finished blossom upload-only: $TARGET"
else
    echo "▶ Starting lg build: $TARGET"
    case "$TARGET" in
        evolution) run_evolution ;;
        lineage)   run_lineage ;;
        lunaris)   run_lunaris ;;
        axion)     run_axion ;;
        crdroid)   run_crdroid ;;
        derpfest)  run_derpfest ;;
        shinkai)   run_shinkai ;;
    esac
fi
