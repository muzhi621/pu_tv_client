# SUTV Rust Core

SUTV Android TV 客户端的渐进式 Rust 核心层。纯函数、无 IO、无全局状态；与云端 `pu_tv_cloud` 的 `contract.js` / `schema.py` 保持契约一致。

## 工作区结构

| crate | 职责 |
|---|---|
| `sutv_contract` | 六节配置 DTO、规范化、容量上限、库/包模型、版本 flatten |
| `sutv_iptv` | M3U/M3U Plus、TXT 解析，套餐/资源库频道展开，XMLTV EPG 与节目查询 |
| `sutv_vod` | TVBox 源/站点展开、健康状态与选站兜底、网盘凭证 `wex_` 镜像 |
| `sutv_settings` | 首页三按钮顺序、设置项白名单、启动文案本地化、更新源与版本比较 |
| `sutv_bridge` | 稳定 C ABI（`sutv_call` / `sutv_string_free`）、可选 JNI 入口与错误码 |

## 本地环境

- Rust 工具链安装在 `G:\workbuddy\rust`（`RUSTUP_HOME=G:\workbuddy\rust\rustup`、`CARGO_HOME=G:\workbuddy\rust\cargo`），不在 C 盘。
- Windows GNU 链接器位于 `G:\workbuddy\rust\mingw64\ucrt64\bin\gcc.exe`。
- 本机验证命令（设置环境变量后执行）：

```bash
export RUSTUP_HOME="G:/workbuddy/rust/rustup"
export CARGO_HOME="G:/workbuddy/rust/cargo"
export PATH="/g/workbuddy/rust/cargo/bin:/g/workbuddy/rust/mingw64/ucrt64/bin:$PATH"
export RUSTUP_TOOLCHAIN=stable-x86_64-pc-windows-gnu
cd /g/workbuddy/puretv/sutv-rust
cargo fmt --all -- --check
cargo check --workspace --all-targets
cargo clippy --workspace --all-targets -- -D warnings
cargo test --workspace
```

`rust-toolchain.toml` 保持可移植的 `stable`；本机通过 `RUSTUP_TOOLCHAIN` 选 GNU 宿主工具链，避免构建脚本去找缺失的 MSVC `link.exe`。CI 在 Linux 上直接用 `stable`。

## 契约一致性

`python scripts/gen_fixtures.py` 从 `pure_live_tv_cloud/cloud/schema.py` 生成 golden JSON 到 `crates/contract/tests/fixtures/`，`parity_test.rs` 与 `pan_parity_test.rs` 断言 Rust 与云端语义等价。云端契约变更后须重跑生成脚本并提交 fixtures。

## C ABI 接入

`sutv_bridge` 导出两个符号：

```c
int sutv_call(const char *op, const char *input_json, SutvBuffer *out);
void sutv_string_free(SutvBuffer buf);
```

`op` 支持 `normalize_document`、`expand_iptv_channels`、`expand_vod_sites`、`expand_pan`、`parse_m3u`、`parse_txt`、`parse_xmltv`、`resolve_update`。返回码：`0` 成功、`1` 输入错误、`2` 契约错误、`3` 内部错误。所有输出缓冲区必须调用 `sutv_string_free` 释放。

Android 侧以 `--features jni` 编出 `Java_com_mystyle_sutv_tv_SutvCore_nativeCall`，返回 `{"code": <i32>, "data": <json>}`；指针所有权始终留在 Rust 侧。

## Android 集成（仅 `rust` 分支）

- `bash scripts/build_android.sh` 用 Android NDK clang 交叉编译 `arm64-v8a` 与 `armeabi-v7a` 两版 `libsutv_bridge.so`，输出到 `android/app/src/main/jniLibs/<abi>/`。CI（`ci.yml` 的 `full_build` 与 `dart.yml` 发版）在编译 APK 前自动执行。
- Kotlin：`android/app/src/main/kotlin/com/mystyle/sutv/tv/SutvCore.kt` 负责 `System.loadLibrary("sutv_bridge")` 与 JNI 调用；`SutvCoreChannel.kt` 把它暴露为 MethodChannel `pure_live/rust_core`（方法 `call`，参数 `op` / `inputJson`），由 `MainActivity` 注册与释放。
- Dart：`lib/core/rust/sutv_core.dart` 是通道封装；`test/sutv_core_channel_test.dart` 锁住通道契约，不依赖真实 `.so`。目前**没有调用点**，现有业务仍走 Dart 实现。
- `examples/android/SutvCore.kt` 与 `examples/flutter/sutv_bridge.dart` 保留为独立接入参考（含 `dart:ffi` 直连方案）。

现有 Java/QuickJS TVBox spider 运行时、media_core/mpv 播放内核、首页三按钮、遥控器与路由均保持不变；`rust` 分支不合并到 `main`。
