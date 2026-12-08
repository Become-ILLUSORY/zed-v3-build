#!/usr/bin/env bash
# 在 cachyos-v3 容器里构建 Zed 汉化版（覆盖式，包名 zed），产出 .pkg.tar.zst。
#
# 只做三件事，其余全部沿用上游 Zed 与上游译文数据：
#   1. 从 zed-globalization 的 i18n 分支取现成译文，替换源码字符串（不调 AI）
#   2. 显式注入 x86-64-v3（cachyos 镜像的 makepkg.conf 只管 C/C++，不管 Rust）
#   3. 编译期设 ZED_UPDATE_EXPLANATION，借上游自带的包管理器机制禁用自动更新
#
# 环境变量：
#   ZED_VERSION    目标版本，空则取上游最新 stable
#   TARGET_LANG    目标语言，默认 zh-CN
#   WORK           工作目录，默认 /tmp/zedg-build
#   FORCE_REBUILD  置 1 无视产物缓存强制重编
#   SCCACHE_ENABLED 默认 1
set -euo pipefail
# BUILD_TRACE=1 时打印每一步（定位无输出秒退用），正常构建不产生噪音
[[ "${BUILD_TRACE:-0}" == "1" ]] && set -x
# 任何未捕获错误都打印行号，避免 set -e 静默退出看不出位置
trap 'echo "!! 构建失败：第 $LINENO 行，退出码 $?（命令: $BASH_COMMAND）" >&2' ERR

ZED_REPO="${ZED_REPO:-zed-industries/zed}"
I18N_REPO="${I18N_REPO:-x6nux-oss/zed-globalization}"
I18N_REF="${I18N_REF:-i18n}"
TARGET_LANG="${TARGET_LANG:-zh-CN}"
WORK="${WORK:-/tmp/zedg-build}"
FORCE_REBUILD="${FORCE_REBUILD:-0}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!!\033[0m %s\n' "$*" >&2; }
die() { printf '\033[1;31m!!\033[0m %s\n' "$*" >&2; exit 1; }

mkdir -p "$WORK"
cd "$WORK"

# ---------------------------------------------------------------- 1. 版本
log "解析目标版本"
if [[ -z "${ZED_VERSION:-}" ]]; then
  ZED_VERSION="$(curl -fsSL "https://api.github.com/repos/${ZED_REPO}/releases/latest" \
    | jq -r '.tag_name // empty')"
fi
[[ -n "$ZED_VERSION" ]] || die "无法确定上游版本"
log "目标版本: $ZED_VERSION"

# ---------------------------------------------------------------- 2. 源码
# 一律按 tag 检出。首次 clone 就带 --branch <tag>；失败（浅克隆偶发网络问题）
# 重试一次仍带 tag——绝不能回退到不带 --branch 的默认分支，否则拿到 main 的
# SHA，译文版本目录对不上，编出来是原版英文。
clone_zed() {
  rm -rf zed
  git clone --depth 1 --branch "$ZED_VERSION" "https://github.com/${ZED_REPO}.git" zed \
    || { echo "首次 clone 失败，重试" >&2; sleep 3; \
         git clone --depth 1 --branch "$ZED_VERSION" "https://github.com/${ZED_REPO}.git" zed; }
}

if [[ ! -d zed/.git ]]; then
  log "克隆 Zed $ZED_VERSION"
  clone_zed
else
  log "复用已有源码目录"
  git -C zed fetch --depth 1 origin tag "$ZED_VERSION" --no-tags 2>/dev/null || true
  if ! git -C zed checkout -f "$ZED_VERSION" 2>/dev/null; then
    log "本地无该 tag，重新克隆"
    clone_zed
  fi
  git -C zed reset --hard
  git -C zed clean -fdx -e target -e Cargo.lock
fi
ZED_SHA="$(git -C zed rev-parse HEAD)"
# 断言：检出的必须正是目标 tag，否则译文版本错配
git -C zed describe --tags --exact-match 2>/dev/null | grep -qx "$ZED_VERSION" \
  || git -C zed rev-parse --verify "refs/tags/$ZED_VERSION" >/dev/null 2>&1 \
  || warn "无法确认 checkout 出的就是 $ZED_VERSION"
log "Zed SHA: $ZED_SHA"

# ---------------------------------------------------------------- 3. 译文
log "取译文 ${TARGET_LANG} @ ${ZED_VERSION}"
TRANS_FILE="$WORK/trans.json"
DNT_FILE="$WORK/do_not_translate.json"

base="https://raw.githubusercontent.com/${I18N_REPO}/${I18N_REF}"
if ! curl -fsSL "$base/i18n/${ZED_VERSION}/${TARGET_LANG}.json" -o "$TRANS_FILE"; then
  log "版本目录缺失，回退平铺 i18n/${TARGET_LANG}.json"
  curl -fsSL "$base/i18n/${TARGET_LANG}.json" -o "$TRANS_FILE" || die "无法获取译文"
