# 随屏 ScreenSwoop · 用 iPad、iPhone 或另一台 Mac 远程控制 Mac

[English](README.md) · **[下载 Mac 版 ScreenSwoop Direct（v0.0.1）](https://github.com/nickcpan/screenswoop/releases/download/v0.0.1/ScreenSwoop-0.0.1.dmg)** · [设置被控 Mac](#设置被控-mac) · [最新版本](https://github.com/nickcpan/screenswoop/releases/latest)

**随屏（ScreenSwoop）是一款苹果原生远程桌面应用，可以用 iPad、iPhone 或另一台 Mac 远程控制 Mac。** 在家可以通过局域网直连，出门后可以用 VPN 或自建中继服务器。源码公开，支持自行审阅、编译和部署。

**iPad 转个方向，Mac 桌面也跟着变。** 竖屏读文档，横过来多看几列表格。开启「适应窗口」后，旋转 iPad 或在另一台 Mac 上调整窗口大小，远程桌面都会自动适应新的尺寸。

<p align="center">
  <img src="docs/images/screenswoop-mac-zh-CN.png" width="620" alt="随屏 macOS 版的快速连接和已保存的 Mac 列表，可通过局域网 IP 地址或设备 ID 连接">
</p>

## 用随屏可以做什么？

- **在 iPad 或 iPhone 上用 Mac 应用。** 轻点一下相当于单击，长按可打开右键菜单，双指滑动即可滚动页面。可以用屏幕键盘输入，也可以接上键盘和鼠标。
- **出门也能连回家里的 Mac mini。** 为无人值守访问设置固定连接密码，把常用的 Mac 加入收藏。是否把密码存进钥匙串，由你单独决定。
- **在两台 Mac 之间传资料。** 在一台 Mac 上复制文字，到另一台上粘贴。被控端允许时，还可以传文件、听到远程 Mac 的声音。
- **帮家人解决 Mac 上的问题。** 让家人用临时密码共享屏幕，先一起看看问题出在哪。需要代为操作时，再开启键盘和鼠标控制。结束后可以关闭传入连接。

## 设置被控 Mac

在需要远程访问的 Mac 上安装 **ScreenSwoop Direct**。Direct 也能连接其他 Mac。Mac App Store 版、iPhone 版和 iPad 版仅用于控制其他 Mac。

[最新版安装包](https://github.com/nickcpan/screenswoop/releases/latest)适用于 Apple 芯片和 Intel 机型，需要 macOS 14 或更高版本。打开 DMG，将 **ScreenSwoop** 拖到「应用程序」文件夹，再从那里启动。Direct 默认会自动检查更新。

[安装帮助](docs/connecting.md#install-screenswoop-direct) · [从源码构建 Mac 版](docs/build-and-release.md#try-the-preview) · [体验 iPhone 和 iPad 预览版](mobile/README.md#build-the-preview)

首次连接，建议让两台设备接入同一个 Wi-Fi。

1. **在被控 Mac 上**打开「共享此 Mac」，允许「屏幕录制」以共享画面。需要远程操作时，再开启「辅助功能与输入」。
2. 打开「允许传入连接」，保持「IP 直连」开启。记下「局域网连接」下的 IP 地址和页面上的临时密码。如果已设置无人值守访问，请使用固定连接密码。
3. **在 iPad、iPhone 或另一台 Mac 上**打开随屏，输入刚才的 IP 地址和连接密码，选择「连接」。

[更多连接方式和常见故障](docs/connecting.md) · [iPad 和 iPhone 手势说明](mobile/README.md#connect-to-a-mac)

## 常见问题

### 使用随屏需要订阅吗？

局域网直连、VPN 和自建中继都无需订阅。个人、家庭和企业内部可以免费编译自用。官方 iPhone 和 iPad 版计划采用一次性买断制。想省去搭建和维护服务器的步骤，还可以在官方托管中继服务上线后，通过应用内订阅单独选购。

### 没有互联网也能远程控制 Mac 吗？

可以。只要两台设备在同一局域网内且能互相访问，就能通过 IP 地址或主机名直连。在两端开启局域网发现，还能自动找到附近的 Mac。

### 在外面怎么连接家里的 Mac？

如果两台设备都加入了 Tailscale 等 VPN，可以直接输入 Mac 的 VPN 地址。也可以[自建随屏中继服务器](docs/connecting.md#connect-by-device-id)，在两端配置同一台中继服务器后，用 Mac 的设备 ID 和连接密码访问。中继会话采用端到端加密。

### 支持哪些设备？

随屏支持 **macOS 14 及以上版本**、**iPadOS 17 及以上版本**和 **iOS 17 及以上版本**。被控设备须为运行 ScreenSwoop Direct 的 Mac。

### 能看到 Mac 显示器上原来的画面吗？

可以。在会话的显示器菜单里选择实体显示器即可。如果希望远程桌面跟随窗口大小或 iPad 横竖屏变化，在支持此功能的 Mac 上切回「适应窗口」。

## 源码与许可

随屏采用 [ScreenSwoop Community License 1.0](LICENSE)。你可以审阅和修改源码、分享源码分支、编译自用，也可以为自己、家人或组织内部搭建私有中继。公开分发安装包（包括免费上架）、基于代码对外推出商业产品或为第三方运营托管服务，需要另行授权。

[许可常见问题](docs/licensing.md) · [贡献指南](CONTRIBUTING.md) · [项目架构](docs/distribution-architecture.md) · [构建与测试](docs/build-and-release.md) · [App Store 审核说明](docs/app-store-compliance.md) · [中继服务器](relay/README.md)
