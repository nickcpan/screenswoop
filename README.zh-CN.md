# 随屏 ScreenSwoop · Mac 远程桌面

[English](README.md) · **[下载 Mac 版 ScreenSwoop Direct（v0.0.3）](https://github.com/nickcpan/screenswoop/releases/download/v0.0.3/ScreenSwoop-0.0.3.dmg)** · [构建 iPhone / iPad 预览版](mobile/README.md#build-the-preview) · [设置被控 Mac](#设置被控-mac)

随屏是一款苹果原生远程桌面应用，可以用 iPhone、iPad 或另一台 Mac 控制 Mac。Mac 桌面能跟着手里的屏幕转向，远端应用也能用上你身边的麦克风和摄像头。源码公开，可自行编译。局域网、VPN 和自建中继连接都无需订阅。

## 转动屏幕，Mac 桌面跟着变

读网页读到一半，把 iPhone 横过来，浏览器仍停在同一页，旁边还能放下另一个窗口。「适应窗口」会在支持此功能的 Mac 上创建虚拟显示器，让桌面的分辨率跟随手里屏幕的宽高变化。

<p align="center">
  <img src="docs/images/fit-iphone-rotation.gif" width="780" alt="iPhone 从竖屏转到横屏，远端 Mac 桌面随之变宽，浏览器旁露出了另一个窗口">
</p>

**同一页内容，在 iPad 上是什么样？** 竖屏时，浏览器几乎占满桌面。横屏后，可以一边看网页，一边在访达里找文件。点开截图可查看大图，也可以[观看 iPad 旋转过程](docs/images/fit-ipad-rotation.gif)。

<p align="center">
  <a href="docs/images/fit-ipad-portrait.webp"><img src="docs/images/fit-ipad-portrait.webp" width="28%" alt="iPad 竖屏，Mac 浏览器以窄长窗口显示项目说明"></a>
  <a href="docs/images/fit-ipad-landscape.webp"><img src="docs/images/fit-ipad-landscape.webp" width="66%" alt="iPad 横屏，左侧是访达，右侧浏览器仍显示同一份项目说明"></a>
</p>

在支持的 Mac 上，「适应窗口」默认开启。在「会话控制」里可以调大文字，或切回 Mac 的实体显示器。用另一台 Mac 连接时，拖动会话窗口边缘，远程桌面也会跟着调整。[查看 iPhone 上的显示设置](docs/images/fit-iphone-controls.webp)

## 在被控 Mac 的应用中使用本机麦克风或摄像头

用 iPad 连回 Mac 开会时，可以对着 iPad 讲话，也可以切到后置摄像头，把桌上的东西拍给对方看。iPhone 或另一台 Mac 也能为远端应用提供麦克风和摄像头。

1. 在被控 Mac 上，将 **ScreenSwoop Direct** 拖入「应用程序」。在「设置 → 权限」中按需开启「客户端麦克风」或「客户端摄像头」，然后按提示安装麦克风驱动或批准摄像头扩展。
2. 在控制端的会话工具栏点按麦克风或摄像头，即可共享。每次连接时两项都默认关闭。
3. 在远端 Mac 应用的输入菜单里选择 **ScreenSwoop Microphone** 和 **ScreenSwoop Camera**。也可以打开 QuickTime Player 的「文件 → 新建影片录制」试用两者。远端应用读取对应输入时，控制端才开始采集。最后一个应用停止读取后，采集随之暂停。

两端请使用匹配的版本。摄像头使用 H.264，最高支持 720p、每秒 30 帧。[麦克风设置](docs/connecting.md#share-your-microphone) · [摄像头设置](docs/connecting.md#share-your-camera)

<details>
<summary>查看安装、权限和停用说明</summary>

- 控制端无需安装驱动。被控 Mac 安装或移除麦克风驱动时会短暂中断系统音频，请先结束通话和录音。
- 摄像头扩展需要在系统设置里批准。macOS 15 及以上版本在「相机扩展」中操作，macOS 14 在「隐私与安全性」中操作。本地开发构建还需要[配置签名和描述文件](docs/build-and-release.md#2-screenswoop-direct-developer-id--notarization)。
- 被控端的权限变更对当前连接即时生效。控制端工具栏中的斜线表示共享已关闭，橙色轮廓表示等候远端应用读取，红色实心图标表示正在采集。打开预览或麦克风电平表也会触发采集。
- 可以在会话工具栏随时停止共享。断开连接、被控 Mac 锁屏或移动端进入后台时也会停止共享。要移除驱动或停用扩展，请打开被控 Mac「设置 → 权限」中对应设备旁的「…」菜单。

</details>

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

<p align="center">
  <img src="docs/images/screenswoop-mac-zh-CN.png" width="620" alt="随屏 macOS 版的快速连接和已保存的 Mac 列表，可通过局域网 IP 地址或设备 ID 连接">
</p>

在 Mac 上，每台被控 Mac 都有独立的会话窗口，可以同时连接多台 Mac。再次连接已保存的 Mac 时，随屏会恢复上次的窗口大小和位置。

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

可以。在会话的显示器菜单里选择实体显示器即可。如果希望远程桌面跟随窗口大小或 iPhone、iPad 的横竖屏变化，在支持此功能的 Mac 上切回「适应窗口」。

## 源码与许可

随屏采用 [ScreenSwoop Community License 1.0](LICENSE)。你可以审阅和修改源码、分享源码分支、编译自用，也可以为自己、家人或组织内部搭建私有中继。公开分发安装包（包括免费上架）、基于代码对外推出商业产品或为第三方运营托管服务，需要另行授权。

[许可常见问题](docs/licensing.md) · [贡献指南](CONTRIBUTING.md) · [项目架构](docs/distribution-architecture.md) · [构建与测试](docs/build-and-release.md) · [App Store 审核说明](docs/app-store-compliance.md) · [中继服务器](relay/README.md)
