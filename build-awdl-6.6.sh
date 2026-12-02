#!/bin/bash
set -euo pipefail

MODE="${1:-all}"
ROOT_DIR="$PWD"
LOG_FILE="$ROOT_DIR/log.txt"
if [ "$MODE" = "base" ] || [ "$MODE" = "all" ]; then
    : > "$LOG_FILE"
fi

export TZ="Asia/Jakarta"
export ARCH="arm64"
export SUBARCH="arm64"
export CLANG_MAJOR="${CLANG_MAJOR:-latest}"

log() {
    echo "$*" | tee -a "$LOG_FILE"
}

die() {
    log "FATAL: $*"
    exit 1
}

log "=== Checking host build dependencies (mode=$MODE) ==="
REQUIRED_PKGS="bc bison build-essential curl flex git jq kmod libelf-dev libssl-dev pahole python3 rsync tar xz-utils"
MISSING_PKGS=""
for pkg in $REQUIRED_PKGS; do
    dpkg -s "$pkg" >/dev/null 2>&1 || MISSING_PKGS="$MISSING_PKGS $pkg"
done
if [ -n "$MISSING_PKGS" ]; then
    log "Installing missing packages:$MISSING_PKGS"
    sudo apt-get update -y >> "$LOG_FILE" 2>&1
    sudo apt-get install -y --no-install-recommends $MISSING_PKGS >> "$LOG_FILE" 2>&1 || die "failed to install dependencies"
fi

