#!/usr/bin/env bash
# 构建汉化版 Zed（x86-64-v3），产出 .pkg.tar.zst。
#
# 编译与打包流程完全照官方文档与 script/bundle-linux：
#   - 编译参数不用 RUSTFLAGS 环境变量（会覆盖 .cargo/config.toml，见
#     script/bundle-linux:59 与 rust-lang/cargo#5376），改用 --config 注入
#   - 主程序 crates/zed → lib/zed/zed-editor
#   - CLI crates/cli → bin/zed
#   - 自动更新用 ZED_UPDATE_EXPLANATION 禁用（官方文档 linux.md:73 推荐做法）
# 唯一偏离官方之处：加 -C target-cpu=x86-64-v3。
#
# 环境变量：
#   ZED_VERSION        目标版本，空则取上游最新 stable
#   TARGET_LANG        目标语言，默认 zh-CN
#   WORK               工作目录，默认 /tmp/zedg-build
#   FORCE_REBUILD      置 1 无视产物缓存强制重编
#   SCCACHE_ENABLED    默认 1
set -euo pipefail
[[ "${BUILD_TRACE:-0}" == "1" ]] && set -x
trap 'rc=$?; echo "!! 构建失败：第 $LINENO 行，退出码 $rc（命令: $BASH_COMMAND）" >&2' ERR

ZED_REPO="${ZED_REPO:-zed-industries/zed}"
I18N_REPO="${I18N_REPO:-x6nux-oss/zed-globalization}"
I18N_REF="${I18N_REF:-i18n}"
TARGET_LANG="${TARGET_LANG:-zh-CN}"
WORK="${WORK:-/tmp/zedg-build}"
# 源码目录：workflow 已经 clone 好并 checkout 到指定 tag。若未提供，
# 则自己 clone 到 $WORK/zed。
ZED_SRC="${ZED_SRC:-$(dirname "$WORK")/zed}"
FORCE_REBUILD="${FORCE_REBUILD:-0}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!!\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m!!\033[0m %s\n' "$*" >&2; exit 1; }

mkdir -p "$WORK"; cd "$WORK"

# ---------------------------------------------------------------- 1. 版本
log "解析目标版本"
if [[ -z "${ZED_VERSION:-}" ]]; then
  ZED_VERSION="$(curl -fsSL "https://api.github.com/repos/${ZED_REPO}/releases/latest" \
    | jq -r '.tag_name // empty')"
fi
[[ -n "$ZED_VERSION" ]] || die "无法确定上游版本"
log "目标版本: $ZED_VERSION"

PKGVER="${ZED_VERSION#v}"; PKGVER="${PKGVER//-/_}"
PKG_NAME="zed-${PKGVER}-1-x86_64.pkg.tar.zst"

# ---------------------------------------------------------------- 2. 源码
# workflow 会先把仓库 clone 并 checkout 到目标 tag（$ZED_SRC）。
# 若不存在则回退到自己 clone——同样必须带 tag，否则 SHA 与译文版本错配。
if [[ -d "$ZED_SRC/.git" ]]; then
  log "使用已就绪的源码目录: $ZED_SRC"
  ACTUAL_TAG="$(git -C "$ZED_SRC" describe --tags --exact-match 2>/dev/null || true)"
  if [[ -n "$ACTUAL_TAG" ]]; then
    log "源码 tag: $ACTUAL_TAG"
    [[ "$ACTUAL_TAG" == "$ZED_VERSION" ]] || warn "源码 tag $ACTUAL_TAG 与目标 $ZED_VERSION 不同"
  fi
else
  log "克隆 Zed $ZED_VERSION 到 $ZED_SRC"
  rm -rf "$ZED_SRC"
  git clone --depth 1 --branch "$ZED_VERSION" "https://github.com/${ZED_REPO}.git" "$ZED_SRC" \
    || { warn "首次 clone 失败，重试"; sleep 3; \
         git clone --depth 1 --branch "$ZED_VERSION" "https://github.com/${ZED_REPO}.git" "$ZED_SRC"; }
