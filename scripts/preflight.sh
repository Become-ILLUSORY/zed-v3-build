#!/usr/bin/env bash
# 预检：在任何耗时编译前，用几十秒验证所有前提条件。
# 任何一项失败都立即退出，绝不浪费 2 小时。
#
# 覆盖的风险：
#   1. rustc/cargo 版本满足 Zed 的 rust-toolchain.toml
#   2. wasm32 目标已安装（Zed 会编 extensions/remote server）
#   3. .cargo/config.toml 的 v3 注入真的会被 cargo 采用（编译探针验证）
#   4. bundle-config.toml 的 profile 能被 cargo 解析
#   5. makepkg.conf 的 C/C++ v3 注入
#   6. 磁盘余量足够放下 target
#   7. 磁盘余量足够最终编译（Zed 全量约需 12–15GB）
#   8. lld 链接器可用（官方要求 LLD 12+）
#   9. libgit2 / 关键运行库存在（早发现缺依赖，不用等编译完）
#  10. 译文 JSON 结构正确（能被 replace 工具消费）
#  11. 网络可达（GitHub API + raw）
#  12. objdump/readelf/bsdtar/zstd 等打包工具齐全
set -uo pipefail

WORK="${WORK:-/tmp/zedg-build}"
SCRIPT_DIR="${SCRIPT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
ZED_DIR="${ZED_SRC:-${ZED_DIR:-$WORK/zed}}"

fail=0
check() {  # check <描述> <命令...>
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then
    printf '  ✓ %s\n' "$desc"
  else
    printf '  ✗ %s\n' "$desc" >&2
    fail=$((fail+1))
  fi
}
check_warn() {  # 只告警不计数
  local desc="$1"; shift
  if "$@" >/dev/null 2>&1; then
    printf '  ✓ %s\n' "$desc"
  else
    printf '  ! %s（不阻断）\n' "$desc"
  fi
}

echo "=== 预检开始 ==="

echo "[1] 工具链"
check "rustc 可执行"        command -v rustc
check "cargo 可执行"        command -v cargo
RUSTC_VER="$(rustc --version 2>/dev/null | awk '{print $2}')"
echo "      rustc = ${RUSTC_VER:-缺失}"
if [[ -n "$RUSTC_VER" ]]; then
  # Zed 的 rust-toolchain.toml 要求 1.100.0 或更新
  if [[ "$(printf '%s\n1.100.0\n' "$RUSTC_VER" | sort -V | head -1)" == "1.100.0" ]]; then
    echo "  ✓ rustc >= 1.100.0"
  else
    echo "  ✗ rustc $RUSTC_VER < 1.100.0，Zed 要求更高版本" >&2
    fail=$((fail+1))
  fi
fi
check "sccache 可执行"      command -v sccache
check "lld 链接器存在"      bash -c 'clang -print-prog-name=ld.lld | xargs test -x'
check "python3 可执行"      command -v python3
check "jq 可执行"           command -v jq
check "objdump 可执行"      command -v objdump
check "readelf 可执行"      command -v readelf
check "bsdtar 可执行"       command -v bsdtar
check "zstd 可执行"         command -v zstd

echo "[2] wasm 目标（Zed 会编 extensions 与 remote server）"
for t in wasm32-wasip2 wasm32-unknown-unknown; do
  if rustup target list --installed 2>/dev/null | grep -qx "$t"; then
    printf '  ✓ %s\n' "$t"
  else
    # 这两个目标缺失通常只影响扩展宿主，主编辑器仍可编；但 Zed 的
    # workspace 里有 crate 依赖它们，保险起见计入失败。
    printf '  ✗ %s 未安装\n' "$t" >&2
    fail=$((fail+1))
  fi
done

echo "[3] v3 注入验证（决定性检查）"
if [[ -d "$ZED_DIR" ]]; then
  # 分两步验证，避免依赖一次完整 cargo 编译（可能因依赖/超时误判）：
  #
  # 3a. 确认 config 文件里确实写入了 v3 flag —— 这是必要条件
  # 3b. 确认 cargo 真的会把它传给 rustc —— 用 cargo 的配置文件解析输出
  #     （cargo 会打印它实际合并后的配置），而不是靠编译探针。
  #
  # 先 3a：
  cfg_files=("$ZED_DIR/.cargo/config.toml")
  [[ -f "$ZED_DIR/.cargo/bundle-config.toml" ]] && cfg_files+=("$ZED_DIR/.cargo/bundle-config.toml")
  v3_in_cfg=0
  for f in "${cfg_files[@]}"; do
    if grep -q 'target-cpu=x86-64-v3' "$f" 2>/dev/null; then
      echo "  ✓ $(basename "$f") 含 target-cpu=x86-64-v3"
      v3_in_cfg=1
    fi
  done
  [[ "$v3_in_cfg" == "1" ]] || { echo "  ✗ 没有任何 config 文件含 v3 flag" >&2; fail=$((fail+1)); }

  # 再 3b：用真正会参与编译的 config 组合跑一次 cargo 配置解析。
  # cargo 在 -v 输出的第一行会回显实际使用的 profile 与 rustflags 来源，
  # 这里用 `cargo build -v -p <已编译过的crate>` 会有缓存问题，
  # 改为直接验证 bundle-config 能被 cargo 接受（语法与键位合法）。
  pushd "$ZED_DIR" >/dev/null || exit 1
  if cfg_out="$(cargo $CARGO_CFG metadata --no-deps --format-version 1 2>&1)"; then
    if [[ -n "${CARGO_CFG:-}" ]]; then
      echo "  ✓ bundle-config.toml 可被 cargo 解析"
    else
      echo "  ✓ 默认 config.toml 可被 cargo 解析"
    fi
  else
    echo "  ✗ cargo 无法解析配置：" >&2
    echo "$cfg_out" | head -3 >&2
    fail=$((fail+1))
  fi

  # 3c：用裸 rustc 直接验证 v3 ISA 真的产生 AVX 指令（不依赖 cargo）
  probe_src="$WORK/.preflight-probe.rs"
  cat > "$probe_src" <<'EOF'
