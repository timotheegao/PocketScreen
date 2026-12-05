# PocketScreen 双模会话与输入接口

PocketScreen 通过本地 Swift 包 `Vendor/rootshell-vnc` 引入 RFB 传输与双模渲染。上游版本、许可及本地修改范围见[第三方许可](../THIRD_PARTY_NOTICES.md)。其余 SwiftPM 版本由 `Package.resolved` 锁定。

## 连接、锁屏与恢复

- `MacProfile.performanceMode` 默认 `.autoHighPerformance`，`displaySizingMode` 默认 `.matchClient`。加载旧档案时只给缺失的新字段补默认值，保留主机 UUID、路线、端口、账号、Keychain 关联及上次连接信息。
- Auto 在 Apple 服务器上请求 adaptive、单显示器、60 fps，关闭远端音频。控制通道走 RFB TCP，成功的 High Performance 媒体协商使用 UDP。普通 RFB 对端可以直接提供 Standard 帧。显式 Standard 只提出 Standard 配置。Info.plist 开放 iPhone ProMotion 的高刷新率，视频帧率与触控采样率独立。
- v0.1.52 在收到媒体 offer 时设置 `isHighPerformanceMode`。UDP 明确报告不可用时，上游先尝试低带宽 HEVC，再在没有近期解码输出时回落 Standard，每步都可能替换 TCP 连接。PocketScreen 在媒体启动失败回调或前台等待完整画面超过 14 秒时可直接切 Standard。Standard 握手成功后若在前台 14 秒仍无可用画面，会话以超时结束。连续出图后突然静止，或有新输入、解码提交、丢包恢复门控却持续 4 秒没有新画面时，会请求关键帧；随后 8 秒仍无画面则回落 Standard。静止桌面对单次关键帧请求的响应不会触发下一轮探测。真实断链结束当前会话。认证选择与路由预检仅发生在初始连接流程，受控重连沿用原端点和安全策略。
- 配置重连先释放旧输送通道上的手势、鼠标按钮和按键，最多给写入 200 ms，然后退休旧连接。传输已经损坏时无法保证旧服务器收到了最后的释放，客户端仍清除本地状态。会话保留最后一张完整画面，输入代次立即递增。新传输交付完整画面后恢复输入。前台替换握手超时为 18 秒。主动断开、认证失败及握手超时均结束本次连接。
- Apple DisplayInfo2 标志可识别 LoginWindow 及其特殊锁屏会话。普通用户锁屏可以上报两个标志均为 false，底座还会在有限数量的完整画面上尝试识别密码提示。观察到锁屏就使用 Standard，并保留应用已有的唤醒、填入、发送回车三个独立动作。识别代码不会触发密码输入。
- 上游回落后保持 Standard。PocketScreen 只为锁屏引起的回落保留每个逻辑会话一次的自动升级机会。获知登录状态变化、用户发送回车或有效视口变化后，在需要调整的情况下，延迟 650 ms 检查画面，必要时隔 2 秒再检查一次。仅在远端菜单栏可辨认或用户在连接详情确认已进入桌面时才调整。明确的 LoginWindow 标志优先。UDP 回落后的重新尝试需要用户明确切换配置或建立新会话。
- 全屏、自动隐藏菜单栏、未覆盖的系统语言及静态锁屏无法提供可靠的正向视觉证据。没有新协议事件或本地输入时，另一个人从 Mac 本地解锁也可能没有可观察的状态变化。这些情况下保持现有显示配置，可在连接详情确认已进入桌面。视觉识别是基于画面的启发式判断。

## 画面、显示尺寸与坐标

`RemoteDesktopView` 的 Standard 实现把所选显示器的 IOSurface 裁剪到 CALayer。High Performance 的 VideoToolbox 解码器可以直接呈现单幅像素缓冲，多条带时由合成器输出完整表面，沿用色彩附件与 AVSampleBufferDisplayLayer。源视频携带 P3 标记时保留它，源视频的像素格式与色域由协商决定。PocketScreen 在同一个 UIKit 图层容器中定位这两种渲染器，只有新路径完成首帧后才原子替换图层。视频流重新协商时保留原图像直至替换。

`presentation.region` 是当前已呈现区域在 RFB 帧缓冲中的矩形。`framebufferSize` 返回它的尺寸。画布负责视口点到呈现区域局部像素的变换，`pointer` 和 `scroll` 接收局部像素，Session 负责钳位并加裁剪原点。缩放与平移只作用于展示层。位图的宽高与热点都按视口的点/帧缓冲像素比例换算。轮廓路径已以热点为原点，缩放时只应用一次变换。光标位置和形状更新独立于帧缓冲布局。

