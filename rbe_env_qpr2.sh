# Source from the Android QPR2 tree root.
_qpr2_setup() {
    local repo=https://github.com/xc112lg/BuildBuddy-RBE.git
    local branch=17-evolution-qpr2
    local dir=.tmp/BuildBuddy-RBE-qpr2
    local patch_file
    if [[ ! -d "$dir/.git" ]]; then
        git clone --depth=1 --branch "$branch" "$repo" "$dir" || return 1
    fi
    [[ $(git -C "$dir" remote get-url origin) == "$repo" ]] || return 1
    git -C "$dir" pull --ff-only origin "$branch" || return 1
    for patch_file in "$dir"/patches/{qpr2-cronet-hardening,android-rbe-buildbuddyfix-defaults}.patch; do
        if patch --dry-run -R -f -p1 < "$patch_file" >/dev/null 2>/dev/null; then
            continue
        fi
        patch --forward --batch -p1 < "$patch_file" || return 1
    done
    bash "$dir/scripts/build_patched_reclient.sh" .
}
_qpr2_setup || return 1
unset -f _qpr2_setup






export BUILDBUDDY_API_KEY="TiSwe8UkxFNSWaPi0LaQ"
export USE_RBE=1
export USE_REWRAPPER=true
export SOONG_NINJA=ninja

# 1. Parallelism & Resource Tuning
export NINJA_REMOTE_NUM_JOBS=900
export RBE_local_resource_fraction=0.85
export RBE_cas_concurrency=100
export RBE_download_buffer_size=50000

# 2. BuildBuddy Service & Auth
#export RBE_DIR="prebuilts/remoteexecution-client/buildbuddyfix"
export RBE_DIR="$(pwd)/prebuilts/remoteexecution-client/buildbuddyfix"
export RBE_service="remote.buildbuddy.io:443"
export RBE_remote_headers="x-buildbuddy-api-key=$BUILDBUDDY_API_KEY"
export RBE_service_no_auth=true
export RBE_use_rpc_credentials=false
export RBE_use_unified_downloads=true
export RBE_use_unified_uploads=true

# 3. Include Scanner Dependency Cache (Eliminates local scandeps CPU bottleneck)
export RBE_enable_deps_cache=true
export RBE_deps_cache_max_mb=2048
export RBE_experimental_goma_deps_cache=true
export RBE_experimental_goma_deps_cache_size=500000

# 4. In-Memory Ramdisk for Temp Compiler Files
export TMPDIR=/dev/shm

# 5. JVM Tuning for 59 GB RAM
export _JAVA_OPTIONS="-XX:+UseParallelGC -Xms4g -Xmx16g -XX:MaxMetaspaceSize=1g"

# 6. Remote Execution Strategies (Cloud First with local fallback safety)
export RBE_CXX_EXEC_STRATEGY=remote_local_fallback
export RBE_CXX_LINKS_EXEC_STRATEGY=remote_local_fallback
export RBE_JAVAC_EXEC_STRATEGY=remote_local_fallback
export RBE_R8_EXEC_STRATEGY=remote_local_fallback
export RBE_D8_EXEC_STRATEGY=remote_local_fallback
export RBE_METALAVA_EXEC_STRATEGY=remote_local_fallback
export RBE_TURBINE_EXEC_STRATEGY=remote_local_fallback
export RBE_SIGNAPK_EXEC_STRATEGY=remote_local_fallback
export RBE_JAR_EXEC_STRATEGY=remote_local_fallback
export RBE_ZIP_EXEC_STRATEGY=remote_local_fallback

# 7. Enable RBE across all supported toolchains
export RBE_CXX=1
export RBE_CXX_LINKS=1
export RBE_JAVAC=1
export RBE_R8=1
export RBE_D8=1
export RBE_METALAVA=1
export RBE_TURBINE=1
export RBE_SIGNAPK=1
export RBE_JAR=1
export RBE_ZIP=1
export RBE_JAVA_POOL=default
export RBE_METALAVA_POOL=default
export RBE_LINT_POOL=default
