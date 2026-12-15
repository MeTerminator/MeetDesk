# MeetDesk 远控链路技术报告

MeetDesk 由设备控制台、Rust 账号服务、基于 RustDesk 构建的原生会话程序和自托管的 `hbbs`／`hbbr` 组成。macOS、Windows 和 Linux 使用同一套 Qt Widgets 设备控制台。控制台通过子进程管道向 Rust 核心发出账号和设备请求。Rust 核心管理登录状态、设备身份、会话授权及会话进程的生命周期。完整控制会话可通过内置 Sunshine 和 Moonlight 传输屏幕、声音和输入，RustDesk 会话进程通过匿名管道将事件和画面交给 Qt 会话窗口，并读取键鼠、显示器、文件及端口映射指令。

## 1. 版本与模块

| 模块 | 责任 | 代码入口 |
| --- | --- | --- |
| `meetdesk` | 设备控制台、设置与会话入口 | [Qt 控制台](../desktop/qt/MeetDesk.cpp)、[Qt 会话窗口](../desktop/qt/SessionWindow.cpp)、[远控窗口](../desktop/qt/RemoteWindow.cpp) |
| `meetdesk-core` | HTTPS 登录、设备状态、启动与回收原生会话进程 | [客户端核心](../src/bin/meetdesk.rs)、[桌面进程接口](../src/bin/meetdesk/bridge.rs) |
| `meetdesk-server` | TLS 终止、账号、设备注册、在线状态与会话授权 | [服务入口](../src/bin/meetdesk-server.rs)、[路由与共享状态](../src/broker.rs)、[认证](../src/broker/auth.rs)、[设备](../src/broker/devices.rs)、[会话](../src/broker/sessions.rs) |
| `meetdesk-rustdesk.exe`（Windows 便携版），`meetdesk-native`（macOS、Linux） | 取用授权、接入 RustDesk 被控端和原生会话窗口 | [原生接入](../native/session.rs)、[构建时补丁](../tools/overlay.py) |
| `meetdesk-sunshine.exe`、`meetdesk-moonlight.exe`（Windows 便携版） | 分别负责被控端串流和控制端播放，由会话引擎按需启动 | [被控端](../native/sunshine.rs)、[控制端](../native/moonlight.rs) |
| `hbbs` | RustDesk 设备 ID 与公钥登记、对端发现、打洞协调 | [信令服务](../vendor/rustdesk-server/src/rendezvous_server.rs) |
| `hbbr` | 按 RustDesk 中继标识配对和转发数据 | [中继服务](../vendor/rustdesk-server/src/relay_server.rs) |

客户端核心固定使用 `817ba32b25c4930cd0b8ca7a89aa59b9d4cc94e2`，服务端固定使用 `680b60395ecf99a76f74a1d934e453bb6e5e0aa2`。客户端、服务端和两套 `hbb_common` 随项目纳入 [vendor](../vendor/README.md)，可根据记录的提交独立审阅。构建从本地源码生成暂存副本，再应用 MeetDesk 适配。

两种内核的专属功能、平台差异及菜单禁用条件见[远控内核功能对照](remote-kernels.md)。

## 2. 设备自注册与授权

```mermaid
sequenceDiagram
    participant C as 控制端
    participant A as MeetDesk 账号服务
    participant H as 被控端
    participant R as hbbs
    C->>A: HTTPS 登录及设备登记
    H->>A: HTTPS 登录及设备登记
    H->>R: RustDesk ID 和设备公钥注册
    H->>A: 心跳与读取会话授权
    C->>A: 请求访问同账号目标
    A-->>C: 限时授权和随机会话凭据
    H->>A: 心跳取得被授权的会话
    C->>R: 按目标 RustDesk ID 协商连接
    C->>H: 建立加密链路并完成 RustDesk 挑战应答
    H->>H: 校验控制者、权限类型和授权有效期
    H-->>C: RustDesk 视频、音频和状态消息
    C-->>H: 受会话权限限制的键鼠及其他操作
```

首次登录时，客户端生成 32 字节随机安装密钥并保存在本机配置目录。服务端用账号名和安装密钥派生设备 ID。相同账号与安装密钥再次登录时沿用设备记录。不同账号使用独立的设备身份。上代 Go 客户端的十六进制安装密钥和设备 JSON 字段可被 Rust 版本读取。设备名称等持久数据以临时文件写入、同步后替换。在线状态、登录令牌和会话授权留在内存。