fi
ZED_SHA="$(git -C "$ZED_SRC" rev-parse HEAD)"
log "Zed SHA: $ZED_SHA"

# ---------------------------------------------------------------- 3. 译文
log "取译文 ${TARGET_LANG} @ ${ZED_VERSION}"
TRANS_FILE="$WORK/trans.json"; DNT_FILE="$WORK/do_not_translate.json"
base="https://raw.githubusercontent.com/${I18N_REPO}/${I18N_REF}"
if ! curl -fsSL "$base/i18n/${ZED_VERSION}/${TARGET_LANG}.json" -o "$TRANS_FILE"; then
  log "版本目录缺失，回退平铺 i18n/${TARGET_LANG}.json"
  curl -fsSL "$base/i18n/${TARGET_LANG}.json" -o "$TRANS_FILE" || die "无法获取译文"
fi
curl -fsSL "$base/config/do_not_translate.json" -o "$DNT_FILE" || echo '{}' > "$DNT_FILE"
N_STR="$(jq '[.[] | keys[]] | length' "$TRANS_FILE")"
log "译文条目: $N_STR"
[[ "$N_STR" -gt 1000 ]] || die "译文条目过少（$N_STR），疑似取错文件"

# ---------------------------------------------------------------- 4. 指纹
FINGERPRINT="$(
  {
    echo "zed=$ZED_SHA"
    echo "trans=$(sha256sum "$TRANS_FILE" | cut -d' ' -f1)"
    echo "dnt=$(sha256sum "$DNT_FILE" | cut -d' ' -f1)"
    echo "lang=$TARGET_LANG"
    echo "build=$(sha256sum "$SCRIPT_DIR/build.sh" | cut -d' ' -f1)"
    echo "replace=$(sha256sum "$SCRIPT_DIR/zedl10n_replace.py" | cut -d' ' -f1)"
    rustc --version 2>/dev/null || echo rustc-unknown
  } | sha256sum | cut -c1-16
)"
log "构建指纹: $FINGERPRINT"

if [[ "$FORCE_REBUILD" != "1" && -f "$WORK/$PKG_NAME" && -f "$WORK/.ok-$FINGERPRINT" ]]; then
  log "指纹命中，产物已存在，跳过编译"
  { echo "SKIPPED=true"; echo "PKG=$PKG_NAME"; } > "$WORK/build-info.txt"
  exit 0
fi

# ---------------------------------------------------------------- 5. v3 标志
# 官方禁止用 RUSTFLAGS 环境变量（script/bundle-linux:59）：它会整体覆盖
# .cargo/config.toml，丢掉 symbol-mangling-version=v0 与 tokio_unstable。
# 正确做法是把 v3 追加进 cargo 读到的 [target.'cfg(all())'] rustflags。
#
# 同时用官方的 .cargo/bundle-config.toml：它把 zed 主 crate 设为
# codegen-units=1（Cargo.toml 默认是 16），换来 3–8% 运行时性能，代价是
# 主 crate 编译更慢。目标是性能，值得。
log "注入 x86-64-v3 与官方 bundle profile"
if [[ -f "$ZED_SRC/.cargo/bundle-config.toml" ]]; then
  # 官方 bundle-config 的 [target.'cfg(all())'] 段存在则追加，否则补一段
  python3 - "$ZED_SRC/.cargo/bundle-config.toml" <<'PYEOF'
import re, sys
p = sys.argv[1]
s = open(p, encoding="utf-8").read()
if "target-cpu=x86-64-v3" in s:
    print("bundle-config 已含 v3"); raise SystemExit
