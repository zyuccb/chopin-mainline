#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

SRC_COMMIT="0647a49c9557faa92b90c4ae188587787226be9e"
KSU_TAG="v3.3.2"
KSU_COMMIT="fdd2012b811825045f757d6dc502707558f140f7"
TOOLCHAIN_COMMIT="b62936c20dfd8fabd680b8879e2aa0a3cc1b024a"
SRC_URL="https://github.com/ChopinKernels/android_kernel_chopin_android_T/archive/${SRC_COMMIT}.tar.gz"
TOOLCHAIN_URL="https://gitlab.com/LeCmnGend/proton-clang/-/archive/${TOOLCHAIN_COMMIT}/proton-clang-${TOOLCHAIN_COMMIT}.tar.gz"

die() { echo "ERROR: $*" >&2; exit 1; }
log() { printf '\n== %s ==\n' "$*"; }
fetch() {
    local url="$1" out="$2"
    echo "Downloading: $url"
    curl -fL --retry 5 --retry-delay 5 --connect-timeout 30 -o "$out" "$url"
}

log "Clean Chopin source"
fetch "$SRC_URL" "$ROOT/chopin-src.tar.gz"
tar -xzf "$ROOT/chopin-src.tar.gz" -C "$ROOT"
src_dir="$(find "$ROOT" -maxdepth 1 -type d -name 'android_kernel_chopin_android_T-*' | head -n1)"
[ -n "$src_dir" ] || die "source directory not found"
mv "$src_dir" "$ROOT/kernel"
[ -f "$ROOT/kernel/Makefile" ] || die "kernel/Makefile missing"

log "Official KernelSU ${KSU_TAG}"
rm -rf "$ROOT/KernelSU"
GIT_TERMINAL_PROMPT=0 git clone --branch "$KSU_TAG" --single-branch \
    https://github.com/tiann/KernelSU.git "$ROOT/KernelSU"
ksu_dir="$ROOT/KernelSU"
[ -d "$ksu_dir/kernel" ] || die "KernelSU kernel directory missing"
[ "$(git -C "$ksu_dir" rev-parse HEAD)" = "$KSU_COMMIT" ] || die "KernelSU commit mismatch"

log "Pinned proton-clang"
fetch "$TOOLCHAIN_URL" "$ROOT/proton-clang.tar.gz"
TC_STAGE="$ROOT/toolchain-src"
rm -rf "$TC_STAGE"
mkdir -p "$TC_STAGE"
tar -xzf "$ROOT/proton-clang.tar.gz" -C "$TC_STAGE"
tc_clang="$(find "$TC_STAGE" -maxdepth 5 -path '*/bin/clang' | head -n1)"
if [ -z "$tc_clang" ]; then
    echo "Toolchain archive top-level entries:"
    ls -la "$TC_STAGE"
    die "toolchain bin/clang not found"
fi
tc_dir="$(dirname "$(dirname "$tc_clang")")"
mv "$tc_dir" "$ROOT/toolchain"
[ -x "$ROOT/toolchain/bin/clang" ] || die "toolchain/bin/clang missing"

log "Integrate KernelSU into drivers/kernelsu (official symlink layout)"
rm -rf "$ROOT/kernel/drivers/kernelsu"
ln -s "$ksu_dir/kernel" "$ROOT/kernel/drivers/kernelsu"
[ -e "$ROOT/kernel/drivers/kernelsu/include/uapi/app_profile.h" ] || die "KernelSU uapi headers are not resolvable"

python3 - <<'PY'
from pathlib import Path

root = Path("kernel")

kconfig = root / "drivers/Kconfig"
text = kconfig.read_text()
if 'drivers/kernelsu/Kconfig' not in text:
    idx = text.rfind("endmenu")
    if idx < 0:
        raise SystemExit("drivers/Kconfig: endmenu not found")
    text = text[:idx] + 'source "drivers/kernelsu/Kconfig"\n' + text[idx:]
    kconfig.write_text(text)

makefile = root / "drivers/Makefile"
text = makefile.read_text()
if "kernelsu/" not in text:
    if text and not text.endswith("\n"):
        text += "\n"
    text += "obj-$(CONFIG_KSU) += kernelsu/\n"
    makefile.write_text(text)

