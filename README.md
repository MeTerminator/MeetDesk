# MeetDesk

MeetDesk 是面向个人设备的自托管远程桌面。两台电脑登录同一个自建账号服务后，可在设备列表发起远程控制、观看、文件传输和端口映射。

- **设备和权限**　MeetDesk 账号服务管理设备登记、在线状态、同账号访问与会话授权。
- **远程桌面**　RustDesk 建立加密会话，支持直连和中继。进入桌面时可优先使用 Sunshine 与 Moonlight 串流，串流组件不可用时由 RustDesk 接续。观看模式在被控端限制输入。
- **桌面客户端**　macOS 和 Windows 使用 Qt Widgets，提供设备分组、远控控制中心、双栏文件传输和远程终端。Linux 使用 egui 控制台和 Sciter 会话窗口。

[快速开始](#快速开始) · [构建](#构建) · [服务端部署](#服务端部署) · [内置串流](#内置串流) · [第三方版权与引用](THIRD_PARTY_NOTICES.md)

## 快速开始

1. 按[服务端部署说明](#服务端部署)准备 MeetDesk 账号服务和 RustDesk 信令、中继服务，并按[构建说明](#构建)准备客户端。
2. 在控制端和被控端打开 MeetDesk，填写同一个账号服务 HTTPS 地址并登录同一账号。macOS 打开 `MeetDesk.app`，Windows 运行 `meetdesk.exe`，Linux 运行 `meetdesk`。使用私有 CA 时，可通过客户端参数 `--ca /path/to/ca.pem` 指定 CA 证书。
3. 在被控电脑的「设置」中开启「允许同账号设备访问本机」，并保持客户端运行。macOS 首次开启时按提示授予录屏和辅助功能权限。
4. 在控制端选择设备，使用「进入桌面」「观看模式」「文件传输」或「端口映射」。账号服务持续核验会话。关闭访问或移除设备会撤销授权。
5. 退出登录或关闭 MeetDesk 窗口会结束本机登录和远程访问。

### macOS 权限

点击缺失权限旁的「去开启」，把浮窗中的应用拖入系统设置列表并打开开关。若列表未接收，点列表下方的「＋」并按系统提示验证身份。在文件选择窗口按 ⇧⌘G，粘贴浮窗中「复制应用路径」得到的路径，回车后选择「打开」。系统要求重新打开应用时，请重启 MeetDesk。

## 构建

需要 Rust、Python 3、Git 和目标平台的 RustDesk 原生构建依赖。使用 [随项目管理的 vcpkg 清单](vendor/rustdesk/vcpkg.json) 准备依赖，指定 `VCPKG_ROOT`。原版 RustDesk 编解码器在同一构建中链接。macOS 27 的 SDK 与较旧 Rust 工具链组合遇到 `mis-aligned LINKEDIT string pool` 时，可指定 `CARGO_PROFILE_DEV_STRIP=none`。

```sh
cargo build --locked --no-default-features --bin meetdesk-server
tools/build-meetdesk.sh server build
tools/build-meetdesk.sh client build
```

| 构建目标 | 默认产物 |
| --- | --- |
| MeetDesk 账号服务 | `target/debug/meetdesk-server` |
| RustDesk 信令和中继 | 服务端暂存目录下的 `target/debug/hbbs` 与 `target/debug/hbbr` |
| RustDesk 会话引擎 | 客户端暂存目录下的 `target/debug/meetdesk-native` |

RustDesk 客户端、服务端及各自使用的 `hbb_common` 随项目保存在 [vendor](vendor/README.md)。构建在 `.build/meetdesk/` 下生成暂存目录并应用 MeetDesk 适配。运行 `tools/build-meetdesk.sh client prepare` 或 `tools/build-meetdesk.sh server prepare` 可查看暂存路径。设置 `CARGO_TARGET_DIR` 可指定产物目录。发布源码时请一并保留 `vendor/`。

### 构建设备控制台

- **macOS**：安装 Xcode、CMake 和包含 SVG 模块的 Qt 6.5 或更新版本，在目标架构执行 `QT_DIR=/path/to/qt bash tools/build-desktop-macos.sh`。如果 CMake 已能找到 Qt，可省略 `QT_DIR`。`bin/desktop/meetdesk.app` 是打包用的中间产物。执行 `MEETDESK_NATIVE_BIN=/path/to/meetdesk-native bash tools/package-macos.sh`，将同架构的原生引擎和 `bin/streaming/` 下的串流组件打入 `dist/MeetDesk.app` 和 DMG。完成后启动 `dist/MeetDesk.app`。最低 macOS 版本取决于构建时使用的 Qt。
- **Windows**：安装同架构且包含 SVG 模块的 Qt 6.5 或更新版本、CMake、Visual Studio C++ 工具链及 Rust MSVC 工具链。在 Visual Studio Developer PowerShell 中执行 `powershell -File tools/build-desktop-windows.ps1 -QtDir C:/Qt/6.x.x/msvc2022_64`，把路径替换为实际的 Qt 安装目录。脚本将 Qt 应用、Rust 核心及 Qt 运行库部署到 `bin/desktop/`。
- **Linux**：执行 `cargo build --locked --bin meetdesk`，使用现有 egui 控制台和 Sciter 会话窗口。Sciter 运行库的下载地址见 [RustDesk README](vendor/rustdesk/docs/README-ZH.md)。

桌面应用在同级目录启动 Rust 核心和 RustDesk 会话引擎。可用 `--engine PATH` 指定会话程序。

## 服务端部署

| 组件 | 用途 |
| --- | --- |
| `meetdesk-server` | 账号登录、设备注册和会话授权 |
| `hbbs` | RustDesk 设备登记、信令和打洞协调 |
| `hbbr` | 设备无法直连时转发会话流量 |

### 账号服务

`meetdesk-server` 提供 `/v1` 登录、设备和会话授权 API。两端客户端都使用账号服务的 HTTPS 地址，例如 `https://accounts.example.com`。信令、画面、声音、输入和文件流量走客户端直连或 `hbbr` 中继。账号服务与信令、中继可以部署在不同主机和域名，无需彼此建立网络连接。

1. 构建账号服务时执行 `cargo build --locked --release --no-default-features --bin meetdesk-server`。部署 `target/release/meetdesk-server` 和 [配置模板](meetdesk-server.example.json) 即可。账号服务的构建无需 Qt、RustDesk 或串流组件。
2. 将模板复制为 `meetdesk-server.json`，填写账号和独立密码。`transport.rendezvous` 和 `transport.relay` 填写**客户端可访问的传输地址**，例如 `transport.example.com:21116` 和 `transport.example.com:21117`。将 `hbbs` 生成的 `id_ed25519.pub` 填入 `transport.key`。传输私钥留在传输主机上。
3. 由现有 Web 服务器提供 HTTPS 时，把整个 `/v1/` 路径转发给账号服务并保留原路径，将 `listen` 设为 `127.0.0.1:8080`，移除 `tlsCert` 和 `tlsKey`。如果由账号服务直接提供 HTTPS，使用模板的 `0.0.0.0:8443` 和有效的证书链、私钥路径。
4. 在持久、可写目录运行 `./meetdesk-server /path/to/meetdesk-server.json`。`devicesFile` 建议使用绝对路径，且所在目录必须可写。限制配置和私钥的读取权限，并保持一个常驻实例，因为登录状态和会话授权保存在进程内存中。部署后可用 `curl -i https://accounts.example.com/v1/devices` 检查路由，未登录时应返回 `401`。

### 信令和中继

在传输主机的同一个持久目录运行 `hbbs -k _ -r transport.example.com:21117` 与 `hbbr -k _`。客户端需要能访问 `21115/TCP`、`21116/TCP+UDP` 和 `21117/TCP`。`hbbs` 的 `-r` 地址应与账号服务下发的中继地址一致。

如使用 WSS，把反向代理的 TLS 地址填到 `transport.rendezvous` 与 `transport.relay`，分别转发到 OSS 的 `21118` 和 `21119`。开启 `transport.websocket`，并在 `transport.registration` 填写原生注册地址。

默认并行尝试局域网、IPv6、UPnP、已启用的原生打洞方式和 WebRTC ICE。ICE 通过账号服务在授权会话内交换候选地址，支持原生信令和 WSS 部署。部署自托管 STUN 后，在 `transport.iceServers` 填入客户端可访问的地址，例如 `stun:stun.example.com:3478`，供两端发现 IPv4 NAT 的公网映射。配置为空时，ICE 仍可尝试设备自身的接口地址。设置 `transport.enableWebrtc` 为 `false` 可关闭 ICE。

任一路径完成加密握手即可使用 P2P。ICE 启用时前台直连最多等待 5 秒，关闭时最多等待 1 秒，超时后使用中继。桌面会话会在后台重试直连，成功后在原窗口通过新连接重新认证。使用会话虚拟屏期间保留当前连接。局域网直连需要被控端防火墙允许 `meetdesk-native` 接收 TCP 连接。设置 `transport.forceRelay` 为 `true` 可直接使用中继。启用 ICE 需要更新两端客户端和 MeetDesk 账号服务。

账号服务保留设备登记。重启账号服务后需重新登录。使用此前版本的设备文件和原安装密钥可继续使用原有设备记录。

## 内置串流

Sunshine、Moonlight Qt 及各自使用的 GameStream 协议源码保存在 `vendor/`。被控端沿用 Sunshine 的平台采集和 FFmpeg 编码链路，控制端沿用 Moonlight 的传输和解码。两种内核共用 MeetDesk 的视频区域、设备名称、显示器标签、虚拟屏、信号、连接时长和控制中心。键鼠和音频由同一 MeetDesk 会话处理。

控制中心中的目标码率、帧率和被控端分辨率对两个内核生效。RustDesk 按屏幕尺寸将目标码率转换为编码质量，且仍会根据链路自适应。Moonlight 将目标传给 Sunshine，解码后的画面交由同一个会话窗口显示。当前 Sunshine 视频仍通过 GameStream 封装，数据经过现有的加密 RustDesk 会话，RustDesk 自身的视频编码路径可随时接续。

```sh
bash tools/build-streaming.sh all
```

构建产物放在 `bin/streaming/`。源码构建需要 Qt 6、CMake、Node.js、编译器及各平台的构建库。构建脚本会验证并缓存固定版本的第三方 FFmpeg、SDL 等构建依赖，Sunshine 的 Web 界面使用锁定的 npm 依赖。macOS 使用 Xcode 和带 Qt Quick、SVG 的 Qt 6，另需 OpenSSL、Opus、miniupnpc 及 pkg-config。Windows 分别在 Qt/MSVC 环境构建 Moonlight、在 MSYS2 UCRT64 构建 Sunshine。Linux 使用发行版的 Qt、SDL、FFmpeg、Vulkan 头文件和抓屏依赖。源码版本与本地改动见 [vendor 说明](vendor/README.md)。

macOS 打包脚本会把两套组件放入 `MeetDesk.app/Contents/Helpers/`。使用散装客户端时，把 `streaming/` 放在 `meetdesk` 和 `meetdesk-native` 同级。

1. 在被控端登录 MeetDesk 并开启「允许同账号设备访问本机」。macOS 权限面板也会检查内置 Sunshine 的录屏权限。
2. 在控制端的设备列表选择「进入桌面」。MeetDesk 自动启动两端串流组件，使用本次授权生成的临时凭据建立连接。两端升级客户端及内置组件后即可使用，无需 PIN、手动配对或开放串流防火墙端口。
3. 可在会话窗口的「控制中心 → 更多 → 远控内核」手动切换。切换内核时保留当前窗口和显示器。切换显示器时，RustDesk 立即开始发送目标屏幕，Moonlight 首帧就绪后在原窗口接续。组件缺失、启动失败或串流中断时，MeetDesk 使用 RustDesk。点击会话标题栏的信号图标可查看当前内核及详细统计。

注销、关闭被控端访问、移除设备或结束会话会关闭受该会话管理的串流。Sunshine 的串流端口仅绑定本机回环地址，管理页及设备发现已从运行流程移除。

## Windows 便携版

先构建 Qt 控制台。将同一架构的 `meetdesk-native.exe` 和编译好的 Windows `streaming/` 放入 `bin/`，保留脚本生成的 `bin/desktop/`，执行 `python tools/package-windows.py` 生成便携 ZIP。将完整目录解压到普通用户可写的位置，双击 `meetdesk.exe`。便携包通过同级的 `portable.dat` 启用便携模式，将设备身份、RustDesk 配置和 Moonlight 的本地设置保存在同级 `data/` 目录。也可用 `--portable` 启用该模式。

Windows 默认用普通权限启动。登录页和设备主界面的「以管理员身份重启」会发起系统 UAC 确认。确认后旧实例结束会话，新实例接着启动，需要重新登录。取消 UAC 会回到原窗口。防火墙放行与驱动安装属于 Windows 系统配置。

如需在远控中查看 Windows 锁屏和解锁界面，请先在被控端以管理员身份启动 MeetDesk，登录 MeetDesk 并保持客户端运行。

## 虚拟显示器和超级屏

被控端与控制端都升级后，在远控窗口点击显示器旁的 `+` 添加扩展屏，或从显示器菜单启用「超级屏」。超级屏独占一个虚拟屏，关闭它或结束会话时会恢复原有显示器。macOS 使用运行时检测的系统虚拟显示器接口。

Windows x64 便携包在 `display-driver/` 中附带签名的 Virtual Display Driver。首次创建显示器时可在被控端选择「以管理员身份重启」，并确认 Windows 的驱动安装提示。控制端与被控端均更新后，P2P 连接会先使用同一会话授权登录，再接管当前显示器。交接期间窗口保留最后一帧。

默认驱动来自 [Virtual Display Driver 25.7.23](https://github.com/VirtualDrivers/Virtual-Display-Driver/releases/tag/25.7.23)。如需使用自建的 MeetDeskDisplay，可在安装 WDK 的 Visual Studio Developer PowerShell 中运行 `tools/build-display-windows.ps1`，完成硬件驱动签名后，将 INF、DLL、CAT 放入 `bin/display-driver/` 再打包。

## 项目文档与许可证

- [技术报告](docs/technical-report.md)介绍会话授权、连接路径、采集、编解码和界面呈现。
- [内置源码说明](vendor/README.md)记录上游版本、固定提交和构建适配。
- MeetDesk 采用 AGPL-3.0-or-later，见[项目许可证](LICENSE)。第三方源码、依赖、资源与设计参考见[第三方版权与引用](THIRD_PARTY_NOTICES.md)。