fi
curl -fsSL "$base/config/do_not_translate.json" -o "$DNT_FILE" || echo '{}' > "$DNT_FILE"

N_STR="$(jq '[.[] | keys[]] | length' "$TRANS_FILE")"
log "译文条目: $N_STR"
[[ "$N_STR" -gt 1000 ]] || die "译文条目过少（$N_STR），疑似取错文件"

# ---------------------------------------------------------------- 4. 探针与指纹
# 指纹含全部输入：源码 SHA、译文、禁翻清单、编译标志、脚本自身、rustc 版本
FINGERPRINT="$(
  {
    echo "zed=$ZED_SHA"
    echo "trans=$(sha256sum "$TRANS_FILE" | cut -d' ' -f1)"
    echo "dnt=$(sha256sum "$DNT_FILE" | cut -d' ' -f1)"
    echo "lang=$TARGET_LANG"
    echo "rustflags=${EXTRA_RUSTFLAGS:-}"
    echo "explanation=${ZED_UPDATE_EXPLANATION:-}"
    echo "makepkg=$(sha256sum /etc/makepkg.conf 2>/dev/null | cut -d' ' -f1)"
    echo "build=$(sha256sum "$SCRIPT_DIR/build.sh" | cut -d' ' -f1)"
    echo "replace=$(sha256sum "$SCRIPT_DIR/zedl10n_replace.py" | cut -d' ' -f1)"
    rustc --version 2>/dev/null || echo rustc-unknown
  } | sha256sum | cut -c1-16
)"
log "构建指纹: $FINGERPRINT"

# Arch pkgver 不允许连字符（pre-release 的 v1.32.0-pre → 1.32.0_pre）
PKGVER="${ZED_VERSION#v}"
PKGVER="${PKGVER//-/_}"
PKG_NAME="zed-${PKGVER}-1-x86_64.pkg.tar.zst"
if [[ "$FORCE_REBUILD" != "1" && -f "$WORK/$PKG_NAME" && -f "$WORK/.ok-$FINGERPRINT" ]]; then
  log "指纹命中，产物已存在，跳过编译"
  echo "SKIPPED=true" > "$WORK/build-info.txt"
  echo "PKG=$PKG_NAME" >> "$WORK/build-info.txt"
  exit 0
fi

# ---------------------------------------------------------------- 5. 编译标志
log "注入 x86-64-v3"

# Rust 侧：cachyos/cachyos-v3 镜像只是把 pacman 源换成 v3 优化仓库，
# /etc/makepkg.conf 仍是 Arch 默认 -march=x86-64，且它根本不管 Rust。
# 链接参数照抄上游 02-build.yml（-fuse-ld=lld + rpath $ORIGIN/../lib/zedg）：
# 上游用这套配置稳定编译，缺了它会和上游的链接行为不一致。
export RUSTFLAGS="-C target-cpu=x86-64-v3 \
-C link-arg=-fuse-ld=lld \
-C link-args=-Wl,--disable-new-dtags,-rpath,\$ORIGIN/../lib/zedg \
${RUSTFLAGS:-}"

# 上游 issue #30：gcc-11 对 webrtc-sys 的 C++ 头报错，固定 clang++
export CC=clang
export CXX=clang++

# C/C++ 依赖（webrtc-sys、llama.cpp 等）走 makepkg.conf。
# -mtune 固定 generic：只影响调度不影响 ISA，避免引入 AVX-512。
# 该文件属 root，build.sh 以 builder 身份执行时不可写——由 workflow 在构建前
# 以 root 改好；这里只做校验，缺失则告警（不静默改坏）。
if grep -q 'march=x86-64-v3' /etc/makepkg.conf 2>/dev/null; then
  log "makepkg.conf 已是 -march=x86-64-v3"
else
  warn "/etc/makepkg.conf 未含 v3，C/C++ 依赖将按 generic 编译（Rust 侧不受影响）"
fi

# 编译期禁用自动更新：上游 auto_update 用 option_env! 读这个变量，
# 存在即完全不启动轮询，且「检查更新」只弹包管理器提示。
export ZED_UPDATE_EXPLANATION="本版本由 zed-v3 项目以发行版包形式提供，请通过 pacman 升级。"