在 iPad 全屏、分屏及台前调度窗口中，`updateViewport(_:scene:)` 取本窗口安全区与实际画布的交集。键盘或解锁条出现时，从画布顶边算到窗口安全区底边，以保留常态目标。画面按比例适应可见区域，缩放后保留中心锚点。iPad 按窗口点数建立 2× 桌面，iPhone 沿用 1024×600 点工作区下限。两者按 8 点对齐，单轴最多 5120 像素，60 fps 面积预算为 3840×2160。

| iPad 画布示例（点） | Match Client（像素） | 相对 5120×2880 减少的像素 |
| --- | --- | --- |
| 11 英寸横屏 1210×762 | 2416×1520 | 75% |
| 11 英寸竖屏 834×1138 | 1664×2272 | 74% |
| 13 英寸横屏 1376×960 | 2752×1920 | 64% |
| 窄窗口 375×744 | 752×1488 | 92% |

实际窗口、安全区与栏高决定协商尺寸。窗口左上角的系统控制与模式胶囊分别保留点击区域。拖动边框时，只有对齐后的目标变化才重新检查桌面，最后一次获准的尺寸经过 120 ms 去抖再发送。表中的面积预算用于选择编码档位，实测帧率可在「画面与连接」查看。

仅对 Match Client、当前前台传输、已确认桌面以及宣告 Apple 命令 29 或 ExtendedDesktopSize 的服务端发起调整。包内保留 120 ms 去抖。前后台、视口目标、锁屏及传输代次变化时撤销尺寸许可，已暂存在传输层的请求也要在发送前检查许可。Apple 动态显示由协议栈创建和释放，切回 physical 会以实体显示配置重连。

## 调用约定

| 接口 | 调用约定 |
| --- | --- |
| `setModes(performance:sizing:)` | 主线程调用，传入两项完整偏好。返回 false 表示会话忙或已断开。返回 true 表示请求已接受或当前配置已经满足。编辑器持久化单独使用 `MacProfileStore.save`。 |
| `state`、`attemptGeneration`、`isInputReady` | `.reconnecting(toStandard:)` 期间保留界面。代次变化时取消拖动、密码填入、滚动惯性、键盘组合与旧计时器。仅对已就绪的当前代次发送输入。 |
| `presentation`、`framebufferLayer`、`layoutFramebuffer(in:scale:)` | 读取低频路径和裁剪几何，宿主提供共享图层容器的局部 bounds 及设备 scale。 |
| `scroll(at:delta:phase:momentum:movePointer:)` | 依次送直接滚动 began、changed、ended 或 cancelled。点位为局部帧缓冲像素，delta 为浮点滚动点数。began 默认支持先定位指针，同时打开 Apple 手势包络。惯性样本使用直接相位 .none，momentum 依次为 began、changed、ended。Session 保留点、16.16 和滚轮单位残余。普通 RFB 走独立的滚轮按钮按下和松开。 |
| `cursor` | UIKit 通过 Observation 读取 image、shape、hotspot、hidden，显式隐藏时移除本地光标，未描述时保留触控板默认箭头。 |
| `reportsLoginWindow`、`confirmVisibleDesktop()` | true 表示服务端明确要求登录，nil 表示尚无报告。用户确认可用于当前完整画面。回车只发送按键，不代表已经解锁。 |
| `diagnosticSnapshot()` | 在诊断页按需 await。包含已交付的路径、帧缓冲尺寸、可视矩形、当前传输的解码/流量/丢包计数及最近码率。连续读数共享速率统计窗口，UI 可在可见时按秒级间隔取样。不要在 SwiftUI body 中读取 `currentImage` 或订阅逐帧统计。 |
| `setCanvasActive(_:)` | 随本地 scene 激活状态调用。后台暂停呈现、释放输入并撤销待执行的尺寸许可。 |

近距离第二次触下后，移动至少 7 点进入拖拽，阈值内抬起仍产生第二次单击。长按阈值为 230 ms。惯性与边缘平移按需注册 CADisplayLink；手势取消、移出窗口、退后台或代次变化都会收尾。填入密码时，窗口里的下一次触下立即取消余下字符。

TCP 回环覆盖屏幕内容、真实替换连接和认证失败，也可回放 DisplayInfo2 锁屏标志。带 P3 标记的单表面测试检验渲染器保持缓冲身份。模拟器无法测量目标设备的 ProMotion 帧间隔、物理屏色差或目标 Mac 的真实 HEVC/UDP 时延，这些指标需要使用实际设备与目标 Mac 测量。
