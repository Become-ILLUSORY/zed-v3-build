# zed-v3-build

把 [Zed](https://github.com/zed-industries/zed) 的汉化版用 **x86-64-v3** 编译成 Arch 包，产物发到本仓库的 GitHub Release。

不重新翻译。译文直接取 [x6nux-oss/zed-globalization](https://github.com/x6nux-oss/zed-globalization) 的 `i18n` 分支里现成的 JSON，只做源码字符串替换。

## 为什么单独做

原项目 `zed-globalization` 的构建不设 `-C target-cpu`，产物是 generic `x86-64`（SSE2 基线）。CachyOS 用户的系统包走 v3，但编辑器本身没有，白丢了 AVX2/FMA/BMI2。

本仓库只保留**一条编译流水线**，砍掉原项目的 01（AI 翻译）/ 03（Scoop）/ 04（Homebrew）/ 05（禁翻标记）四个 workflow。翻译成本为零。

## 编译流程来源

**全部照 Zed 官方说明，不自行发挥**：

- [`docs/src/development/linux.md`](https://github.com/zed-industries/zed/blob/main/docs/src/development/linux.md) — 依赖列表、二进制布局、`ZED_UPDATE_EXPLANATION`
- [`script/linux`](https://github.com/zed-industries/zed/blob/main/script/linux) — Arch 分支的确切依赖包名
- [`script/bundle-linux`](https://github.com/zed-industries/zed/blob/main/script/bundle-linux) — 编译命令、strip 方式、`RELEASE_VERSION`
- [`.cargo/config.toml`](https://github.com/zed-industries/zed/blob/main/.cargo/config.toml) — 必需的 rustflags

### 关键点：不用 RUSTFLAGS 环境变量

`script/bundle-linux:59` 明确禁止：

> Unset RUSTFLAGS and CARGO_ENCODED_RUSTFLAGS; put extra flags in target rustflags in .cargo/config.toml so bundle flags are preserved.

设置 `RUSTFLAGS` 环境变量会**整体覆盖** `.cargo/config.toml`，丢掉 `symbol-mangling-version=v0`（回栈质量）和 `--cfg tokio_unstable`（Zed 依赖的 tokio 实验特性）。

所以 v3 标志是**追加进** `.cargo/config.toml` 的 `[target.'cfg(all())'] rustflags` 数组：

```toml
rustflags = ["-C", "symbol-mangling-version=v0", "--cfg", "tokio_unstable", "-C", "target-cpu=x86-64-v3"]
```

`cfg(all())` 段与官方的 `[target.'cfg(target_os="linux")']` 段会被 cargo 累积合并，官方 rpath 设置不会丢。

## 安装

```bash
sudo pacman -U zed-<版本>-1-x86_64.pkg.tar.zst
```

包名是 `zed`，**覆盖式**：会替换系统里已装的官方 Zed。安装前先 `sudo pacman -R zed`。

| 内容 | 路径 |
|---|---|
| CLI（`$PATH` 下的 `zed`） | `/usr/bin/zed` ← `crates/cli` |
| 编辑器主程序 | `/usr/lib/zed/zed-editor` ← `crates/zed` |

这两个路径对应官方文档 `linux.md:69` 的打包要求，`crates/cli/src/main.rs:874` 的探测器就按 `../lib/zed/zed-editor` 找主程序。

自动更新**已禁用**（官方 `linux.md:73` 的推荐做法）：编译期设 `ZED_UPDATE_EXPLANATION`，「检查更新」只弹提示，走 pacman 升级。

### 硬件要求

`x86-64-v3` 需要 AVX2/FMA/BMI2：Intel Haswell（2013）及以后、AMD Excavator（2015）及所有 Zen 架构。更老的 CPU（Atom/Celeron/Pentium 这类省电型号）会 `SIGILL` 崩溃。

```bash
/lib64/ld-linux-x86-64.so.2 --help | grep 'x86-64-v3'
# 出现 "x86-64-v3 (supported, searched)" 即可
```

## 预期收益

别期待手感变化。启动、按键延迟、滚动由 GPU 提交和 I/O 主导。受益的是 tree-sitter 增量解析、字体栅格化、图标渲染，量级 3–10%。整体可感知提升约 1–3%。

## 构建缓存

冷启动全量编译约 1.5–2.5 小时。三层缓存：

| 层 | 内容 | 命中效果 |
|---|---|---|
| 产物指纹 | `WORK/.ok-<fingerprint>` | 完全跳过编译，秒级 |
| sccache | `~/.cache/sccache` | 跨版本复用已编译 crate |
| target 目录 | `WORK/zed/target` | cargo 增量，省掉未变 crate |

指纹含：Zed commit SHA、译文哈希、禁翻清单哈希、脚本哈希、rustc 版本。任一变化让产物层失效，下层缓存仍在。

**缓存 key 带 `github.run_id`**：用固定 key 会导致首次保存后 `cache-hit` 永远为 true，`save` 步骤被跳过，缓存冻结在第一次的状态。restore-keys 用前缀匹配，总能命中最近一次。

## 触发

- **定时**：每天 UTC 20:00 检查上游新 stable release
- **手动**：`gh workflow run build.yml -f version=v1.31.0`
- **push 到 main**：只跑语法检查（`lint` job），不触发构建

## 结构

```
scripts/build.sh             主构建脚本（版本→源码→译文→v3→编译→打包）
scripts/zedl10n_replace.py   源码字符串替换（vendored 自 zed-globalization，MIT）
scripts/zedl10n_utils.py     替换所需工具函数（同上）
.github/workflows/build.yml  CI 编排 + 三层缓存
```

## 致谢

译文与替换工具来自 [x6nux-oss/zed-globalization](https://github.com/x6nux-oss/zed-globalization)（MIT，见 `LICENSE-thanks-zed-globalization`）。