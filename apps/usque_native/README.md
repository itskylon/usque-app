# Usque Native · KnWork

面向 Apple Silicon 的 macOS 客户端，部署目标为 macOS 13。AppKit 管理应用生命周期、窗口和状态栏，SwiftUI 绘制主界面。使用同一份 0.4.0 Rust 引擎，隧道和 Zero Trust 注册逻辑均保留在 Rust 中，概览的网络测量由原生客户端发起。

## 运行

打开 Usque Native.app。原版 Usque 在运行时，原生版复用同一用户的引擎。此时从原生版断开连接或修改配置也会影响原版。单独退出原生版会保留借用的引擎。原版退出后，原生版会自动尝试接手一次，不主动重连网络。如仍显示引擎不可用，可按 ⌘R 重新加载。

原生版独立启动时优先复用与随包二进制完全一致的已安装服务组件，否则使用包内引擎。独立引擎读取 ~/Library/Application Support/Usque/config.json。关闭窗口后可通过菜单栏重新打开，⌘Q 退出。要主动断开持久连接，请先点「断开」。

- 菜单栏 Usque 图标右下角的实心圆表示已连接，空心圆表示未连接。点击图标可查看每秒更新的下载（↓）和上传（↑）速率。
- 概览显示实时状态、60 秒流量、会话累计和监听地址。侧栏圆点反映实际运行状态，开关反映保存的偏好。
- 账号配置支持检查注册状态、切换、重命名和删除。点击非当前账号右侧的垃圾桶，核对账号名后确认删除。删除会移除两个客户端共用的本机账号和凭据，并可能解绑付费许可证。至少保留一个账号。首次注册先检查状态，已有账号可点「添加 Zero Trust 账号」。在系统认证窗口完成登录。
- 代理页修改 HTTP 和 SOCKS5 端口时保留原有地址。系统代理需要打开 HTTP。
- 企业 DNS 自动适配。Zero Trust 账号使用默认远端 DNS 且未开启链式代理时，连接时会读取当前设备的组织策略。设备和组织匹配后，Usque 在 WARP 隧道内通过 Cloudflare Gateway 的 DNS over HTTPS 解析域名。已有账号重连即可生效。SOCKS5 客户端需要把域名交给 Usque 解析，例如使用 `socks5h`。
- 自动获取的 DNS 仅用于本次连接，不写入共享配置。普通账号和手动指定的 DNS 保持原样。策略缺失、校验失败或获取超过 3 秒时沿用原来的远端 DNS，部分内网域名可能无法访问。启用企业 DNS 后，单次查询失败不会改用公共 DNS 重试。
- 分流规则支持添加和删除域名及 CIDR 规则，作用于 Usque 全部账号。不会写入 Surge。
- 诊断支持运行和取消标准检查。设置支持界面语言、外观、传输协议、IP 策略、MTU、自动连接和 Kill Switch。

若出现 `MACOS_AGENT_RECOVERY_UNCONFIRMED`，可在横幅点击「恢复网络」，由引擎重新检查并清理上一次连接的网络设置。恢复成功后再点「连接」。若仍失败，使用原版「设置 → macOS 后台服务」检查和修复服务。勿手动删除系统服务的状态目录。代理模式下「重试」仅尝试建立连接，SOCKS5 可用也不能证明系统清理已完成。

高级场景、订阅、链式出口导入、后台服务维护和高级 DNS 编辑等仍使用原版。TUN 取决于现有 macOS 后台服务和引擎能力。此包不安装系统服务。

## 网站访问耗时与网络环境

在概览点「＋」管理最多 10 个测试地址，可为同一网站分别添加系统网络和 Usque-WARP 两条记录。只添加适合定期访问的 HTTPS 地址。网址和测速路径保存在本机偏好中，请勿填写带有敏感信息的路径。点一行可查看 HTTP 状态、可用的 DNS、TCP、TLS 耗时和最近 20 次结果。历史只保留在内存中。

- 默认在概览可见时每 60 秒刷新，可选手动、30 秒或 300 秒。预设网站为 Apple 开发者、Cloudflare、Wikipedia、GitHub 和 ChatGPT，Wikipedia 使用 Usque-WARP。可以修改或删除预设。
- 测试使用独立的 HTTPS HEAD 请求，包含连接建立到首字节的时间，不加载网页内容、不携带浏览器 Cookie、不跟随跳转。HTTP 错误也有响应时间，图中用红色显示。经代理时，无法区分远端 DNS 和 TCP 耗时的字段显示为「—」。
- 系统网络遵循 macOS 的网络设置。Surge 以规则模式运行且本机命令行可用时，对站点根地址额外显示规则预测，标记为「预计」或「≈」。它不能证明实际出口。Usque-WARP 只使用引擎报告的活动 127.0.0.1 代理，优先 HTTP，其次 SOCKS5。没有可用代理就不发起该项测试。
- 「出站模式」随 Usque 引擎的实时状态更新，优先显示已生效的虚拟网卡和系统代理。仅使用本地代理时显示 SOCKS5、HTTP 或两者。断开和重连期间显示当前连接状态，已连接但没有活动服务时显示「—」。Surge 的规则预测只用于网站访问耗时。
- 网络环境使用当前物理接口地址，Wi‑Fi 名称以系统允许读取的内容为准。网关测量为 ICMP 往返时间，外网测量为系统网络访问 www.cloudflare.com 的首字节时间，独立于可编辑的网站列表。两者不能相减来计算某段线路延迟。
- WARP RTT 和区间丢包率来自当前 Rust 隧道。无有效样本、采样过期、断开连接或协议不支持时显示「—」。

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

IPC 字段定义见 [control.proto](../../proto/usque/v1/control.proto)。更新引擎时同步检查 Engine、Wire、Store、Enrollment 和 Monitor 中的字段映射和能力标志。
