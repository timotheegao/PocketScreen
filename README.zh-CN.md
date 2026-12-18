# PocketScreen

[English](README.md)

PocketScreen 是原生 iPhone 和 iPad 客户端，连接 macOS 自带的「屏幕共享」。Mac 端无需安装额外应用。

- **双模式渲染。** 兼容的 Mac 可通过高性能模式使用 HEVC/UDP，目标最高 60 fps。标准模式通过 TCP 传输 RFB 帧缓冲，在锁屏或媒体链路异常时可作为兼容路径。媒体配置发出后 2.6 秒仍未收到 UDP 包时，客户端会以标准模式重新连接，并记住该路线 5 分钟。可点按「重试高性能模式」重新探测。
- **局域网与 Tailscale。** 通过 Bonjour 发现 Mac，也可手动添加地址。同一台 Mac 可以保存局域网与 Tailscale 地址。自动模式优先尝试局域网，并可在认证前回退。
- **原生操作。** 支持触控板、直接触控、键盘快捷键、iPad 分屏及可调整大小的窗口。Mac 支持动态分辨率时可用「匹配窗口尺寸」。界面提供简体中文和英文。
- **本地凭据。** 可选择将 Mac 密码保存在当前设备的 Keychain 中。

- **Mac 音频和视频码率。** 高性能模式下，匹配窗口尺寸和物理原屏均可从顶栏开启 Mac 音频。标准模式不支持音频。使用 Tailscale、蜂窝网络、低数据模式或按流量计费的网络时，自动码率选择「省流稳定」。高性能模式下，总像素超过 3840 × 2160 的物理原屏也会自动选用该档。也可在「画面与连接」中手动选档。
- **5K 显示器。** macOS 可能将 5K 物理原屏限制在 30 fps。在兼容的 Mac 上，「匹配窗口尺寸」在全画质高性能模式下请求最高 60 fps 的 2× Retina 桌面，省流视频在 iPhone 和 iPad 上分别限制在 200 万和 370 万像素以内，标准模式的省流档则请求 1× 桌面以减少 TCP 流量。切换期间保留上一帧画面。
- **剪贴板与键盘。** 使用系统粘贴控件发送一段文字或一张静态图，也可主动获取 Mac 剪贴板。在前台查看桌面时，可选择自动接收 Mac 新复制的内容。硬件键盘可直接操作桌面，屏幕键盘提供五组快捷键。
- **锁屏与重连。** 在符合条件的加密连接上，可用面容 ID、触控 ID 或设备密码授权向识别出的 Mac 锁屏发送已存储的密码。保留手动唤醒、填入密码和回车。意外断线可在原页重新连接。

## 系统要求