if "[target.'cfg(all())']" in s:
    pat = re.compile(r"(\[target\.'cfg\(all\(\)\)'\][^\[]*?rustflags\s*=\s*\[)(.*?)(\])", re.S)
    m = pat.search(s)
    if m:
        s = s[:m.start(2)] + m.group(2).rstrip() + ', "-C", "target-cpu=x86-64-v3"' + s[m.end(2):]
    else:
        s += "\n[target.'cfg(all())']\nrustflags = [\"-C\", \"target-cpu=x86-64-v3\"]\n"
else:
    s += "\n[target.'cfg(all())']\nrustflags = [\"-C\", \"target-cpu=x86-64-v3\"]\n"
open(p, "w", encoding="utf-8").write(s)
print("已注入 bundle-config")
PYEOF
  CARGO_CFG="--config .cargo/bundle-config.toml"
  log "使用官方 bundle-config.toml（含 codegen-units=1）"
else
  warn "无 bundle-config.toml，回退到 config.toml 注入"
  python3 - "$ZED_SRC/.cargo/config.toml" <<'PYEOF'
import re, sys
p = sys.argv[1]
s = open(p, encoding="utf-8").read()
if "target-cpu=x86-64-v3" not in s:
    pat = re.compile(r"(\[target\.'cfg\(all\(\)\)'\][^\[]*?rustflags\s*=\s*\[)(.*?)(\])", re.S)
    m = pat.search(s)
    if m:
        s = s[:m.start(2)] + m.group(2).rstrip() + ', "-C", "target-cpu=x86-64-v3"' + s[m.end(2):]
    else:
        s += "\n[target.'cfg(all())']\nrustflags = [\"-C\", \"target-cpu=x86-64-v3\"]\n"
    open(p, "w", encoding="utf-8").write(s)
print("已处理 config.toml")
PYEOF
  CARGO_CFG=""
fi
grep -A2 "cfg(all())" "$ZED_SRC/.cargo/bundle-config.toml" 2>/dev/null | grep rustflags || true

# C/C++ 依赖走 makepkg.conf，由 workflow 以 root 预先改好，这里只校验。
if grep -q 'march=x86-64-v3' /etc/makepkg.conf 2>/dev/null; then
  log "makepkg.conf 已是 -march=x86-64-v3"
else
  warn "/etc/makepkg.conf 未含 v3，C/C++ 依赖按 generic 编译（Rust 侧不受影响）"
fi

# 编译期禁用自动更新：官方文档 linux.md:73 的推荐做法。
# option_env! 在编译期取值，存在即不启动更新轮询，「检查更新」只弹提示。
export ZED_UPDATE_EXPLANATION="本版本为发行版打包，请通过 pacman 升级。"

# 探针：裸 rustc 不读 RUSTFLAGS（那是 cargo 的约定），显式传参确认 ISA 生效。
probe="$WORK/.probe"; mkdir -p "$probe"
cat > "$probe/p.rs" <<'EOF'
#[no_mangle]
pub fn dot(a: &[f32], b: &[f32]) -> f32 { a.iter().zip(b).map(|(x, y)| x * y).sum() }
EOF
V3_PROBE=skipped
if rustc --crate-type=lib -O -C target-cpu=x86-64-v3 -o "$probe/p.rlib" "$probe/p.rs" 2>/dev/null; then
  if objdump -d "$probe/p.rlib" 2>/dev/null | grep -qE 'vfmadd|vmulps|vaddps'; then
    V3_PROBE=ok; log "探针通过：已生成 AVX/FMA 指令"
  else
    V3_PROBE=weak; warn "探针未见 AVX 指令"
  fi
else
  warn "探针编译失败，跳过自检"
fi

# ---------------------------------------------------------------- 6. 汉化
log "替换源码字符串"
set +e
(cd "$ZED_SRC" && python3 "$SCRIPT_DIR/zedl10n_replace.py" \
  --input "$TRANS_FILE" --source-root . --do-not-translate "$DNT_FILE") 2>&1 | tail -5
REPLACE_EXIT=${PIPESTATUS[0]}
set -e
[[ "$REPLACE_EXIT" -eq 0 ]] || die "字符串替换失败（退出码 $REPLACE_EXIT）"