# Clean Chopin's hxchipset Kconfig has malformed leading '+' characters.
hx = root / "drivers/input/touchscreen/hxchipset/Kconfig"
text = hx.read_text()
if any(line.startswith("+") for line in text.splitlines()):
    hx.write_text("\n".join(line[1:] if line.startswith("+") else line
                           for line in text.splitlines()) + "\n")
PY

grep -qF 'source "drivers/kernelsu/Kconfig"' "$ROOT/kernel/drivers/Kconfig" || die "drivers/Kconfig wiring failed"
grep -qF 'obj-$(CONFIG_KSU) += kernelsu/' "$ROOT/kernel/drivers/Makefile" || die "drivers/Makefile wiring failed"

cat > "$ROOT/ksu.config" <<'EOF'
CONFIG_KSU=y
CONFIG_KPROBES=y
CONFIG_KPROBE_EVENTS=y
EOF

TOOLCHAIN="$ROOT/toolchain"
export ARCH=arm64 SUBARCH=arm64 LC_ALL=C
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$TOOLCHAIN/bin"
export KBUILD_BUILD_USER="zyuccb"
export KBUILD_BUILD_HOST="chopin-stock-ksu"

MAKE_ARGS=(
    O=out ARCH=arm64
    CC="$TOOLCHAIN/bin/clang"
    CLANG_TRIPLE=aarch64-linux-gnu-
    CROSS_COMPILE="$TOOLCHAIN/bin/aarch64-linux-gnu-"
    CROSS_COMPILE_ARM32="$TOOLCHAIN/bin/arm-linux-gnueabi-"
    LD="$TOOLCHAIN/bin/ld.lld"
    STRIP="$TOOLCHAIN/bin/llvm-strip"
    AS="$TOOLCHAIN/bin/llvm-as"
    AR="$TOOLCHAIN/bin/llvm-ar"
    NM="$TOOLCHAIN/bin/llvm-nm"
    OBJCOPY="$TOOLCHAIN/bin/llvm-objcopy"
    OBJDUMP="$TOOLCHAIN/bin/llvm-objdump"
    HOSTCC=gcc HOSTCXX=g++
)

cd "$ROOT/kernel"
log "Configure"
make "${MAKE_ARGS[@]}" chopin_user_defconfig
bash scripts/kconfig/merge_config.sh -m -O out out/.config "$ROOT/ksu.config"
make "${MAKE_ARGS[@]}" olddefconfig

for sym in KSU KPROBES EXT4_FS; do
    grep -qx "CONFIG_${sym}=y" out/.config || die "CONFIG_${sym}=y was not enabled"
done

log "Build Image.gz"
make "${MAKE_ARGS[@]}" -j"$(nproc --all)" CONFIG_NO_ERROR_ON_MISMATCH=y Image.gz

[ -f out/arch/arm64/boot/Image.gz ] || die "Image.gz was not produced"

log "Collect artifacts"
mkdir -p "$ROOT/artifact"
cp out/arch/arm64/boot/Image.gz "$ROOT/artifact/Image.gz"
cp out/.config "$ROOT/artifact/config"
"$TOOLCHAIN/bin/clang" --version > "$ROOT/artifact/toolchain.txt"
{
    echo "KernelSU=${KSU_TAG}"
    echo "KernelSU_commit=$(git -C "$ksu_dir" rev-parse HEAD)"
    KSU_COMMITS="$(git -C "$ksu_dir" rev-list --count HEAD)"
    echo "KernelSU_commits=${KSU_COMMITS}"
    echo "KernelSU_expected_version=$((30000 + KSU_COMMITS + 200))"
    echo "Chopin_source=${SRC_COMMIT}"
    echo "Toolchain=${TOOLCHAIN_COMMIT}"
    echo "Build_UTC=$(date -u +%FT%TZ)"
    echo "Kernel_release=$(make -s "${MAKE_ARGS[@]}" kernelrelease 2>/dev/null || true)"
} > "$ROOT/artifact/BUILD_INFO.txt"
( cd "$ROOT/artifact" && sha256sum Image.gz config BUILD_INFO.txt toolchain.txt > SHA256SUMS )

ls -lh "$ROOT/artifact"
cat "$ROOT/artifact/BUILD_INFO.txt"
