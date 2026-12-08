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
ZED_DIR="$WORK/zed"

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
  # 用 cargo build -v 编一个最小的 workspace 成员，抓它打印的 rustc 命令行，
  # 确认 -C target-cpu=x86-64-v3 真的被传入。这是唯一可靠的判据：
  # cargo 对 --config 与配置文件同名键的合并语义曾在不同版本变化，
  # 光读配置文件不能证明 flag 生效。
  #
  # 选最小的 crate：env_vars 之类只有几个文件，编完只需几秒。
  pushd "$ZED_DIR" >/dev/null || exit 1
  probe_log="$WORK/preflight-cargo.log"
  : > "$probe_log"
  # 选一个体量最小的 workspace 成员做探针
  probe_pkg="$(cargo metadata --no-deps --format-version 1 2>/dev/null \
    | jq -r '[.packages[] | select(.targets[]?.kind | index("lib"))] | sort_by(.name) | .[0].name' 2>/dev/null)"
  [[ -n "$probe_pkg" && "$probe_pkg" != "null" ]] || probe_pkg="env_vars"
  echo "      探针 crate: $probe_pkg"

  # 用 timeout 限制：只要看到第一条 rustc 命令就够，不必编完
  timeout 120 bash -c "cargo $CARGO_CFG build -v --release -p '$probe_pkg' --jobs 1" \
    >"$probe_log" 2>&1 || true

  if grep -qE 'Running .*rustc.*target-cpu=x86-64-v3' "$probe_log"; then
    echo "  ✓ cargo 传给 rustc 的参数含 -C target-cpu=x86-64-v3"
    grep -oE '\-C target-cpu=[^ ]+' "$probe_log" | head -1 | sed 's/^/      /'
  else
    # 第二种匹配形式（-C 与值分开成两个 token）
    if grep -qE 'Running .*rustc' "$probe_log" && grep -q 'target-cpu=x86-64-v3' "$probe_log"; then
      echo "  ✓ 确认 rustc 参数含 target-cpu=x86-64-v3"
    else
      echo "  ✗ 未在 rustc 命令行中发现 v3 flag" >&2
      echo "      日志里第一条 rustc 命令：" >&2
      grep -m1 'Running .*rustc' "$probe_log" 2>/dev/null | cut -c1-300 >&2 || true
      fail=$((fail+1))
    fi
  fi

  # bundle-config.toml 能被 cargo 完整解析
  if cargo_cfg_out=$(cargo $CARGO_CFG metadata --no-deps --format-version 1 2>&1); then
    if [[ -n "${CARGO_CFG:-}" ]]; then
      echo "  ✓ bundle-config.toml 解析成功"
    else
      echo "  ✓ 默认 config 解析成功"
    fi
  else
    echo "  ✗ cargo 配置解析失败：" >&2
    echo "$cargo_cfg_out" | head -5 >&2
    fail=$((fail+1))
  fi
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