CHANGED="$(cd "$ZED_SRC" && git status --porcelain | wc -l || true)"
log "被替换的文件数: $CHANGED"
[[ "$CHANGED" -gt 100 ]] || die "仅改动 $CHANGED 个文件，译文与源码不匹配"

# ---------------------------------------------------------------- 6.5 预检
# 编译前把所有前提条件验证一遍（几十秒），任何一项不满足立即退出——
# 绝不让一轮 2 小时的编译因为一个可提前发现的问题白跑。
log "运行预检"
export WORK SCRIPT_DIR CARGO_CFG ZED_SRC
if ! bash "$SCRIPT_DIR/preflight.sh"; then
  die "预检未通过，中止编译（未消耗编译时间）"
fi

# ---------------------------------------------------------------- 7. 缓存
if [[ "${SCCACHE_ENABLED:-1}" == "1" ]] && command -v sccache >/dev/null; then
  export RUSTC_WRAPPER=sccache
  export SCCACHE_DIR="${SCCACHE_DIR:-$HOME/.cache/sccache}"
  export SCCACHE_CACHE_SIZE="${SCCACHE_CACHE_SIZE:-10G}"
  export SCCACHE_IDLE_TIMEOUT=0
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
# 关键：zed 与 cli 是两个独立的 package，`-p cli` 不含 zed crate。
# 官方 bundle-linux:129-130 就是分两次编：先 -p zed --bin zed，再 -p cli。
cd "$ZED_SRC"
# RELEASE_VERSION 会被 option_env! 编进二进制（cli/main.rs 的 --version）。
# channel 不用环境变量：release_channel/src/lib.rs 是 include_str! 直接读
# crates/zed/RELEASE_CHANNEL 文件（clone 的 stable tag 里该文件已是 stable）。
# 注意别设 ZED_RELEASE_CHANNEL：build.rs 见到它就会设 cfg 让运行期 panic。
export RELEASE_VERSION="$(bash script/get-crate-version zed 2>/dev/null || echo "${ZED_VERSION#v}")"
log "RELEASE_VERSION=$RELEASE_VERSION, channel=$(cat crates/zed/RELEASE_CHANNEL)"

# 编译失败降级重试：并行编译在大工程上偶发 OOM / 内部错误，一次失败
# 不该让整轮 2 小时白跑。先按 nproc 并行，失败降到 half，再失败降到 1，
# 最后失败才认定是代码问题。日志分别落盘便于排查。
build_pkg() {
  local pkg="$1" bin="${2:-}" jobs="$3" tag="$4" logf="$WORK/cargo-$4.log"
  local args=(build --release --package "$pkg" --jobs "$jobs")
  [[ -n "$bin" ]] && args+=(--bin "$bin")
  # 同时写文件并输出到 stdout：GitHub 网页端能实时看到 Compiling 行，
# 不会像只写文件那样显得「半天没反应」。tee 默认全缓冲，用 stdbuf
# 强制行缓冲（GNU coreutils，CachyOS 自带），否则网页仍要很久才刷。
  # shellcheck disable=SC2086
  cargo $CARGO_CFG "${args[@]}" 2>&1 | stdbuf -oL -eL tee "$logf"
  return "${PIPESTATUS[0]}"
}
build_with_retry() {
  local pkg="$1" bin="$2" tag="$3"
  local njobs="${CARGO_JOBS:-$(nproc)}"
  for attempt in 1 2 3; do
    case "$attempt" in
      1) jobs="$njobs" ;;
      2) jobs=$(( njobs > 2 ? njobs / 2 : 1 )); log "[$tag] 降级到 -j$jobs 重试" ;;
      3) jobs=1; log "[$tag] 再降级到 -j1 重试" ;;
    esac
    if build_pkg "$pkg" "$bin" "$jobs" "$tag-$attempt"; then
      tail -5 "$WORK/cargo-$tag-$attempt.log"
      return 0
    fi
    warn "[$tag] 第 $attempt 次失败（-j$jobs），末 20 行："
    tail -20 "$WORK/cargo-$tag-$attempt.log" >&2 || true
  done
  die "[$tag] 三次尝试均失败"
}