账号密码按用户配置写入服务端 JSON，运行时转换成摘要进行比较。登录令牌由系统随机源生成，被控进程每秒通过 HTTPS 心跳报告原生信令是否完成登记，并获得发送给本机的授权。账号服务在 12 秒内未收到心跳时视设备为离线。被控访问默认关闭。创建会话时服务端同时检查双方账号归属、目标在线状态和被控开关。授权包含控制者 ID、目标 ID、会话类型、凭据和短期租约。控制面板只在原生会话运行时续租，租约有效期为 15 秒。被控端每次心跳刷新授权快照，已建立的会话每秒检查租约是否还在快照里。退出账号、移除设备或关闭访问会使相关授权失效。

桌面主机收到新登录时，如果最新授权快照里尚无匹配记录，会通知现有心跳任务[提前刷新](../native/grant_refresh.rs)。并发请求可以共用一次刷新，两次额外刷新至少间隔 500 毫秒。主机在快照更新时重新校验每个请求，等待上限为 1.2 秒。常规心跳仍按原周期运行。

会话凭据通过本机子进程标准输入传递，在 RustDesk 原生挑战应答中以密码证明的形式使用。被控端校验的是在自己当前心跳快照里出现的有效授权，且对端必须先建立可验证的加密连接。通用 RustDesk 设备密码、点击批准和交换控制方向不能发放 MeetDesk 访问权。观看模式额外限制被控端接受的消息类别。显示刷新、切换显示器和必要的会话保活仍可工作，普通按键、鼠标和文件消息不会由被控端执行。

可审阅 [账号网络路由](../src/broker.rs)、[授权快照与进程启动](../native/session.rs) 和 [RustDesk 登录边界补丁](../tools/overlay.py)。

控制或仅观看会话通过授权后，客户端均可请求内置视频串流。被控端为该会话启动 Sunshine，生成临时 TLS 证书和会话凭据。TLS、RTSP 和媒体数据均通过已授权的加密连接转发。Moonlight 在后台解码，通过进程管道把画面送入 MeetDesk 的同一个视频区域。MeetDesk 显示首帧后暂停 RustDesk 视频发送，保留音频、键鼠、显示器操作和授权校验。切换内核或显示器时使用同一个远控窗口和控制中心。断开会话或撤销授权会关闭会话通道和两端辅助进程。[控制端进程管理](../native/moonlight.rs) [被控端进程管理](../native/sunshine.rs)

## 3. 屏幕采集

macOS 被控端使用 Sunshine 时，macOS 14 及以上的 SDR 会话优先通过 ScreenCaptureKit 按协商尺寸、像素格式和帧间隔采集指定显示器。回调只保留最新的完整帧，编码线程通过 FFmpeg 的 VideoToolbox 帧引用使用 NV12 表面。10 位采集、旧系统及 ScreenCaptureKit 初始化失败时使用 AVFoundation。[采集选择](../vendor/sunshine/src/platform/macos/display.mm) [帧交接](../vendor/sunshine/src/platform/macos/screen_capture.m) [编码输入](../vendor/sunshine/src/platform/macos/nv12_zero_device.cpp)

本机 UU 远程 4.48.4 的 `libstreamer.dylib` 中，ScreenCaptureKit 视频启动日志包含显示器、分辨率和帧率，Mach-O 导入表同时包含 `SCStream`、`CGDisplayStreamCreateWithDispatchQueue` 和 `VTCompressionSessionEncodeFrame`。编码日志包含实时模式、帧重排、低延迟码控失败后的重试，以及码率重配置。以上是静态分析结果，具体会话的采集后端、编码格式和延迟仍需运行时观测。

授权通过后，RustDesk 原生 `Connection` 构造登录响应，交换显示器信息、会话权限和解码能力，并订阅对应屏幕的视频服务。被控端 `display_service` 负责显示器清单及变化通知，`video_service::run` 维护每个视频服务的采集与编码循环。切换显示器、分辨率或采集源时，原有服务逻辑重新选择或初始化采集与编码资源。

平台适配由 `scrap` 完成。macOS 走 Quartz 路径，并受屏幕录制权限约束。Windows 的主要路径使用 DXGI，以 RustDesk 的条件和策略回退到备用采集实现。Linux 的具体路径取决于构建特性、图形会话和授权，包含 X11 与 Wayland 的不同实现。采集后，屏幕帧以平台缓冲区的布局交给编解码层。软件编码按需要转换色彩空间及色度采样，带硬件路径的构建可以在条件满足时保留纹理或硬件缓冲区路径。

