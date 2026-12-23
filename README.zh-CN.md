# 随屏 ScreenSwoop · 用 iPad、iPhone 或另一台 Mac 远程控制 Mac

[English](README.md) · **[下载 Mac 版 ScreenSwoop Direct（v0.0.2）](https://github.com/nickcpan/screenswoop/releases/download/v0.0.2/ScreenSwoop-0.0.2.dmg)** · [设置被控 Mac](#设置被控-mac) · [最新版本](https://github.com/nickcpan/screenswoop/releases/latest)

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

在 Mac 上，每台被控 Mac 都有独立的会话窗口，可以同时连接多台 Mac。再次连接已保存的 Mac 时，随屏会恢复上次的窗口大小和位置。

[更多连接方式和常见故障](docs/connecting.md) · [iPad 和 iPhone 手势说明](mobile/README.md#connect-to-a-mac)

## 在被控 Mac 的应用中使用本机麦克风或摄像头

只用于控制其他设备的 Mac、iPad 和 iPhone 无需安装驱动。在被控 Mac 上打开 DMG，将随屏直装版拖入「应用程序」。应用内含摄像头扩展和可选的麦克风安装器。两项权限默认关闭。

1. **麦克风**。在被控 Mac 的「设置 → 权限」中开启「客户端麦克风」。如需安装，请先结束通话和录音，再打开安装器。安装会短暂中断所有用户的音频。完成并关闭安装器后，随屏会在设备就绪时自动开启此权限。
2. **摄像头**。开启「客户端摄像头」，随屏会按需请求激活或更新内置摄像头扩展。如需批准，请在系统设置的「相机扩展」（macOS 14 为「隐私与安全性」）中允许 ScreenSwoop Camera。本地开发构建需配置[签名和描述文件](docs/build-and-release.md#2-screenswoop-direct-developer-id--notarization)才能包含该扩展。
3. **控制端**。被控 Mac 的这两项权限会即时生效，无需重新连接。在 Mac、iPhone 或 iPad 的会话工具栏中，点击麦克风或摄像头按钮即可开启共享，首次使用时按系统提示授权。带斜线表示关闭，橙色轮廓表示等待，红色实心图标表示正在采集。
4. **被控 Mac 的应用**。将音频或视频输入选为 **ScreenSwoop Microphone** 或 **ScreenSwoop Camera**。随屏不会更改默认输入设备。

请同时更新控制端和被控端。摄像头共享使用 H.264，最高支持 720p、每秒 30 帧。在 Mac 的会话控制面板中可选择麦克风和摄像头。iPhone 和 iPad 支持前后摄像头切换，采集音频时还可选择系统提供的麦克风输入。

要移除麦克风或停用摄像头扩展，请打开被控 Mac「设置 → 权限」中对应设备旁的「…」菜单。移除麦克风会短暂中断系统音频。

每次连接默认关闭共享。开启后，只有被控 Mac 上的应用读取对应的虚拟设备时，控制端才会打开本机麦克风或摄像头并发送音视频。最后一个应用停止读取后，控制端会关闭相应设备并进入等待状态。打开预览或麦克风电平表也可能触发采集。

点击工具栏中的相应图标即可停止共享，之后应用再打开设备也不会自动恢复。断开连接、被控 Mac 锁屏或移动端进入后台时也会停止共享。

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