log "编译 zed（官方 profile: codegen-units=1 for zed, thin LTO）"
# 记录基线：Zed 全量 target 体积大，runner 磁盘紧张，磁盘见底会以
# 难以理解的编译错误或 OOM killer 形式表现。先记下，之后好判断。
disk_avail() { df -Pm / 2>/dev/null | awk 'NR==2{print $4}'; }
DISK_BEFORE="$(disk_avail)"
log "编译前可用磁盘: ${DISK_BEFORE}MB"
build_with_retry zed zed zed

log "编译 cli"
build_with_retry cli "" cli

DISK_AFTER="$(disk_avail)"
DB="${DISK_BEFORE:-0}"; DA="${DISK_AFTER:-0}"
log "编译后可用磁盘: ${DA}MB（target 占用 $(( DB - DA ))MB）"
if [[ "$DA" -lt 500 ]]; then
  warn "磁盘不足 500MB，后续 strip/打包可能失败"
fi

[[ -f target/release/zed ]] || die "未产出 target/release/zed"
[[ -f target/release/cli ]] || die "未产出 target/release/cli"

# 终极验证：直接检查编出来的二进制里有没有 AVX 指令。
# 这才是「v3 是否真的生效」的唯一铁证——config 合并语义、--config 行为
# 都可能推断错，但二进制里的指令骗不了人。
# 判据用 AVX 系指令的统称（vmov* 是 AVX 最基础的内存搬运，只要开了 AVX
# 就几乎必然出现），不只看浮点运算指令——Zed 是 GUI/字符串程序，
# 浮点 SIMD 本来就少，只看 vfmadd 会误判。
if command -v objdump >/dev/null; then
  # 统计 VEX 编码的指令（v 前缀的 SSE/AVX 指令，如 vmovdqu/vpcmpeqb/vaddps）
  V3_HITS="$(objdump -d target/release/zed 2>/dev/null \
    | grep -cE '\s(vmov|vpcmpeq|vpxor|vadd|vmul|vfmadd|vpbroadcast|vpshuf)[a-z0-9]*\s' || true)"
  V3_HITS="${V3_HITS:-0}"
  log "二进制中的 AVX(VEX 编码) 指令数: $V3_HITS"
  if [[ "$V3_HITS" -lt 10 ]]; then
    warn "AVX 指令仅 $V3_HITS 条，v3 很可能未生效"
    die "v3 疑似未生效。检查 .cargo/bundle-config.toml 是否被 cargo 采用"
  fi
  log "确认：产物含 $V3_HITS 条 AVX 指令，v3 生效"
fi

if [[ "${RUSTC_WRAPPER:-}" == "sccache" ]]; then
  sccache -s 2>/dev/null | grep -E 'Compile requests|Cache hits|Cache misses|Hit rate' || true
fi
cd "$WORK"

# ---------------------------------------------------------------- 9. 打包
# 布局严格照官方文档 linux.md:69：
#   cli   → $PATH 下的 zed        (/usr/bin/zed)
#   zed   → lib/zed/zed-editor    (/usr/lib/zed/zed-editor)
log "组装 pacman 包"
PKG="$WORK/pkg"; rm -rf "$PKG"
install -Dm755 "$ZED_SRC/target/release/cli" "$PKG/usr/bin/zed"
install -Dm755 "$ZED_SRC/target/release/zed" "$PKG/usr/lib/zed/zed-editor"

# strip 照官方 bundle-linux:190-191
if command -v llvm-objcopy >/dev/null; then
  llvm-objcopy --strip-debug --discard-all "$PKG/usr/bin/zed"
  llvm-objcopy --strip-unneeded "$PKG/usr/lib/zed/zed-editor"