对应 [显示器服务](../vendor/rustdesk/src/server/display_service.rs)、[视频循环](../vendor/rustdesk/src/server/video_service.rs)、[`scrap` 平台入口](../vendor/rustdesk/libs/scrap/src/lib.rs)。

### macOS 权限浮窗与拖放

本机 UU 远程 4.48.4 的 arm64 主程序中，`AppBundleDragSourceView` 从 `NSBundle.mainBundle.bundleURL` 取得主应用路径。鼠标移动距离超过 3 点后，它创建一个 `NSPasteboardItem`，以文件 URL、URL 和纯文本三种类型写入 `absoluteString`，再以 `NSFilenamesPboardType` 写入包含 POSIX 路径的数组。随后它创建 `NSDraggingItem` 并调用 AppKit 的 `beginDraggingSession`。该版本的 Mach-O 虚拟地址可用于复核：主包 URL 调用位于 `0x1001d237c`，距离判断位于 `0x1001d28f0`，四次写入位于 `0x1001d2bb8`、`0x1001d2bf8`、`0x1001d2c38` 和 `0x1001d2cd0`，操作掩码在 `0x1001d2e94` 返回 1（复制）。

在本机 macOS 27.3 的 AppKit 中，直接以旧文件列表名称写入返回 false。MeetDesk 使用 UniformTypeIdentifiers 将该名称转换为 UTI，再写入同一数组。跨进程读回验证了四种表示。真实「屏幕与系统音频录制」列表中央和下沿的拖放均返回 0。通过列表的「＋」并验证身份后，系统文件选择窗口接受了应用拖放，返回 1。拖放操作的返回值只表示目标接收状态，应用在刷新权限状态时另行检查系统授权。[原生拖拽实现](../desktop/qt/MacPermissionPanel.swift)

## 4. 编码与动态质量

RustDesk 根据被控端的编码器、控制端通知的解码能力和用户画质设置协商格式。`scrap::codec` 负责通用编码器和解码器选择。参考源码包含 VP8、VP9 和 AV1 软件路径，硬编解码能力由 `hwcodec`、`vram` 等构建特性与运行时条件决定。在当前 `inline` 构建中可以按协商结果使用软件编码。

`video_service` 将编码后的位流包装成 RustDesk 的 Protobuf `VideoFrame`，包含编码格式所需的信息和显示器索引，并通过已订阅连接的媒体通道排队发送。编码失败、显示参数变化或接收端请求刷新可触发关键帧或重新初始化编码器，由上游实现处理。

`video_qos` 将 `TestDelay` 的时延反馈、发送进度、连接质量选项和编码器能力结合起来，调整码率、质量比例和帧间隔。如果当前编码策略可以降低码率，质量控制优先调整码率，再根据后续反馈改变帧率。收到的画面确认也可用于协调发送节奏，具体规则随连接配置及 RustDesk 协议协商结果而变化。

对应 [编码器选择](../vendor/rustdesk/libs/scrap/src/common/codec.rs)、[视频封装与发送](../vendor/rustdesk/src/server/video_service.rs)、[时延和质量控制](../vendor/rustdesk/src/server/video_qos.rs)、[媒体消息定义](../vendor/rustdesk/libs/base/protos/message.proto)。

## 5. 路由、密钥与中继

`hbbs` 保存 RustDesk ID 到设备公钥与当前地址的映射。控制端查询目标后，原生连接引擎结合 NAT 类型、协议开关、对端反馈和连接结果选择候选路径。参考引擎包括 TCP、UDP/KCP、IPv6、WebRTC，连接条件不满足时可使用 `hbbr`。默认部署启用 RustDesk 自托管配置下的 TCP 候选和中继。WSS 模式中，控制端信令及中继可经过自托管 TLS 反向代理，随项目构建的 OSS 被控端由原生监听端口完成注册。

`hbbs` 签发的设备身份与配置的服务端公钥相验。RustDesk 的握手给 TCP、KCP 或中继上的会话建立加密密钥。WebRTC 使用 DTLS，参考版本将 DTLS 指纹与核实后的 RustDesk 设备身份绑定。MeetDesk 对双方都要求会话加密状态达到上游成功条件，然后才进入应用授权。中继配对与流量转发由 `hbbr` 处理。MeetDesk 的端口映射仅允许 RustDesk 复用加密连接的多路模式。旧式切换到裸字节管道的请求在会话授权处被拒绝。