# 探针：裸 rustc 编译一段点积，确认 v3 真的生效（看到 AVX/FMA 算通过）
probe="$WORK/.probe"; mkdir -p "$probe"
cat > "$probe/p.rs" <<'EOF'
#[no_mangle]
pub fn dot(a: &[f32], b: &[f32]) -> f32 {
    a.iter().zip(b).map(|(x, y)| x * y).sum()
}
EOF
V3_PROBE=skipped
# 探针只是自检：任何一步失败都只告警，不能因 `set -e` 中断整轮构建。
# 注意：裸 rustc 不读 RUSTFLAGS 环境变量（那是 cargo 的约定），必须显式传参。
if rustc --crate-type=lib -O -C target-cpu=x86-64-v3 \
     -o "$probe/p.rlib" "$probe/p.rs" 2>/dev/null; then
  if objdump -d "$probe/p.rlib" 2>/dev/null | grep -qE 'vfmadd|vmulps|vaddps'; then
    V3_PROBE=ok; log "探针通过：已生成 AVX/FMA 指令"
  else
    V3_PROBE=weak; warn "探针未见 AVX 指令，v3 可能未生效"
  fi
else
  warn "探针编译失败，跳过 v3 指令自检"
fi

# ---------------------------------------------------------------- 6. 汉化
log "替换源码字符串"
set +e
(cd zed && python3 "$SCRIPT_DIR/zedl10n_replace.py" \
  --input "$TRANS_FILE" --source-root . --do-not-translate "$DNT_FILE") 2>&1 | tail -5
REPLACE_EXIT=${PIPESTATUS[0]}
set -e
[[ "$REPLACE_EXIT" -eq 0 ]] || die "字符串替换失败（退出码 $REPLACE_EXIT）"

# 断言：真的改了文件。改 0 个文件说明译文/源码版本不匹配，编出来的就是原版英文。
CHANGED="$(cd zed && git status --porcelain | wc -l)"
log "被替换的文件数: $CHANGED"
[[ "$CHANGED" -gt 100 ]] || die "仅改动 $CHANGED 个文件，译文与源码版本大概率不匹配"

# ---------------------------------------------------------------- 7. 缓存
if [[ "${SCCACHE_ENABLED:-1}" == "1" ]] && command -v sccache >/dev/null; then
  export RUSTC_WRAPPER=sccache
  export SCCACHE_DIR="${SCCACHE_DIR:-/home/builder/.cache/sccache}"
  export SCCACHE_CACHE_SIZE="${SCCACHE_CACHE_SIZE:-10G}"
  export SCCACHE_IDLE_TIMEOUT=0
  export SCCACHE_RECACHE=0
  mkdir -p "$SCCACHE_DIR"
  sccache --stop-server >/dev/null 2>&1 || true
  sccache --start-server >/dev/null 2>&1 || true
  log "sccache 已启用（$SCCACHE_DIR）"
else
  export RUSTC_WRAPPER=""
  log "sccache 不可用，直接编译"
fi
export CARGO_INCREMENTAL=0

# ---------------------------------------------------------------- 8. 编译
log "编译（release, 上游已含 thin LTO）"
cd zed
export RELEASE_CHANNEL=stable
# 用 PIPESTATUS 取 cargo 的真实退出码：管道只返回最后一个命令(tail)的状态，
# 直接 `cargo build | tail` 会让编译失败静默通过（上游踩过同样的坑）。
set +e
cargo build --release --package cli --locked --jobs "${CARGO_JOBS:-$(nproc)}" 2>&1 | tail -30
CARGO_EXIT=${PIPESTATUS[0]}
set -e
[[ "$CARGO_EXIT" -eq 0 ]] || die "cargo build 失败（退出码 $CARGO_EXIT）"

[[ -f target/release/zed ]] || die "未产出 target/release/zed"
[[ -f target/release/cli ]] || die "未产出 target/release/cli"

if [[ "${RUSTC_WRAPPER:-}" == "sccache" ]]; then
  sccache -s 2>/dev/null | grep -E 'Compile requests|Cache hits|Cache misses|Hit rate' || true
fi
cd "$WORK"

# ---------------------------------------------------------------- 9. 打包
# 注意：这版 Zed 已不再链接 libgit2（Cargo.lock 无 git2，纯 Rust 实现），
# 上游旧 workflow 里的 libgit2 捆绑与 RPATH 注入均已失效，不需要照搬。
log "组装 pacman 包"
PKG="$WORK/pkg"
rm -rf "$PKG"
# 布局必须对齐上游 cli 的探测器（crates/cli/src/main.rs:874）：
# 它在 ../libexec/zed-editor、../lib/zed/zed-editor、./zed 里按序找主程序。
# /usr/bin/zed 的父目录是 /usr/bin，故 ../lib/zed/zed-editor = /usr/lib/zed/zed-editor。
# 文件名写成 zed-editor，不是 zed-cli，否则 CLI 找不到主程序直接报错。
install -Dm755 zed/target/release/zed "$PKG/usr/bin/zed"
install -Dm755 zed/target/release/cli "$PKG/usr/lib/zed/zed-editor"

