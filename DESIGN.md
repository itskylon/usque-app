# Usque Native 运行概览

## Source of truth
2026-12-25 · macOS 运行概览和偏好设置。依据用户的浅色窗口截图、README.md，以及 apps/usque_native 下的 Sources/Window.swift、DashboardCards.swift、MonitorCards.swift、RequestMonitor.swift、RouteMap.swift 和 Resources/Usque.svg、RouteAtlas.json。偏好设置对应 Sources/Pages.swift。

## Brand
保留 Usque 星轨标志和原生窗口控制。主色用蓝，绿色仅指示成功。保留可核实的隧道信息，避免装饰性状态、虚构中继和大块饱和底色。

## Product goals
用户第一眼能识别 WARP 连接、出口、速率和延迟，第二眼能定位请求、DNS 和代理端口。保留连接与流量并排。预览使用样例数据，不能控制本机。

## Personas and jobs
在 Mac 上同时使用 WARP 与其他代理的人需要区分隧道状态、单次请求出口和本机监听状态。

## Information architecture
保留监控、代理、系统管理三组和十二个入口。标题栏只显示一次账号。连接和流量在首行，会话数据在中间，近期请求与网络环境在下方。保留网站耗时切换、快捷操作和详情入口。

## Design principles
首屏突出状态，数据对齐，弱化边框。位置授权不足时隐藏起点与弧线。示意路径仅连接已知地点，不推断中间跳点。任何入口都不能暗示全机流量已走 WARP。

## Visual language
使用系统中文与 SF 字体，数字等宽。按 4 点递增间距，内容边距 20–24 点，卡间 12–16 点，圆角 14–18 点。浅色使用近白冷灰，深色使用石墨色。下载蓝色，上传紫色。概览地图复用本地海岸线，仅当定位结果与本次出口 IP 匹配时显示出口标记。

## Components
Shell 管理侧栏和工具栏；ConnectionCard 复用 RouteProjection 和路线信息。流量图、站点耗时、DNS 与连接详情沿用对应组件。概览只展示近期请求摘要，详情仍由 RequestsPage 管理。

## Accessibility
目标 WCAG AA。名称配合图标，状态有文字，保留键盘焦点、VoiceOver 标签、系统减弱动态效果和提高对比度。地图同时提供文字摘要。

## Responsive behavior
原生沿用 1100 和 800 点断点，依次为完整侧栏、图标栏和可展开抽屉。最窄 640 点时卡片上下排列。长域名中间省略，保留完整辅助说明。概览可用宽度达到 1280 点时，下半区分三列。偏好设置在可用宽度达到 1070 点时左侧放通用和 MCP，右侧放网络。较窄窗口下各组纵向排列。

## Interaction states
连接中禁用重复操作。断开时停止动效并显示连接入口。暂无数据用短横线或空状态。失败保留重试和诊断入口，慢速或离线时标出最后更新时间。未监听的端口不可复制。

## Content voice
使用现有四字导航。明确区分本次流量与全机数据，区分估算出口和实测请求。标签与单位紧邻。

## Implementation constraints
沿用 SwiftUI、AppKit、Rust、现有五语资源和 macOS 13 基线。缓存静态地图，避免后台重绘。验证三档宽度、双主题和长文本。使用隔离预览数据检查界面。

## Open questions
网站耗时与最近请求同时显示，初始排行按域名展示。
