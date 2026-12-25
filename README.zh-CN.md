<p align="center">
  <img src="apps/usque_native/Resources/Usque.svg" width="116" alt="Usque Native 图标">
</p>
<h1 align="center">Usque Native</h1>
<p align="center">
  为 macOS 打造的 Cloudflare® WARP® 与 Zero Trust 客户端<br>
  SwiftUI + AppKit · Rust MASQUE 引擎 · Apple 芯片 · macOS 13 及以上
</p>
<p align="center">
  <a href="README.md">English</a> ·
  <a href="#构建与运行">构建与运行</a> ·
  <a href="#搭配-surge">搭配 Surge</a> ·
  <a href="apps/usque_native/README.md">开发指南</a>
</p>

![Usque Native 概览，连接与流量并排显示，使用演示数据](assets/screenshots/usque-native-macos.jpg)

在同一窗口查看当前账号、出口地区和最近 60 秒的流量。从「运行概览」复制本地代理地址，或在菜单栏控制连接。上图使用演示数据。

打开[网络洞察](apps/usque_native/README.md#网络洞察)，可按账号查看本次、今天、近 7 天和本月的用量。历史在本机保留 90 天。离线地图按连接显示本机、WARP 接入、已连接的链式代理和会话出口，还可以检测网站。地点按来源标注，虚线表示路径未知。目标 IP 定位默认关闭。

授权后，每次进入此页面时 Usque 会向 macOS 请求一次定位，在本机离线匹配起点城市，不保存坐标。定位失败时，点击「本机」里的「用 IP 估算」才会通过系统网络向 ip.sb 查询公网 IP 所在城市。代理可能影响估算结果。也可以手动选择城市或隐藏起点。

界面默认按 macOS 的首选语言列表匹配。在「偏好设置 → 通用 → 语言」可切换简体中文、繁体中文、英语、日语和韩语。选择会在本机保存，切换立即生效，无需重新连接。首选语言均不支持时使用英语。

## 构建与运行

本仓库主推 macOS 原生版。请先安装 Xcode 命令行工具、Rustup 和 CMake。[Rust 工具链版本](rust-toolchain.toml)随仓库固定。脚本默认从源码编译 Rust 引擎和配套服务组件，无需安装 Flutter。

```sh
git clone https://github.com/itskylon/usque-app.git
cd usque-app/apps/usque_native
./build.sh app
open "build/Usque Native.app"
```

运行 `./build.sh dmg` 可在 `build/` 下生成磁盘映像。本地构建采用临时签名，未经 Apple 公证。仓库原有的多平台发布流程仍打包 Flutter 客户端。

**升级 KnWork 时**，建议从源码构建配套引擎。若已安装的可信版本包含流量历史和网站路径检测接口，可按下方命令复用它的引擎和服务组件。复用早期 0.4.0 引擎会缺少这些功能。

```sh
USQUE_APP="/Applications/Usque Native.app" ./build.sh app
```

对于仅提供 IPv4 入口的 Zero Trust 组织，Usque 会校验组织身份和对端公钥，使用 Cloudflare 注册响应中的公网 IPv4 地址。入口变更后重新登录该组织即可更新，无需重新编译。

## 首次连接

1. 打开「账号配置」，点「检查注册状态」。两个 Mac 客户端共用账号配置，也可能共用运行中的引擎。切换账号、断开连接可能同时影响两端。
2. 新用户按提示注册，已有账号可点「添加 Zero Trust 账号」。输入组织名，在系统认证窗口完成登录。请勿分享登录回调链接。
3. 在「代理设置」启用需要的本地代理，回到「运行概览」点「连接」。确认地址旁显示「监听中」后，再配置需要使用代理的应用。

[Zero Trust 注册](docs/ZERO_TRUST_EXPERIMENTAL.md)仍属实验功能。原生版不会安装 macOS 特权后台服务。虚拟网卡和 Kill Switch 的可用性取决于已安装的服务及引擎能力。

## 搭配 Surge

由 Surge 接管系统流量和分流。Usque 启用 SOCKS5，选择空闲的本机端口，例如 `127.0.0.1:1088`，关闭 Usque 的系统代理、虚拟网卡和 Kill Switch。在 Surge 已有的 `[Proxy]` 段加入下列节点，再将需要经过 WARP 的规则指向它。

```ini
Usque-WARP = socks5, 127.0.0.1, 1088
```

Usque 不会改写 Surge 配置。下面的命令单独验证 SOCKS5，返回 `warp=on` 表示这次请求经过 WARP。

```sh
curl --noproxy "" --proxy socks5h://127.0.0.1:1088 --max-time 15 \
  https://www.cloudflare.com/cdn-cgi/trace | grep -E '^(warp|gateway|loc)='
```

## 项目资料

- [原生版开发指南](apps/usque_native/README.md) · [引擎通信协议](proto/usque/v1/control.proto) · [贡献指南](CONTRIBUTING.md)
- [原多平台客户端说明](https://github.com/itskylon/usque-app/blob/c3257c4cf035cb4dd88a5b9fbc253ad10496bd7b/README.zh-CN.md) · [Usque 上游项目](https://github.com/GeorgeXie2333/usque-app) · [MIT 许可](LICENSE.md)

本项目独立维护，未经 Cloudflare, Inc. 赞助或背书。Cloudflare 和 WARP 商标归 Cloudflare, Inc. 所有。