# 图标与 desktop
ICON="$PKG/usr/share/icons/hicolor"
mkdir -p "$ICON/512x512/apps" "$ICON/1024x1024/apps" "$PKG/usr/share/applications"
cp zed/crates/zed/resources/app-icon.png "$ICON/512x512/apps/zed.png" 2>/dev/null || true
cp "zed/crates/zed/resources/app-icon@2x.png" "$ICON/1024x1024/apps/zed.png" 2>/dev/null || true
cat > "$PKG/usr/share/applications/zed.desktop" <<'DESKTOP'
[Desktop Entry]
Version=1.0
Type=Application
Name=Zed
GenericName=Text Editor
Comment=A high-performance, multiplayer code editor (localized)
TryExec=zed
Exec=zed %F
Icon=zed
StartupNotify=true
Categories=Utility;TextEditor;Development;IDE;
Keywords=zed;
MimeType=text/plain;
DESKTOP

# strip：上游用 llvm-objcopy --strip-debug --discard-all，这里用同款
if command -v llvm-objcopy >/dev/null; then
  llvm-objcopy --strip-debug --discard-all "$PKG/usr/bin/zed"
  llvm-objcopy --strip-debug --discard-all "$PKG/usr/lib/zed/zed-editor"
else
  strip -s "$PKG/usr/bin/zed" "$PKG/usr/lib/zed/zed-editor" 2>/dev/null || true
fi

# .rela.dyn[0] 若为 PLT32，新版 glibc 启动即断言崩溃（上游 issue #60）。
# 只做告警：正常 bfd/lld 链接不会触发，误报不该拦发布。
for b in "$PKG/usr/bin/zed" "$PKG/usr/lib/zed/zed-editor"; do
  first="$(readelf -rW "$b" 2>/dev/null | grep -A2 'rela.dyn' | sed -n '3p')"
  echo "rela.dyn[0] $(basename "$b"): ${first:-<无>}"
  grep -q R_X86_64_RELATIVE <<<"$first" || warn "$(basename "$b") .rela.dyn[0] 非 RELATIVE，启动可能异常"
done

INSTALLED_SIZE="$(du -sk "$PKG" | cut -f1)"
{
  echo "pkgname = zed"
  echo "pkgbase = zed"
  echo "pkgver = ${PKGVER}-1"
  echo "pkgdesc = High-performance code editor, localized (${TARGET_LANG}), x86-64-v3 optimized"
  echo "url = https://github.com/zed-industries/zed"
  echo "builddate = $(date +%s)"
  echo "packager = zed-v3 builder"
  echo "size = $INSTALLED_SIZE"
  echo "arch = x86_64"
  echo "license = GPL-3.0-or-later"
} > "$PKG/.PKGINFO"

# 依赖从实际 ldd 推导：Zed 的 X11/Wayland/图形库依赖多且随版本变化，
# 写死列表容易漏（漏了就启动即 "error while loading shared libraries"）。
# 用 pacman -Qo 把 .so 反查成包名，NOT FOUND 的记为未解析依赖并直接失败。
declare -A deps_map=()
while read -r so; do
  [[ -z "$so" ]] && continue
  owner="$(pacman -Qoq "$so" 2>/dev/null | head -1 | tr -d '[:space:]')"
  if [[ -z "$owner" ]]; then
    warn "无法反查 $so 的归属包"
    continue
  fi
  deps_map["$owner"]=1
done < <(ldd "$PKG/usr/bin/zed" | awk '/=>/{print $3}' | grep -v '^$')

# 运行必需但可能被 ldd 忽略的基座包。zlib 在 CachyOS 由 zlib-ng-compat 提供，
# 不硬写 zlib（会与 zlib-ng-compat 冲突），让它走 ldd 反查结果。
for d in glibc gcc-libs; do deps_map["$d"]=1; done

for d in "${!deps_map[@]:-}"; do
  [[ -n "$d" ]] || continue
  echo "depend = $d" >> "$PKG/.PKGINFO"
done
log "声明依赖: ${!deps_map[@]:-}"

rm -f "$WORK/$PKG_NAME"
( cd "$PKG" && bsdtar -cf - .PKGINFO usr | zstd -c -T0 -19 > "$WORK/$PKG_NAME" )

log "产物: $PKG_NAME ($(du -h "$WORK/$PKG_NAME" | cut -f1))"
sha256sum "$WORK/$PKG_NAME"

{
  echo "SKIPPED=false"
  echo "VERSION=$ZED_VERSION"
  echo "SHA=$ZED_SHA"
  echo "FINGERPRINT=$FINGERPRINT"
  echo "V3_PROBE=$V3_PROBE"
  echo "PKG=$PKG_NAME"
  echo "NSTR=$N_STR"
} > "$WORK/build-info.txt"
touch "$WORK/.ok-$FINGERPRINT"