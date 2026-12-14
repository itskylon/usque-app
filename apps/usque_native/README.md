# Usque Native · KnWork

面向 Apple Silicon 的 macOS 客户端，部署目标为 macOS 13。AppKit 管理应用生命周期、窗口和状态栏，SwiftUI 绘制主界面。使用同一份 0.4.0 Rust 引擎，网络实现和 Zero Trust 注册逻辑均保留在 Rust 中。

## 运行

打开 Usque Native.app。原版 Usque 在运行时，原生版复用同一用户的引擎。此时从原生版断开连接或修改配置也会影响原版。单独退出原生版会保留借用的引擎。原版退出后，原生版会自动尝试接手一次，不主动重连网络。如仍显示引擎不可用，可按 ⌘R 重新加载。

原生版独立启动时优先复用与随包二进制完全一致的已安装服务组件，否则使用包内引擎。独立引擎读取 ~/Library/Application Support/Usque/config.json。关闭窗口后可通过菜单栏重新打开，⌘Q 退出。要主动断开持久连接，请先点「断开」。

- 概览显示实时状态、60 秒流量、会话累计和监听地址。侧栏圆点反映实际运行状态，开关反映保存的偏好。
- 账号配置支持检查注册状态、切换和重命名。首次注册先检查状态，已有账号可点「添加 Zero Trust 账号」。在系统认证窗口完成登录。
- 代理页修改 HTTP 和 SOCKS5 端口时保留原有地址。系统代理需要打开 HTTP。
- 分流规则支持添加和删除域名及 CIDR 规则，作用于 Usque 全部账号。不会写入 Surge。
- 诊断支持运行和取消标准检查。设置支持外观、传输协议、IP 策略、MTU、自动连接和 Kill Switch。

高级场景、订阅、链式出口导入、后台服务维护和高级 DNS 编辑等仍使用原版。TUN 取决于现有 macOS 后台服务和引擎能力。此包不安装系统服务。

## 编译与验证

安装 Swift 命令行工具。默认从 /Applications/Usque KnWork 0.4.0.app 获取签名的引擎、配套 agent 和图标。也可以通过 USQUE_APP 指定可信的同版本 .app 路径。构建脚本会校验签名和拷贝前后的二进制一致性，产物使用本地临时签名，未经 Apple 公证。

```sh
./build.sh check
./build.sh preview
./build.sh app
./build.sh dmg
```

默认输出目录为 build，可用 OUTPUT_DIR 覆盖。check 在临时目录启动独立引擎并做读写测试，另可用 USQUE_READ_ONLY_SOCKET 指向已有引擎做只读检查。preview 用独立编译的测试数据渲染，不读取账号或网络状态。

默认测试要求引擎处于未连接状态。如果已确认本机后台服务仍待恢复，可运行 `USQUE_TEST_EXPECT_RECOVERY=1 ./build.sh check`，验证启动和接管时均准确报告 `MACOS_AGENT_RECOVERY_UNCONFIRMED` 且没有启用监听。此检查不会修复后台服务。

IPC 字段定义见 [control.proto](../../proto/usque/v1/control.proto)。更新引擎时同步检查 Engine、Wire、Store、Enrollment 中的字段映射和能力标志。