项目向 RustDesk 注入自托管信令、中继和公钥，并关闭不属于部署的云 API 和默认公网 ICE。需要 STUN 或 TURN 的网络可从服务器配置注入自己的地址。

对应 [控制端连接选择](../vendor/rustdesk/src/client.rs)、[被控端信令与打洞](../vendor/rustdesk/src/rendezvous_mediator.rs)、[被控端身份握手](../vendor/rustdesk/src/server.rs)、[中继配对](../vendor/rustdesk-server/src/relay_server.rs)。

## 6. 接收、解码与呈现

控制端 `client/io_loop.rs` 从协商出的 `Stream` 接收并解析消息。视频帧按显示器分发到视频队列，再交给对应解码器。解码后的图像由共享的会话接口交给窗口，当前构建使用 `SciterHandler::on_rgba` 呈现。原版窗口管理缩放、滚动、全屏、工具栏、远端光标、输入与状态提示。MeetDesk 桌面控制台负责打开会话窗口和更新会话授权。

音频走独立的 `AudioFormat` 与 `AudioFrame` 消息。被控端音频服务采集 PCM，按捕获端和发送端需要做采样率及声道调整，再使用 Opus 编码。控制端音频线程解码并将 PCM 送入设备播放队列。实际音源、系统声音能力及播放要求取决于操作系统和构建特性。

键鼠方向与画面相反。Sciter 窗口接收本地事件，走 RustDesk 的键盘映射与鼠标坐标处理后发送协议消息。被控 `Connection` 检查会话权限后交给 `input_service`，由平台输入 API 注入。普通控制使用上游对键鼠、剪贴板、音频及显示的处理。观看模式的只读约束由被控端执行。

对应 [控制端消息循环](../vendor/rustdesk/src/client/io_loop.rs)、[媒体工作线程](../vendor/rustdesk/src/client.rs)、[Sciter 原版远控窗口](../vendor/rustdesk/src/ui/remote.rs)、[音频服务](../vendor/rustdesk/src/server/audio_service.rs)、[输入服务](../vendor/rustdesk/src/server/input_service.rs)。

## 7. 验证结果与定位方法

| 验证项 | 结果 |
| --- | --- |
| Rust 账号集成测试 | 通过。覆盖设备自注册、账号隔离、授权只发给目标、关闭访问、移除设备和重读持久数据。 |
| macOS arm64 原生 TCP | 两个真实客户端通过本地 `hbbs` 建立原生会话。拒绝了没有账号授权的连接，并在观看会话协商中禁用了键鼠、剪贴板和文件。 |
| macOS arm64 原生 WSS | 通过本地 TLS 反向代理、真实 `hbbs`／`hbbr` 建立原版 Sciter 会话。被控端通过原生监听端口登记。 |
| 被控端撤销 | 对由账号服务签发、且独立于控制台进程启动的原生会话关闭被控开关。被控端在租约检查时结束连接。 |
| 文件传输入口 | 原版文件传输会话通过同账号授权并进入会话。验证没有读写测试机的真实文件数据。 |
| 原生媒体 | 会话协商选中 AV1，日志显示音频服务收到 PCM，控制端收到音频格式。当前 Mac 的 Quartz 采集器创建失败，实际画面采集、视频解码呈现以及系统级输入仍需有权限的实机验证。 |
| 平台和网络 | 当前交付 macOS arm64 构建。Windows、Linux、跨 NAT 的 UDP/KCP、IPv6、WebRTC，以及 GPU 编解码需要在相应环境分别验证。 |

RustDesk 的 Sciter 与 Flutter 是不同的桌面前端。本次构建使用上游 Sciter 会话资源。仅由 Flutter 提供的会话入口和工具，例如终端，属于独立的覆盖范围。

排查时可按阶段确认故障。账号登录成功但设备离线时，先看被控进程的 `register_pk` 和 `hbbs` 配置。设备在线但无法授权时，检查同一账号、被控开关和当前租约。原生连接失败时，对照控制端的打洞日志与 `hbbr` 的配对日志。窗口建立后无画面时，先定位被控端采集器或编码器，再检查控制端视频接收和解码，避免把采集失败误判成传输失败。