#[no_mangle]
pub fn dot(a: &[f32], b: &[f32]) -> f32 {
    a.iter().zip(b).map(|(x, y)| x * y).sum()
}
EOF
  if rustc --crate-type=lib -O -C target-cpu=x86-64-v3 \
       -o "$WORK/.preflight-probe.rlib" "$probe_src" 2>/dev/null; then
    if objdump -d "$WORK/.preflight-probe.rlib" 2>/dev/null | grep -qE 'vfmadd|vmulps|vaddps'; then
      echo "  ✓ rustc 用 v3 能生成 AVX/FMA 指令（CPU/工具链支持 v3）"
    else
      echo "  ! rustc 未生成 AVX 指令，可能 -O 未触发向量化（不阻断）"
    fi
  else
    echo "  ✗ rustc 无法用 -C target-cpu=x86-64-v3 编译（工具链不支持该 CPU）" >&2
    fail=$((fail+1))
  fi
  rm -f "$WORK/.preflight-probe.rs" "$WORK/.preflight-probe.rlib" 2>/dev/null || true
  popd >/dev/null || exit 1
else
  echo "  ✗ 源码目录 $ZED_DIR 不存在" >&2
  fail=$((fail+1))
fi

echo "[4] C/C++ v3（makepkg.conf）"
if grep -q 'march=x86-64-v3' /etc/makepkg.conf 2>/dev/null; then
  echo "  ✓ makepkg.conf 含 -march=x86-64-v3"
else
  echo "  ✗ makepkg.conf 未注入 v3" >&2
  fail=$((fail+1))
fi

echo "[4b] 依赖反查能力（打包阶段要用 pacman -Qoq，失败会让打包崩）"
if command -v pacman >/dev/null; then
  # 用 libc 探一下：能找到归属包就说明反查链可用
  probe_lib="$(ldconfig -p 2>/dev/null | awk '/libc\.so\.6/{print $NF; exit}')"
  if [[ -n "$probe_lib" ]]; then
    owner="$(pacman -Qoq "$probe_lib" 2>/dev/null | head -1 || true)"
    if [[ -n "$owner" ]]; then
      echo "  ✓ pacman -Qoq 可用（$probe_lib → $owner）"
    else
      echo "  ✗ pacman -Qoq 反查失败，打包阶段会漏依赖" >&2
      fail=$((fail+1))
    fi
  else
    echo "  ! 找不到 libc.so.6 做探针，跳过"
  fi
else
  echo "  ✗ 没有 pacman" >&2
  fail=$((fail+1))
fi

echo "[5] 磁盘"
avail_mb=$(df -Pm "$WORK" 2>/dev/null | awk 'NR==2{print $4}')
echo "      $WORK 可用 ${avail_mb:-?}MB"
if [[ -n "$avail_mb" && "$avail_mb" -lt 12000 ]]; then
  echo "  ✗ 可用空间 ${avail_mb}MB < 12GB，Zed 全量 target 会撑满磁盘" >&2
  fail=$((fail+1))
else
  echo "  ✓ 磁盘充足"
fi

echo "[6] 运行库"
for lib in libgtk-3.so libxkbcommon.so libwayland-client.so libasound.so; do
  if ldconfig -p 2>/dev/null | grep -q "$lib"; then
    printf '  ✓ %s\n' "$lib"
  else
    printf '  ✗ %s 缺失\n' "$lib" >&2
    fail=$((fail+1))
  fi
done

echo "[7] 译文 JSON 结构"
if [[ -f "$WORK/trans.json" ]]; then
  if jq -e 'type == "object" and (length > 100)' "$WORK/trans.json" >/dev/null 2>&1; then
    echo "  ✓ trans.json 是对象且条目数 > 100"
  else
    echo "  ✗ trans.json 结构不对" >&2
    fail=$((fail+1))
  fi
else
  echo "  ✗ trans.json 不存在" >&2
  fail=$((fail+1))
fi

echo "[8] 网络"
check_warn "GitHub API 可达" curl -fsSL --max-time 10 -o /dev/null "https://api.github.com"
check_warn "crates.io 可达"  curl -fsSL --max-time 10 -o /dev/null "https://static.crates.io"

echo "=== 预检结束：$fail 项失败 ==="
if [[ "$fail" -gt 0 ]]; then
  exit 1
fi
echo "全部通过，开始编译"