CLANG_DIR="$ROOT_DIR/toolchain/Alchemist-LLVM"
mkdir -p "$ROOT_DIR/toolchain"
if [ ! -x "$CLANG_DIR/bin/clang" ]; then
    GH_AUTH_ARGS=()
    if [ -n "${GITHUB_TOKEN:-}" ]; then
        GH_AUTH_ARGS=(-H "Authorization: Bearer ${GITHUB_TOKEN}")
    fi

    RELEASE_JSON=$(curl -sL --max-time 15 "${GH_AUTH_ARGS[@]+"${GH_AUTH_ARGS[@]}"}" "https://api.github.com/repos/nekoshirro/Alchemist-LLVM/releases/latest" 2>/dev/null || true)
    if ! echo "$RELEASE_JSON" | jq -e '.assets | length > 0' >/dev/null 2>&1; then
        RELEASE_JSON=$(curl -sL --max-time 15 "${GH_AUTH_ARGS[@]+"${GH_AUTH_ARGS[@]}"}" "https://api.github.com/repos/nekoshirro/Alchemist-LLVM/releases?per_page=5" 2>/dev/null | jq -c '[.[] | select((.assets | length) > 0)][0] // empty' 2>/dev/null || true)
    fi

    if [ -z "$CLANG_MAJOR" ] || [ "$CLANG_MAJOR" = "latest" ]; then
        CLANG_URL=$(echo "$RELEASE_JSON" | jq -r '
            [ .assets[]?
              | select(.name | test("^Alchemist-LLVM-[0-9]+-.*\\.tar\\.xz$"))
              | { major: ((.name | capture("^Alchemist-LLVM-(?<m>[0-9]+)-").m) | tonumber), name: .name, url: .browser_download_url }
            ] | sort_by(.major, .name) | last | .url // empty
        ' 2>/dev/null)
    else
        CLANG_URL=$(echo "$RELEASE_JSON" | jq -r --arg major "$CLANG_MAJOR" '
            [ .assets[]?
              | select((.name | startswith("Alchemist-LLVM-" + $major + "-")) and (.name | endswith(".tar.xz")))
            ] | sort_by(.name) | last | .browser_download_url // empty
        ' 2>/dev/null)
    fi

    if [ -z "${CLANG_URL:-}" ] || [ "$CLANG_URL" = "null" ]; then
        FALLBACK_MAJOR="$CLANG_MAJOR"
        [ -z "$FALLBACK_MAJOR" ] || [ "$FALLBACK_MAJOR" = "latest" ] && FALLBACK_MAJOR="23"
        CLANG_URL="https://github.com/nekoshirro/Alchemist-LLVM/releases/download/lto-20261105/Alchemist-LLVM-${FALLBACK_MAJOR}-20261105.tar.xz"
    fi

    ASSET_NAME=$(basename "$CLANG_URL")
    log "Resolved Alchemist-LLVM asset: $ASSET_NAME"
    rm -rf "$CLANG_DIR"
    mkdir -p "$CLANG_DIR"
    ARCHIVE_PATH="$ROOT_DIR/toolchain/$ASSET_NAME"
    curl -fSL --retry 3 --connect-timeout 30 "$CLANG_URL" -o "$ARCHIVE_PATH" || die "failed to download $ASSET_NAME"
    tar -xf "$ARCHIVE_PATH" -C "$CLANG_DIR" || die "failed to extract $ASSET_NAME"
    rm -f "$ARCHIVE_PATH"
fi

export PATH="$CLANG_DIR/bin:$PATH"
log "Compiler: $("$CLANG_DIR/bin/clang" --version | head -n1)"

sync_git_repo() {
    local target_dir="$1"
    local repo_url="$2"
    local branch="$3"
    if [ -d "$target_dir/.git" ]; then
        log "Reusing existing $(basename "$target_dir") ($branch)..."
        return 0
    fi
    log "Cloning $(basename "$target_dir") ($branch)..."
    mkdir -p "$(dirname "$target_dir")"
    git clone --depth 1 "$repo_url" -b "$branch" "$target_dir" 2>&1 | tee -a "$LOG_FILE" || die "clone $(basename "$target_dir") failed"
}

KERNEL_SRC="$ROOT_DIR/kernel/xiaomi/marble"
EXT_MODULES_ROOT="$ROOT_DIR/kernel/xiaomi/marble-modules"
BUILD_SRC="$ROOT_DIR/kernel/xiaomi/marble-build"

sync_git_repo "$KERNEL_SRC" "https://github.com/nekoshirro/platform_kernel_xiaomi_marble.git" "17-6.6"
sync_git_repo "$EXT_MODULES_ROOT" "https://github.com/nekoshirro/platform_kernel_xiaomi_marble-modules.git" "17-6.6-awdl"
sync_git_repo "$BUILD_SRC" "https://github.com/nekoshirro/platform_kernel_xiaomi_marble-build.git" "17-6.6-awdl"

KOUT="$ROOT_DIR/kout"
cd "$KERNEL_SRC"
mkdir -p "$KOUT"

kmake() {
    make -j"$(nproc --all)" \
        O="$KOUT" \
        ARCH=arm64 \
        CC=clang \
        LD=ld.lld \
        AR=llvm-ar \
        NM=llvm-nm \
        OBJCOPY=llvm-objcopy \
        OBJDUMP=llvm-objdump \
        STRIP=llvm-strip \
        LLVM=1 \
        LLVM_IAS=1 \
        KALLSYMS_EXTRA_PASS=1 \
        TARGET_PRODUCT=marble \
        "$@"
}

if [ "$MODE" = "base" ] || [ "$MODE" = "all" ]; then
    KERNEL_HEAD=$(git -C "$KERNEL_SRC" rev-parse HEAD)
    CACHED_HEAD=$(cat "$KOUT/.kernel_head" 2>/dev/null || true)

    if [ -f "$KOUT/Module.symvers" ] && \
       [ -f "$KOUT/net/wireless/cfg80211.ko" ] && \
       [ -f "$KOUT/net/mac80211/mac80211.ko" ] && \
       [ "$CACHED_HEAD" = "$KERNEL_HEAD" ]; then
        log "=== Reusing cached kout for kernel $KERNEL_HEAD ==="
        kmake modules_prepare 2>&1 | tee -a "$LOG_FILE" || die "modules_prepare failed"
    else
        log "=== Configuring kernel 6.6 (gki_defconfig + waipio_perf + extra) ==="
        ./scripts/kconfig/merge_config.sh -m -O "$KOUT" \
            arch/arm64/configs/gki_defconfig \
            arch/arm64/configs/vendor/waipio_perf.config \
            arch/arm64/configs/vendor/extra.config 2>&1 | tee -a "$LOG_FILE" || die "merge_config failed"
        ./scripts/config --file "$KOUT/.config" -d LOCALVERSION_AUTO -d CPU_FREQ_GOV_VORPAL

        kmake olddefconfig 2>&1 | tee -a "$LOG_FILE" || die "olddefconfig failed"

        log "=== Building Kernel Image & In-Tree Modules ==="
        kmake Image modules 2>&1 | tee -a "$LOG_FILE" || die "Image/modules build failed"
        [ -f "$KOUT/net/wireless/cfg80211.ko" ] || die "cfg80211.ko missing"
        [ -f "$KOUT/net/mac80211/mac80211.ko" ] || die "mac80211.ko missing"
        echo "$KERNEL_HEAD" > "$KOUT/.kernel_head"
        log "Verified cfg80211.ko and mac80211.ko built."
    fi
fi

if [ "$MODE" = "modules" ] || [ "$MODE" = "all" ]; then
    RPATH=$(python3 -c 'import os,sys; print(os.path.relpath(sys.argv[1], sys.argv[2]))' "$EXT_MODULES_ROOT" "$KERNEL_SRC")
    MOD_OUT_ROOT=$(python3 -c 'import os,sys; print(os.path.normpath(os.path.join(sys.argv[1], sys.argv[2])))' "$KOUT" "$RPATH")

    log "=== Building google/wonder ==="
    kmake -C "$KERNEL_SRC" M="$RPATH/google/wonder" 2>&1 | tee -a "$LOG_FILE" || die "google/wonder build failed"
    [ -f "$MOD_OUT_ROOT/google/wonder/wonder.ko" ] || die "wonder.ko missing"

    log "=== Building datarmnet-ext/mem (for rmnet_mem symbols) ==="
    kmake -C "$KERNEL_SRC" M="$RPATH/qcom/opensource/datarmnet-ext/mem" \
        2>&1 | tee -a "$LOG_FILE" || die "datarmnet-ext/mem build failed"
    [ -f "$MOD_OUT_ROOT/qcom/opensource/datarmnet-ext/mem/Module.symvers" ] || die "rmnet_mem Module.symvers missing"

    log "=== Building dataipa (for ipam symbols) ==="
    kmake -C "$KERNEL_SRC" M="$RPATH/qcom/opensource/dataipa/drivers/platform/msm" \
        KBUILD_EXTRA_SYMBOLS="$MOD_OUT_ROOT/qcom/opensource/datarmnet-ext/mem/Module.symvers" \
        2>&1 | tee -a "$LOG_FILE" || die "dataipa build failed"
    [ -f "$MOD_OUT_ROOT/qcom/opensource/dataipa/drivers/platform/msm/Module.symvers" ] || die "dataipa Module.symvers missing"

    log "=== Building wlan/platform (cnss2) ==="
    kmake -C "$KERNEL_SRC" M="$RPATH/qcom/opensource/wlan/platform" \
        WLAN_PLATFORM_ROOT="$EXT_MODULES_ROOT/qcom/opensource/wlan/platform" \
        CONFIG_CNSS2=m \
        CONFIG_CNSS_OUT_OF_TREE=y \
        CONFIG_CNSS2_QMI=y \
        CONFIG_CNSS_QMI_SVC=m \
        CONFIG_BUS_AUTO_SUSPEND=y \
        CONFIG_CNSS2_SSR_DRIVER_DUMP=y \
        CONFIG_CNSS2_SMMU_DB_SUPPORT=y \
        CONFIG_CNSS_PLAT_IPC_QMI_SVC=m \
        CONFIG_WCNSS_MEM_PRE_ALLOC=m \
        CONFIG_CNSS_GENL=m \
        CONFIG_CNSS_UTILS=m \
        CONFIG_EXCLUDE_ICNSS=y \
        2>&1 | tee -a "$LOG_FILE" || die "wlan/platform build failed"
    [ -f "$MOD_OUT_ROOT/qcom/opensource/wlan/platform/cnss2/cnss2.ko" ] || die "cnss2.ko missing"
    [ -f "$MOD_OUT_ROOT/qcom/opensource/wlan/platform/Module.symvers" ] || die "wlan/platform Module.symvers missing"

    log "=== Building wlan/qcacld-3.0 (.qca6490) ==="
    kmake -C "$KERNEL_SRC" M="$RPATH/qcom/opensource/wlan/qcacld-3.0/.qca6490" \
        WLAN_ROOT="$EXT_MODULES_ROOT/qcom/opensource/wlan/qcacld-3.0" \
        WLAN_COMMON_INC="$EXT_MODULES_ROOT/qcom/opensource/wlan/qca-wifi-host-cmn" \
        WLAN_FW_API="$EXT_MODULES_ROOT/qcom/opensource/wlan/fw-api" \
        WLAN_PLATFORM_INC="$EXT_MODULES_ROOT/qcom/opensource/wlan/platform/inc" \
        WLAN_PROFILE=qca6490 \
        CONFIG_QCA_CLD_WLAN_PROFILE=waipio_gki_qca6490 \
        DYNAMIC_SINGLE_CHIP=qca6490 \
        MODNAME=qca_cld3_qca6490 \
        DEVNAME=qca6490 \
        CONFIG_QCA_CLD_WLAN=m \
        CONFIG_QCA_WIFI_ISOC=0 \
        CONFIG_QCA_WIFI_2_0=1 \
        KCFLAGS="-Wno-error=missing-prototypes" \
        KBUILD_EXTRA_SYMBOLS="$MOD_OUT_ROOT/qcom/opensource/dataipa/drivers/platform/msm/Module.symvers $MOD_OUT_ROOT/qcom/opensource/wlan/platform/Module.symvers $MOD_OUT_ROOT/google/wonder/Module.symvers" \
        2>&1 | tee -a "$LOG_FILE" || die "qcacld-3.0 qca6490 build failed"
    [ -f "$MOD_OUT_ROOT/qcom/opensource/wlan/qcacld-3.0/.qca6490/qca_cld3_qca6490.ko" ] || die "qca_cld3_qca6490.ko missing"

    OUT_MODS="$ROOT_DIR/awdl-modules-out"
    rm -rf "$OUT_MODS"
    mkdir -p "$OUT_MODS"
    cp -v \
        "$KOUT/net/wireless/cfg80211.ko" \
        "$KOUT/net/mac80211/mac80211.ko" \
        "$MOD_OUT_ROOT/google/wonder/wonder.ko" \
        "$MOD_OUT_ROOT/qcom/opensource/wlan/platform/cnss2/cnss2.ko" \
        "$MOD_OUT_ROOT/qcom/opensource/wlan/platform/cnss_genl/cnss_nl.ko" \
        "$MOD_OUT_ROOT/qcom/opensource/wlan/platform/cnss_prealloc/cnss_prealloc.ko" \
        "$MOD_OUT_ROOT/qcom/opensource/wlan/platform/cnss_utils/cnss_utils.ko" \
        "$MOD_OUT_ROOT/qcom/opensource/wlan/qcacld-3.0/.qca6490/qca_cld3_qca6490.ko" \
        "$OUT_MODS/" 2>&1 | tee -a "$LOG_FILE"

    log "=== AWDL Milestone 1 Compile-Test SUCCEEDED ==="
fi
