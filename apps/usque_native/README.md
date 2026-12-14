# Usque Native · KnWork

面向 Apple Silicon 的 macOS 客户端，部署目标为 macOS 13。AppKit 管理应用生命周期、窗口和状态栏，SwiftUI 绘制主界面。使用同一份 0.4.0 Rust 引擎，网络实现和 Zero Trust 注册逻辑均保留在 Rust 中。

## 运行

打开 Usque Native.app。原版 Usque 在运行时，原生版复用同一用户的引擎。此时从原生版断开连接或修改配置也会影响原版。单独退出原生版会保留借用的引擎。原版退出后，原生版会自动尝试接手一次，不主动重连网络。如仍显示引擎不可用，可按 ⌘R 重新加载。

原生版独立启动时优先复用与随包二进制完全一致的已安装服务组件，否则使用包内引擎。独立引擎读取 ~/Library/Application Support/Usque/config.json。关闭窗口后可通过菜单栏重新打开，⌘Q 退出。要主动断开持久连接，请先点「断开」。

- 概览显示实时状态、60 秒流量、会话累计和监听地址。侧栏圆点反映实际运行状态，开关反映保存的偏好。
- 账号配置支持检查注册状态、切换和重命名。首次注册先检查状态，已有账号可点「添加 Zero Trust 账号」。在系统认证窗口完成登录。
- 代理页修改 HTTP 和 SOCKS5 端口时保留原有地址。系统代理需要打开 HTTP。
- 分流规则支持添加和删除域名及 CIDR 规则，作用于 Usque 全部账号。不会写入 Surge。
- 诊断支持运行和取消标准检查。设置支持界面语言、外观、传输协议、IP 策略、MTU、自动连接和 Kill Switch。

高级场景、订阅、链式出口导入、后台服务维护和高级 DNS 编辑等仍使用原版。TUN 取决于现有 macOS 后台服务和引擎能力。此包不安装系统服务。

## 编译与验证

在 Apple 芯片 Mac 上安装 Xcode 命令行工具、Rustup 和 CMake。以下命令从仓库根目录运行。默认使用 [Cargo.lock](../../Cargo.lock) 锁定的依赖编译引擎与配套 agent。脚本将 [Usque.svg](Resources/Usque.svg) 转成多尺寸 macOS 图标，用于访达、程序坞、应用侧栏和预览。

```sh
cd apps/usque_native
./build.sh preview
./build.sh check
./build.sh app
./build.sh dmg
```

### 界面语言

「设置 → 通用 → 语言」可选择跟随系统、简体中文、繁体中文、英语、日语或韩语。默认启动时按 macOS 首选语言顺序匹配，未匹配时使用英语。手动切换立即生效，偏好保存在原生应用内，独立于 Rust 引擎和各账号。Cloudflare 登录网页及 macOS 授权弹窗各自决定显示语言。

翻译位于 `Resources/*.lproj/Localizable.strings`，常规文案以简体中文原文为键，诊断检查项使用引擎的检查 ID。构建时会校验文件格式，`check` 还会核对各语言的键名、占位符及语言匹配。运行 `USQUE_PREVIEW_LANGUAGE=all ./build.sh preview` 可生成所有语言的演示截图，也可指定 `en`、`zh-Hans`、`zh-Hant`、`ja` 或 `ko`。

### 选择引擎

- 常规构建会使用仓库里的 Rust 源码，不需要 Flutter 或已安装的 Usque。
- 如果现有 KnWork 版本已经能登录，可执行 `USQUE_APP="/Applications/Usque Native.app" ./build.sh dmg` 复用该版本的引擎与 agent。请仅指定可信的同版本应用。脚本会校验 arm64 架构、签名完整性与复制前后的二进制一致性。
- 从源码构建时，IPv4 单栈入口兼容逻辑需要在编译前设置 `USQUE_ZERO_TRUST_IPV4_ONLY_INGRESS`。仅使用组织确认的 IPv4 地址。常规双栈注册无需配置此变量。不要把组织地址、登录回调或账号配置提交到仓库。

默认输出目录为 `build/`，可用 `OUTPUT_DIR` 覆盖。产物使用本地临时签名，未经 Apple 公证。磁盘映像会在打包后自动校验。

### 测试

`check` 在临时目录启动独立引擎并做读写测试，另可用 `USQUE_READ_ONLY_SOCKET` 指向已有引擎做只读检查。`preview` 只依赖 macOS 开发工具，使用演示数据生成截图，不读取账号或网络状态。

默认测试要求引擎处于未连接状态。如果已确认本机后台服务仍待恢复，可运行 `USQUE_TEST_EXPECT_RECOVERY=1 ./build.sh check`，验证启动和接管时均准确报告 `MACOS_AGENT_RECOVERY_UNCONFIRMED` 且没有启用监听。此检查不会修复后台服务。

IPC 字段定义见 [control.proto](../../proto/usque/v1/control.proto)。更新引擎时同步检查 Engine、Wire、Store、Enrollment 中的字段映射和能力标志。