else
  strip -s "$PKG/usr/bin/zed" "$PKG/usr/lib/zed/zed-editor" 2>/dev/null || true
fi

# strip 后必须验证二进制仍然有效：objcopy 在某些段布局上会破坏 ELF，
# 而这时已经编完 2 小时，报错要明确。检查 ELF 头、可执行位、动态依赖。
for b in "$PKG/usr/bin/zed" "$PKG/usr/lib/zed/zed-editor"; do
  [[ -f "$b" ]] || die "strip 后 $b 丢失"
  [[ -x "$b" ]] || die "strip 后 $b 不可执行"
  # ELF magic = \x7fELF，用 od 读前 4 字节，避免 grep 处理二进制
  magic="$(od -An -tx1 -N4 "$b" 2>/dev/null | tr -d ' \n')"
  [[ "$magic" == "7f454c46" ]] || die "strip 后 $b 不是有效 ELF（magic=$magic）"
  readelf -h "$b" >/dev/null 2>&1 || die "strip 后 $b 的 ELF 头损坏"
done
log "strip 后二进制校验通过（ELF 头/可执行位完好）"

# 图标与 desktop：官方用 crates/zed/resources/zed.desktop.in + envsubst
ICON="$PKG/usr/share/icons/hicolor"
mkdir -p "$ICON/512x512/apps" "$ICON/1024x1024/apps" "$PKG/usr/share/applications"
cp "$ZED_SRC/crates/zed/resources/app-icon.png"   "$ICON/512x512/apps/zed.png" 2>/dev/null || true
cp "$ZED_SRC/crates/zed/resources/app-icon@2x.png" "$ICON/1024x1024/apps/zed.png" 2>/dev/null || true
cat > "$PKG/usr/share/applications/dev.zed.Zed.desktop" <<'DESKTOP'
[Desktop Entry]
Version=1.0
Type=Application
Name=Zed
GenericName=Text Editor
Comment=A high-performance, multiplayer code editor
TryExec=zed
Exec=zed %U
Icon=zed
StartupNotify=true
Categories=Utility;TextEditor;Development;IDE;
Keywords=zed;
MimeType=text/plain;
DESKTOP
chmod +x "$PKG/usr/share/applications/dev.zed.Zed.desktop"

# .rela.dyn[0] 若为 PLT32，新版 glibc 启动即断言崩溃（上游 issue #60）。只告警。
for b in "$PKG/usr/bin/zed" "$PKG/usr/lib/zed/zed-editor"; do
  # pipefail 下 grep 无匹配会让整个赋值失败，set -e 直接终止——而这时已经
  # 编完 2 小时。用 || true 吞掉，保持「只告警」的语义。
  first="$(readelf -rW "$b" 2>/dev/null | grep -A2 'rela.dyn' | sed -n '3p' || true)"
  echo "rela.dyn[0] $(basename "$b"): ${first:-<无>}"
  grep -q R_X86_64_RELATIVE <<<"$first" || warn "$(basename "$b") .rela.dyn[0] 非 RELATIVE"
done

# 依赖：官方 bundle 会把 ldd 里一批系统库一起打包，但发行版包应交给 pacman。
# 这里从实际 ldd 反查归属包，避免写死列表漏项。
declare -A deps_map=()
while read -r so; do
  [[ -z "$so" ]] && continue
  # pacman -Qoq 在找不到归属包时返回非零，set -e 下会直接终止脚本——
  # 而此刻已经编完 2 小时，绝不能死在打包阶段。用 || true 兜住。
  owner="$(pacman -Qoq "$so" 2>/dev/null | head -1 | tr -d '[:space:]' || true)"
  [[ -n "$owner" ]] || { warn "无法反查 $so 的归属包"; continue; }
  deps_map["$owner"]=1
done < <(ldd "$PKG/usr/bin/zed" | awk '/=>/{print $3}' | grep -v '^$' || true)
for d in glibc gcc-libs; do deps_map["$d"]=1; done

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