- iPhone 或 iPad 运行 iOS 或 iPadOS 18 及以上。
- Mac 开启「屏幕共享」。Apple 高性能模式要求 Apple 芯片及 macOS Sonoma 14 或更高版本，实际模式取决于服务端能力和网络。 [Apple 屏幕共享指南](https://support.apple.com/zh-cn/guide/mac-help/mh14066/mac)
- 从源码构建需要安装 Xcode 27.2 和 iOS 模拟器运行时。修改工程描述时使用 XcodeGen 2.45.4。

## 连接 Mac

1. 在 Mac 上打开 **系统设置 → 通用 → 共享**。如已开启「远程管理」，请先关闭，再开启「屏幕共享」，并在详情中选择允许连接的 Mac 账户。 [Apple 设置指南](https://support.apple.com/zh-cn/guide/mac-help/mh11848/mac)
2. 在同一个 Wi‑Fi 或局域网中，允许 PocketScreen 使用本地网络，再从「局域网发现」选中 Mac，也可以手动输入局域网地址。屏幕共享默认使用 TCP 5900。
3. 通过 Tailscale 连接时，让两台设备加入同一 tailnet 并允许访问该 Mac，然后填写 Mac 的 Tailscale IP 或 MagicDNS 名称。 [MagicDNS 文档](https://tailscale.com/docs/features/magicdns)
4. 使用允许访问的 Mac 账户登录。远程锁屏时，通过工具栏的「解锁」面板唤醒屏幕，点选 Mac 密码框，再填入密码并发送回车。

## 从源码构建和测试

打开 `PocketScreen.xcodeproj`，选择共享的 **PocketScreen** scheme 和任一 iPhone 或 iPad 模拟器，点击 **Run**。仓库已包含工程和依赖锁文件，SwiftPM 会在首次构建时获取锁定的依赖。

可用 `xcrun simctl list devices available` 查看模拟器。以下命令运行所有单元与回环集成测试。去掉 `-only-testing` 参数即可包含 UI 测试。

```sh
xcodebuild -project PocketScreen.xcodeproj -scheme PocketScreen \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro' \
  -onlyUsePackageVersionsFromResolvedFile -only-testing:PocketScreenTests test
```

### 自签名安装到自己的 iPhone 或 iPad

1. 将 `Config/Local.xcconfig.example` 复制为 `Config/Local.xcconfig`。Git 会忽略本地文件。
2. 将 `DEVELOPMENT_TEAM` 设为自己的 Apple Developer Team ID，将 `POCKETSCREEN_BUNDLE_IDENTIFIER` 设为应用的 Bundle ID，例如 `com.example.PocketScreen`。
3. 在 Xcode 中添加 Apple 账户，按提示在设备上启用开发者模式，选择设备后点击 **Run**。Xcode 会自动管理签名。

覆盖安装时，沿用原应用的 Team ID、Bundle ID 和应用标识前缀。在原应用上直接安装更新，保留应用容器及访问已保存密码的权限。 [Apple 应用标识前缀说明](https://developer.apple.com/library/archive/technotes/tn2311/_index.html)

## 架构

| 路径 | 职责 |
| --- | --- |
| `PocketScreen/Hosts`、`Discovery`、`Credentials` | Mac 配置、Bonjour 发现与 Keychain 存储 |
| `PocketScreen/Session`、`Remote` | 路由选择、RFB 预检、会话恢复、渲染与输入 |
| `PocketScreen/Resources` | 应用元数据、图标、翻译与离线许可文本 |
| `Vendor/rootshell-vnc` | 带本地补丁的 Swift/C RFB 客户端、Apple 屏幕共享传输与渲染器 |
| `PocketScreenTests`、`PocketScreenUITests` | 单元测试、回环集成测试与基于夹具的 UI 测试 |
| `Config`、`project.yml` | Xcode 签名设置和 XcodeGen 工程描述 |

实现细节见[架构说明](Docs/Architecture.md)和[双模会话与输入接口](Docs/DualModeSession.md)。

## 隐私与安全

PocketScreen 通过选择的网络路线连接 Mac，项目本身没有中转服务。Tailscale 自行管理传输，节点无法直连时可能使用加密中继。 [Tailscale 中继文档](https://tailscale.com/docs/reference/derp-servers)

主机信息保存在 App 本地容器。选择「记住密码」后，密码保存在仅限当前设备、解锁后可访问的 Keychain。屏幕共享内容的加密取决于与 Mac 的协商结果。请使用可信的局域网或 tailnet，避免将 TCP 5900 暴露到公网。

## 致谢与许可

PocketScreen 使用经修改的 [rootshell-vnc v0.1.52](https://github.com/kitknox/rootshell-vnc/tree/93d900fdebafef20239df732f0a72cb071b29796)，感谢 Rootshell LLC 和 Kit Knox。依赖版本及条款见[第三方许可](THIRD_PARTY_NOTICES.md)，也可在 App 内通过 **连接帮助 → 关于 PocketScreen → 开源许可** 离线查看。

PocketScreen 自有代码、文档和原创图标采用 Apache-2.0 许可。版权所有 © 2026 timotheegao。第三方组件沿用上游许可。 [许可证](LICENSE) · [版权声明](NOTICE) · [源码仓库](https://github.com/timotheegao/PocketScreen)
