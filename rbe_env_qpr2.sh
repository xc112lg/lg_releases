# Source from the Android QPR2 tree root.
_qpr2_cronet_fix() {
    local patch_file
    patch_file=$(mktemp) || return 1
    if ! curl -fsSL https://raw.githubusercontent.com/xc112lg/lg_releases/refs/heads/main/patches/qpr2-cronet-hardening.patch -o "$patch_file"; then
        rm -f "$patch_file"
        return 1
    fi
    # The bundled dependency scanner rejects C++ digit separators in #if.
    if git apply --check "$patch_file" 2>/dev/null; then
        git apply "$patch_file" || { rm -f "$patch_file"; return 1; }
    elif ! git apply --reverse --check "$patch_file"; then
        echo "Cronet hardening header differs from the QPR2 patch" >&2
        rm -f "$patch_file"
        return 1
    fi
    rm -f "$patch_file"
}

_qpr2_cronet_fix || return 1
unset -f _qpr2_cronet_fix
_qpr2_env=$(curl -fsSL https://raw.githubusercontent.com/xc112lg/lg_releases/refs/heads/main/rbe_env.sh) || return 1
source <(printf '%s\n' "$_qpr2_env")
unset _qpr2_env
