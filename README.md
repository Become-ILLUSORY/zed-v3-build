# zed-v3-build

把 [Zed](https://github.com/zed-industries/zed) 的汉化版用 **x86-64-v3** 编译成 Arch 包，构建产物发到本仓库的 GitHub Release。

不重新翻译。译文直接取 [x6nux-oss/zed-globalization](https://github.com/x6nux-oss/zed-globalization) 的 `i18n` 分支里现成的 JSON，只做源码字符串替换。

## 为什么单独做这个

原项目 `zed-globalization` 的构建不设 `-C target-cpu`，产物是 generic `x86-64`（SSE2 基线）。CachyOS 用户的系统包走 v3，但编辑器本身没有，白丢了 AVX2/FMA/BMI2。

本仓库只保留**一条编译流水线**，砍掉原项目的 01（AI 翻译）/ 03（Scoop）/ 04（Homebrew）/ 05（禁翻标记）四个 workflow。翻译成本为零，维护面从「跟着上游源码结构赛跑」缩到「跟着 Zed 的 Cargo 布局走」。

## 安装

```bash
# 从 Release 下载对应版本的包
sudo pacman -U zed-<版本>-1-x86_64.pkg.tar.zst
```

包名是 `zed`，**覆盖式**：会替换系统里已装的官方 Zed。安装前先 `sudo pacman -R zed`。

- 主程序：`/usr/bin/zed`
- CLI：`/usr/lib/zed/zed-editor`（路径对齐上游 `crates/cli/src/main.rs:874` 的探测器）
- 自动更新：**已禁用**。`ZED_UPDATE_EXPLANATION` 在编译期写入，「检查更新」只提示走 pacman。升级请手动 `pacman -U` 新包。

### 硬件要求

`x86-64-v3` 需要 AVX2/FMA/BMI2：Intel Haswell（2013）及以后、AMD Excavator（2015）及所有 Zen 架构。更老的 CPU（含 Atom/Celeron/Pentium 这类省电型号）跑会直接 `SIGILL` 崩溃。

自查：

```bash
/lib64/ld-linux-x86-64.so.2 --help | grep 'x86-64-v3'
# 出现 "x86-64-v3 (supported, searched)" 即可
```

## 预期收益

别期待手感变化。Zed 的启动、按键延迟、滚动都由 GPU 提交和 I/O 主导，v3 对这些几乎无影响。真正受益的是 tree-sitter 增量的语法解析、字体栅格化、图标渲染，量级在 3–10%。整体可感知提升约 1–3%。

## 构建缓存

冷启动编译 Zed 全量约 1.5–2.5 小时。三层缓存，按命中优先级：

| 层 | 内容 | 命中效果 |
|---|---|---|
| 产物指纹 | `WORK/.ok-<fingerprint>` | 完全跳过编译，秒级 |
| sccache | `/home/builder/.cache/sccache` | 跨版本复用已编译 crate，10–30 分钟 |
| target 目录 | `WORK/zed/target` | cargo 增量，省掉未变 crate |

指纹包含：Zed commit SHA、译文 JSON 哈希、禁翻清单哈希、编译标志、`makepkg.conf` 哈希、脚本自身哈希、rustc 版本。任一变化都会让产物层失效，但下层缓存仍在。

sccache 的 key **不按版本分**（`zed-sccache-<os>-v1` 固定）。sccache 自己按编译对象内容校验，跨版本复用是安全的；按版本分会每次冷启动，等于没有缓存。

### 为什么不用 actions/cache 存 target

`target` 目录全量有十几 GB，超过 GitHub 单缓存限制，且恢复解压耗时经常反超收益。本仓库的 target 缓存只保一个版本粒度，超限时 `actions/cache/save` 会静默失败，不影响构建。

## 触发

- **定时**：每天 UTC 20:00 检查上游是否有新 stable release，有则构建
- **手动**：`workflow_dispatch`，可指定版本、语言、强制重建

```bash
gh workflow run build.yml -f version=v1.32.0 -f force_rebuild=true
```

## 结构

```
scripts/build.sh             主构建脚本（版本→源码→译文→v3→编译→打包）
scripts/zedl10n_replace.py   源码字符串替换（vendored 自 zed-globalization，MIT）
scripts/zedl10n_utils.py     替换所需工具函数（同上）
.github/workflows/build.yml  CI 编排 + 三层缓存
```

## v3 标志怎么注入

CachyOS 的 `cachyos/cachyos-v3` 镜像只是把 pacman 源换成 v3 优化仓库，**不会**自动以 v3 编译——`/etc/makepkg.conf` 仍是 Arch 默认的 `-march=x86-64`，而且它只管 C/C++，不管 Rust。

所以脚本显式做两件事：

```bash
export RUSTFLAGS="-C target-cpu=x86-64-v3 ..."     # Rust
sed -i 's/-march=[^ ]+/-march=x86-64-v3/g' /etc/makepkg.conf   # C/C++ 依赖
```

`-mtune` 固定 `generic`：只影响指令调度，不扩 ISA，避免引入 AVX-512 导致无 AVX-512 的 CPU 崩溃。

构建时还会编译一段点积探针，用 `objdump` 确认产物里有 `vfmadd`/`vmulps`/`vaddps`。探针结果写进 Release notes（`v3 探针：ok`）。这只是自检，探针失败只告警不拦发布。

## 致谢

译文与替换工具来自 [x6nux-oss/zed-globalization](https://github.com/x6nux-oss/zed-globalization)（MIT，见 `LICENSE-thanks-zed-globalization`）。