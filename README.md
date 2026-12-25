<p align="center">
  <img src="apps/usque_native/Resources/Usque.svg" width="116" alt="Usque Native logo">
</p>
<h1 align="center">Usque Native</h1>
<p align="center">
  A native macOS client for Cloudflare® WARP® and Zero Trust.<br>
  SwiftUI and AppKit on Apple silicon · Rust MASQUE engine · macOS 13+
</p>
<p align="center">
  <a href="README.zh-CN.md">简体中文</a> ·
  <a href="#build-on-mac">Build on Mac</a> ·
  <a href="#use-with-surge">Use with Surge</a> ·
  <a href="apps/usque_native/README.md">开发指南</a>
</p>

![Usque Native showing connection status and traffic side by side, with sample data](assets/screenshots/usque-native-macos.jpg)

Check the active account, exit region and traffic over the last minute in one window. Copy a local proxy address from the dashboard or reconnect from the menu bar. The screenshot uses fixture data.

Open **Network Insights** to see usage for this session, today, the last seven days or this month. The engine keeps 90 days of totals per account on this Mac. The offline map shows the starting city, WARP entry, any active proxy chain and session exit. Select a site to test it over the current connection. Dashed segments indicate unknown paths. Target IP geolocation is off by default.

With your permission, Usque asks macOS for one location fix when you open this page and matches the city offline. It does not save coordinates. If location is unavailable, click the Mac node and choose **Estimate by IP** to query ip.sb over the system network. A proxy can affect the estimate. You can also select a city manually or hide the starting point.

Usque follows your macOS language preferences by default. Choose **Settings → General → Language** to switch between English, Simplified Chinese, Traditional Chinese, Japanese and Korean. The choice is saved locally and takes effect without reconnecting. If no preferred language is supported, the interface uses English.

## Build on Mac

This fork focuses on the native Mac client. Build it from source with Xcode Command Line Tools, Rust via rustup (see [rust-toolchain.toml](rust-toolchain.toml)) and CMake. The script builds the Rust engine and helper from this checkout. Flutter is optional.

```sh
git clone https://github.com/itskylon/usque-app.git
cd usque-app/apps/usque_native
./build.sh app
open "build/Usque Native.app"
```

Run `./build.sh dmg` to create a disk image in `build/`. Local builds are ad hoc signed and have no Apple notarization. The existing cross-platform release workflow packages the Flutter client separately.

**Upgrading a KnWork installation?** Build the matching engine from this checkout. Use the command below only if your trusted installation already supports traffic history and session website checks. Earlier 0.4.0 engines lack these features.

```sh
USQUE_APP="/Applications/Usque Native.app" ./build.sh app
```

For IPv4-only Zero Trust, Usque uses the public IPv4 address returned by Cloudflare after verifying the organization and the peer's public key. If the address changes, sign in to the organization again to update it without rebuilding.

## Connect

1. Open **Accounts** and select **Check enrollment**. Both Mac clients share account settings and may share a running engine. Changing an account or disconnecting can affect both.
2. For a new Zero Trust account, follow the enrollment prompt or select **Add Zero Trust account**. Enter your team name and sign in through the system authentication window. Keep the callback URL private.
3. Enable the desired listener under **Proxy Settings**, then choose **Connect** in **Overview**. Confirm **Listening** beside the address before configuring another app.

[Zero Trust enrollment](docs/ZERO_TRUST_EXPERIMENTAL.md) is experimental. This client does not install the privileged macOS service. Virtual network mode and Kill Switch depend on that service and the engine's capabilities.

## Use with Surge

For rule-based routing, let Surge handle system traffic. Enable SOCKS5 in Usque and choose a free loopback port, for example `127.0.0.1:1088`. Leave Usque's system proxy, virtual network interface and Kill Switch off. Add the following entry to Surge's existing `[Proxy]` section and select it for the rules you want to route.

```ini
Usque-WARP = socks5, 127.0.0.1, 1088
```

Usque does not edit Surge profiles. To test just the SOCKS5 endpoint, run the command below. A result of `warp=on` confirms WARP for this request.

```sh
curl --noproxy "" --proxy socks5h://127.0.0.1:1088 --max-time 15 \
  https://www.cloudflare.com/cdn-cgi/trace | grep -E '^(warp|gateway|loc)='
```

## Project

- [Native client guide](apps/usque_native/README.md) · [IPC contract](proto/usque/v1/control.proto) · [Contributing](CONTRIBUTING.md)
- [Original cross-platform documentation](https://github.com/itskylon/usque-app/blob/c3257c4cf035cb4dd88a5b9fbc253ad10496bd7b/README.md) · [Upstream Usque](https://github.com/GeorgeXie2333/usque-app) · [MIT license](LICENSE.md)

Independent fork. Cloudflare, Inc. does not sponsor or endorse this project. Cloudflare and WARP are trademarks of Cloudflare, Inc.
