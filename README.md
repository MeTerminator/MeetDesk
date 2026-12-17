# MeetDesk

MeetDesk 是面向个人设备的自托管远程桌面。电脑、安卓和 iOS 设备登录同一个自建账号服务后，可从设备列表发起远程控制、观看、文件传输、端口映射和终端会话。

- **设备和权限**　MeetDesk 账号服务管理设备登记、在线状态、同账号访问与会话授权。
- **远程桌面**　RustDesk 建立加密会话，支持直连和中继。进入桌面时可优先使用 Sunshine 与 Moonlight 串流，串流组件不可用时由 RustDesk 接续。观看模式在被控端限制输入。
- **桌面客户端**　macOS、Windows 和 Linux 使用 Qt Widgets，提供设备分组、远控控制中心、双栏文件传输和远程终端。
- **[iOS 客户端](ios/README.md)**　支持 iPhone 和 iPad 发起远控、观看、文件传输、端口映射与终端会话，不开放本机被控。
- **安卓客户端**　支持从手机连接桌面，也支持将手机屏幕共享给同账号设备。文件、端口映射和隔离终端可在开启共享时一并授权。

[快速开始](#快速开始) · [构建](#构建) · [服务端部署](#服务端部署) · [内置串流](#内置串流) · [第三方版权与引用](THIRD_PARTY_NOTICES.md)

## 快速开始

1. 按[服务端部署说明](#服务端部署)准备 MeetDesk 账号服务和 RustDesk 信令、中继服务，从 [v0.2.0 发布页](https://github.com/MeTerminator/MeetDesk/releases/tag/v0.2.0) 下载 macOS arm64 或 Windows x64 客户端。其他平台见[构建说明](#构建)。
2. 在控制端和被控端打开 MeetDesk，填写同一个账号服务 HTTPS 地址并登录同一账号。macOS 打开 `MeetDesk.app`，Windows 运行 `MeetDesk.exe`，Linux 运行 `meetdesk`。使用私有 CA 时，可通过客户端参数 `--ca /path/to/ca.pem` 指定 CA 证书。
3. 在被控电脑的「设置」中开启「允许同账号设备访问本机」，并保持客户端运行。macOS 首次开启时按提示授予录屏和辅助功能权限。
4. 在控制端打开设备卡片，选择「进入桌面」「观看模式」「文件传输」「端口映射」或「终端」。账号服务持续核验会话。关闭访问或移除设备会撤销授权。
5. 退出登录或退出 MeetDesk 会结束本机登录和远程访问。

### macOS 权限

点击缺失权限旁的「去开启」，把浮窗中的应用拖入系统设置列表并打开开关。若列表未接收，点列表下方的「＋」并按系统提示验证身份。在文件选择窗口按 ⇧⌘G，粘贴浮窗中「复制应用路径」得到的路径，回车后选择「打开」。系统要求重新打开应用时，请重启 MeetDesk。

## 构建

需要 Rust、Python 3、Git 和目标平台的 RustDesk 原生构建依赖。通过 [vcpkg 清单](vendor/rustdesk/vcpkg.json) 准备依赖时，指定 `VCPKG_ROOT`。Linux 也可使用下文列出的发行版开发库。原版 RustDesk 编解码器在同一构建中链接。macOS 27 的 SDK 与较旧 Rust 工具链组合遇到 `mis-aligned LINKEDIT string pool` 时，可指定 `CARGO_PROFILE_DEV_STRIP=none`。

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

- **macOS**：安装 Xcode、CMake 和包含 SVG 模块的 Qt 6.5 或更新版本，在目标架构执行 `QT_DIR=/path/to/qt bash tools/build-desktop-macos.sh`。如果 CMake 已能找到 Qt，可省略 `QT_DIR`。`bin/desktop/MeetDesk.app` 是打包用的中间产物。执行 `MEETDESK_NATIVE_BIN=/path/to/meetdesk-native bash tools/package-macos.sh`，将同架构的原生引擎和 `bin/streaming/` 下的串流组件打入 `dist/MeetDesk.app` 和 DMG。完成后启动 `dist/MeetDesk.app`。最低 macOS 版本取决于构建时使用的 Qt。
- **Windows**：安装同架构且包含 SVG 模块的 Qt 6.5 或更新版本、CMake、Visual Studio C++ 工具链及 Rust MSVC 工具链。在 Visual Studio Developer PowerShell 中执行 `powershell -File tools/build-desktop-windows.ps1 -QtDir C:/Qt/6.x.x/msvc2022_64`，把路径替换为实际的 Qt 安装目录。脚本将 Qt 应用、Rust 核心及 Qt 运行库部署到 `bin/desktop/`。
- **Linux**：使用 Qt 6.4 及以上（含 SVG）、CMake、Rust 和原生引擎开发库。在已登录的图形会话中运行 `bin/linux/meetdesk`。双内核构建和分发方式见下文。

<details>
<summary>Debian 13 原生构建依赖</summary>

安装 Rust 工具链后，可以用以下命令准备系统开发库。

```sh
sudo apt install build-essential cmake clang nasm libclang-dev pkg-config protobuf-compiler git python3 dpkg-dev \
  qt6-base-dev qt6-svg-dev libgtk-3-dev libayatana-appindicator3-dev libdbus-1-dev libpam0g-dev \
  libgstreamer1.0-dev libgstreamer-plugins-base1.0-dev libpipewire-0.3-dev libpulse-dev libasound2-dev \
  libaom-dev libvpx-dev libopus-dev libyuv-dev libsodium-dev libssl-dev libzstd-dev liblzma-dev \
  libdrm-dev libgbm-dev libva-dev libvdpau-dev libudev-dev libusb-1.0-0-dev libwayland-dev \
  libxcb1-dev libxcb-keysyms1-dev libxcb-randr0-dev libxcb-shape0-dev libxcb-shm0-dev libxcb-xfixes0-dev \
  libxcb-xtest0-dev libxcursor-dev libxdo-dev libxfixes-dev libxinerama-dev libxkbcommon-dev libxss-dev libxtst-dev
```

</details>

### Linux 双内核被控

只构建 RustDesk 可运行 `bash tools/build-desktop-linux.sh`。同时构建 Moonlight 和 Sunshine 时，在上述依赖基础上补齐 Qt Quick、SDL2、FFmpeg、Vulkan、Wayland 和 Node.js 工具。以下为 Ubuntu 26.04 示例。若发行版自带的 Node.js 较旧，构建前请将 Node.js 22.22.1 及配套 npm 放到 PATH 前面。

```sh
sudo apt install qt6-declarative-dev libsdl2-dev libsdl2-ttf-dev libavcodec-dev libavutil-dev libswscale-dev \
  libvulkan-dev glslc libminiupnpc-dev libcap-dev libevdev-dev libcurl4-openssl-dev libnuma-dev \
  libxrandr-dev libxcb-image0-dev libxcb-util-dev libxcb-dri3-dev libxcb-present-dev \
  libegl-dev libgl-dev libnotify-dev libinput-dev wayland-protocols python3-jinja2 nodejs npm rsync curl unzip ca-certificates
bash tools/build-desktop-linux.sh --with-streaming
bash tools/package-linux.sh
sudo apt install ./dist/MeetDesk-0.4.11-$(dpkg --print-architecture).deb
```

在 Fedora、Arch 等发行版上，安装对应开发库后可在目标系统构建，再执行 `bash tools/package-linux.sh --tar`。解压后运行 `meetdesk/meetdesk`。打包脚本会包含输出目录里已有的 `streaming/`，并检查两个串流程序是否齐全。压缩包仍依赖系统动态库，不能跨 glibc、Qt 和 FFmpeg 的不兼容版本直接使用。可对 `meetdesk`、`meetdesk-core`、`meetdesk-native`、`streaming/moonlight/moonlight` 和 `streaming/sunshine/bin/sunshine` 分别执行 `ldd` 检查缺失库。

Fedora 45 和 Arch 在本轮测试中使用 Qt 6.12 和 FFmpeg 9。Qt 窗口与 Moonlight 分别在目标系统编译。以下为测试包使用的主要运行库，已有桌面仍需安装匹配的门户后端。

```bash
# Fedora 45
sudo dnf upgrade 'qt6-*'  # 45 初版镜像的 Qt 6.11 需更新到 6.12
sudo dnf install qt6-qtbase-gui qt6-qtsvg qt6-qtdeclarative gtk3 pulseaudio-libs libXtst opus libvpx libaom libyuv \
  gstreamer1-plugins-base pipewire-gstreamer SDL2_ttf ffmpeg-free libva miniupnpc numactl-libs libevdev vulkan-loader pipewire-libs xdotool openssl3-libs

# Arch Linux
sudo pacman -S --needed qt6-base qt6-svg qt6-declarative gtk3 libpulse libxtst opus libvpx aom libyuv gst-plugins-base \
  sdl2-compat sdl2_ttf ffmpeg libva miniupnpc numactl libevdev vulkan-icd-loader libpipewire xdotool openssl-3 gst-plugin-pipewire
```

- **Wayland** 需要 PipeWire、GStreamer 的 PipeWire 插件和支持 RemoteDesktop、ScreenCast 的桌面门户。GNOME 和 KDE 分别使用对应的 GNOME、KDE 后端。在系统对话框选择显示器并开启「允许远程交互」。只有 ScreenCast 的桌面无法通过这条路径完成键鼠控制。Sunshine 使用同一次授权的 PipeWire 节点，切换内核时无需另选屏幕。可见范围由合成器决定，系统撤销共享后需重新授权。
  可在被控端运行 `gst-inspect-1.0 pipewiresrc` 检查采集插件。Ubuntu 和 Debian 安装 `gstreamer1.0-tools gstreamer1.0-pipewire`，Fedora 安装 `gstreamer1 pipewire-gstreamer`，Arch 安装 `gstreamer gst-plugin-pipewire`。补装后重启被控端，再发起连接。
- **X11** 从目标 X 会话启动，需要有效的 DISPLAY、X 授权、XTest 和 libxdo。RustDesk 负责键鼠，Sunshine 使用 X11 采集。嵌套 X 会话应明确设置 `XDG_SESSION_TYPE=x11`，以免误选外层 Wayland 桌面。
  如果画面正常但鼠标无法操作，请在被控端检查 `libxdo`。它在运行时加载，用 `ldd` 检查主程序时不会列出。Fedora 可执行 `sudo dnf install libxdo`，Ubuntu 可执行 `sudo apt install libxdo3`。安装完成后等两秒再移动鼠标，原会话会重试初始化，无需退出共享。
- **声音** 通过 MeetDesk 会话使用 PulseAudio 或 PipeWire 的 PulseAudio 兼容服务。两个内核的图像采集均不要求以 root 身份启动客户端。
- **保持在线** 桌面提供系统托盘时，关闭主窗口会保留被控服务。点击托盘图标或再次启动同一图形会话、同一配置目录下的 MeetDesk 可唤回窗口。要停止服务，请从托盘选择「退出 MeetDesk」。没有托盘时，关闭主窗口会退出，使用 `--background` 启动也会显示主窗口。

#### Linux 验收

请使用与目标发行版和版本匹配的安装包。双内核构建在 Ubuntu 24.04、Ubuntu 26.04 和 Debian 13 的 amd64 环境中分别进行。

| 测试环境 | 已验证范围 |
| --- | --- |
| Ubuntu 26.04，GNOME Wayland | 双内核画面与键鼠，Moonlight 可显示本次测试中的 polkit 授权框 |
| Debian 13，KWin 6.3 Wayland，KDE 门户 | 单次授权后双向切换内核、键鼠、声音、关闭共享、Moonlight 回传系统设置中的用户页面 |
| Debian 13，KWin X11，Xvfb | 双向切换内核、键鼠、只看模式 |
| Ubuntu 24.04 | Qt 6.4 启动、Xvfb 和 H.264 编码器冒烟测试 |
| Ubuntu 26.04，Xorg dummy | 同一身份重启后立即连接旧版 hbbs、双向文件传输、双屏画面及指针、移除当前副屏后双内核自动回切 |
| Fedora 45，Xorg dummy | 双向文件传输及校验、双屏切换、Arch 控制端接收 RustDesk 和 Moonlight 画面及发送鼠标输入 |
| Arch Linux，KWin 6.8.4 Wayland | KDE 门户双屏授权、静止桌面首帧、连接中将副屏从右侧 125% 调到左侧 200% 再调回、双内核画面和点击位置 |

Fedora 和 Arch 使用隔离的用户空间，KWin 使用嵌套桌面。Wayland 采集需要启用 OpenGL 合成，测试中的 QPainter 后端无法共享屏幕。跨发行版测试通过控制端的 Qt 桥接协议检查解码帧和发送输入，另用真实 Qt 窗口测试坐标映射。Ubuntu 26.04 的 WSL 环境通过 RTX 5080 验证了 HEVC 硬件编码。增减显示器使用 XRandR 虚拟输出，未覆盖实体显示线插拔或整机启动。不同桌面对授权框、锁屏和登录界面的共享限制可能不同。

**Wayland 双屏**　仅能切换门户授权的显示器。运行下方的 `linux_portal_live.py` 时可追加 `--multiple`，选择两块屏幕，脚本会检查每块屏幕的 GStreamer 和 Sunshine 采集。Moonlight 切屏时重新启动对应屏幕的采集进程，同一授权内无需重复选屏。静止桌面可从同一授权节点的采集器取得首帧。

当门户的逻辑区域能与合成器的命名输出一一对应时，连接中调整缩放或排列会自动更新点击坐标，选屏编号保持不变。门户缺少位置信息时，重叠屏幕按返回顺序向右排列。Qt 控制端遇到 Wayland 瞬时黑帧时最多保留上一帧 150 毫秒，持续黑屏仍会显示。

**Wayland 热插拔**　共享期间检测到稳定的新显示器后，被控端会向桌面门户申请额外授权。原连接和原屏画面保留，请在被控端本机操作授权框。选择期间暂停远程键鼠操作。授权并启动采集后，控制端自动刷新列表，只添加能与新输出唯一匹配的已授权屏幕。拒绝后原屏仍可用，不会重复提示。重新插入屏幕可再次申请。若桌面不支持并行共享、无法唯一匹配或系统撤销了共享，请结束所有远控连接后重新选择屏幕。

**GNOME Wayland**　缩放或移动屏幕可能让 GNOME 停止共享逻辑位置或尺寸发生变化的屏幕。请在被控端重新勾选受影响的屏幕，开启允许远程交互并确认共享。若控制端已回到主屏，等待副屏重新出现在列表中再切换过去。授权框可能出现在副屏上。拒绝后不会反复弹窗，如需重新授权可拔插副屏或结束全部连接后重连。

**Windows 控制 GNOME 验收**　在 Ubuntu 26.04（GNOME 50.1）和 Fedora 45（GNOME 51.0）虚拟机中使用 Mutter 虚拟副屏。两台机器都验证了拒绝新增屏幕、重新接入并允许、主屏 125% 搭配副屏 100%、副屏改为 125% 后重新授权，以及移除当前副屏自动回到主屏。用 Windows 控制窗口点击测试标记，核对 Linux 收到的坐标。Ubuntu 首次授权等待超过 150 秒后仍能通过中继进入桌面。未覆盖实体线缆插拔。

**KWin 热插拔和缩放验收**　另用 Arch Linux 虚拟机上的 KWin 6.8.4 Wayland、KWin 虚拟输出和 Linux Qt 桥接协议完成以下测试。

| 操作 | 实测结果 |
| --- | --- |
| 单屏连接后接入副屏，在本机拒绝，再拔插并允许 | 授权框打开时远程点击未生效，拒绝后可继续操作原屏。允许后列表从一屏变为两屏 |
| 副屏从 100% 调到 150%，分别用两套内核切屏、点击、移除当前副屏，再接入 | 坐标与目标一致，拔屏后自动回到静止主屏。连续两次扩展和回退只建立了一次远控连接 |
| 主屏按 200%、125%、100% 循环，两个内核各做六轮 | 36 次变化中未检测到瞬时全黑画面。主动显示一秒纯黑后恢复，控制端能看到两次变化 |
| 新屏授权框打开时断开远控 | 本机授权框随连接关闭 |

双屏验收时在两块屏幕显示不同底色和四分位标记，切屏往返并分别点击标记，同时核对控制端解码画面和被控端接收的坐标。KWin 6.8.4 嵌套桌面完全静止时，Moonlight 首帧偶尔为黑色，桌面重绘后恢复。显示动态计数器时能正常收到首帧。

安装 `xvfb`、`xauth` 和提供 `dbus-run-session` 的软件包后，可运行 `bash tests/linux_desktop.sh /opt/meetdesk`，或把参数换成压缩包解压出的 `meetdesk` 目录。测试使用临时用户配置和独立 X11 显示器，检查五个程序的链接库、libxdo 动态加载和鼠标定位、Qt 启动、Sunshine 的会话认证、H.264 编码器和退出流程。

若当前会话有可用的 Wayland 套接字，脚本还会运行 `tests/linux_portal.py`。它使用合成器查询图形格式，模拟门户拒绝打开新的 PipeWire 连接，检查 Sunshine 能否报告采集失败并正常退出。没有 Wayland 套接字时会显示跳过提示。这项测试不登录账号，不能验证授权后的真实画面、串流中途撤权或远端解码。

安装 `python3-xlib` 后，运行 `dbus-run-session -- xvfb-run -a python3 tests/linux_dashboard.py /opt/meetdesk/meetdesk`。测试在独立的 X11 环境模拟托盘，验证关闭到托盘、再次启动唤回原窗口、核心进程复用和无托盘退出。

**启动与重连**　用 `python3 tests/signaling_restart.py /path/to/hbbs` 测试本地信令服务，需要安装 `protoc`。脚本使用临时数据库和回环地址，分别在首次注册、重启并复用身份后立刻发起连接。客户端收到 UDP 公钥注册成功回复后会主动确认路由，因此也能配合未升级的信令服务。

**文件传输**　在控制端空目录运行 `python3 tests/linux_files.py send`，将 `send` 里的文件和子目录通过文件窗口上传到被控端空目录，再下载到控制端的 `received` 目录。运行 `python3 tests/linux_files.py send received`，检查 8 MiB 随机文件、零字节文件、带空格和中文的嵌套路径以及 SHA-256。两端应使用不同的文件路径。要分别验证上传和下载，可在各端运行 `python3 tests/linux_files.py --manifest 目录`，比对原件、上传副本与下载副本输出的 JSON。相对路径统一使用正斜杠。

**Windows 控制 X11 验收**　在 Ubuntu 26.04 和 Fedora 45 的独立 Xorg dummy 会话中，Windows 文件窗口上传和下载的目录均通过校验。远控期间在 1280×900 主屏右侧启用 1280×800 副屏，切到副屏后改为 1024×768，再移除副屏，两端都能自动回到主屏。在副屏运行 `GDK_SCALE=2` 的 GTK 3 测试窗口，点击四分点的逻辑坐标误差不超过 1 像素。该驱动不支持 RandR 输出变换，应用缩放与输出缩放需分别验证。

另在同一台 KVM 虚拟机内依次运行 Ubuntu 和 Fedora 用户空间的 Xorg modesetting 单屏会话。连接期间对 1024×768 输出依次应用 `xrandr --scale 1.25x1.25` 和 `--scale 1.5x1.5`，两次 Windows 画面均随帧缓冲区变为 1280×960 和 1536×1152。点击右上、左下四分点时，两套 Xorg 收到的坐标分别为 (962, 240) 和 (384, 865)，相对目标最多相差 2 个帧缓冲区像素。RandR 变换系数表示采样范围，和桌面设置里的界面放大比例含义不同。

**Windows 控制 Arch KDE Wayland 验收**　在 KWin 6.8.4 虚拟机上用 Windows 文件窗口传输同一组样本，核对原件、Arch 副本和下载副本的路径与 SHA-256。远控时把主屏调到 125%，接入 KWin 虚拟副屏并取消授权，确认主屏仍能点击。重新接入并在本机允许后，Windows 可切换到副屏。副屏从 100% 改到 150%、200% 后，GTK 窗口分别收到左下四分点 (213, 400) 和右上四分点 (480, 100)。移除当前副屏后，原连接回到主屏并能继续操作。以上均为虚拟输出测试，未覆盖实体显示线插拔。

**Windows 控制端输入、剪贴板、声音与重连验收**　在 Ubuntu 26.04 和 Fedora 45 的 Xorg 虚拟输出、Arch Linux 虚拟机的 KWin 6.8.4 Wayland 上，用 Windows Qt 远控窗口完成以下检查。

1. 点击 GTK 3 输入框，依次按 `A`、`Shift+B`、`7`、`Shift+1`，美式键盘布局下应得到 `aB7!`。再按 `Ctrl+Shift+K`，确认应用收到大写 K 且 Ctrl 和 Shift 同时有效。
2. 双向复制两段不同的文本，逐字核对中文、希腊字母、数字和标点。在 KDE 上用前台应用的 `Ctrl+V`、`Ctrl+A`、`Ctrl+C` 复核，复制前先改变 Windows 剪贴板，避免把旧内容误判为回传成功。
3. 在被控端执行 `python3 tests/linux_audio.py play 880`，用 Windows WASAPI 输出回环检测 880 Hz 测试音。三套环境均在 Moonlight 模式下通过，Ubuntu 另测了 RustDesk 模式。
4. 强制走测试中继，建立远控后停止中继 6 至 9 秒再启动。保持窗口打开，无需点击「重试」。确认中继日志出现新的连接，原窗口恢复画面。若中继刚启动时只有一端连上，握手超时后也应继续重试。
5. 在测试服务器丢弃 Windows 控制端与账号、信令及中继服务之间的流量，等到控制端离线且会话授权过期，再恢复网络。控制端以原登录身份重新申请授权，在原窗口继续远控，保留所选显示器、窗口缩放模式和远控内核。被控端仍需在线并允许访问。若 KDE 已结束门户授权，仍需在被控端重新允许共享。

三套环境均通过以上两种自动重连测试。每次恢复后，点击 GTK 输入框并键入新字符，核对窗口画面与被控端收到的鼠标和键盘事件，再检查双向文本剪贴板与 880 Hz 测试音。Arch 在两次重连时均保留了首次 KDE 授权。自动恢复仅用于远控和观看，不重复执行快速启动命令，也不自动续传文件。

**双屏重连**　验收时先选副屏，记录 Windows 窗口 ID、缩放模式和远控内核。恢复后确认窗口 ID 不变，副屏内容、缩放与内核一致，再在副屏上点击并输入文字。

KDE Wayland 双屏下，最后一个远控连接因授权过期而结束时，被控端最多保留原门户会话 5 分钟。期间传输停止，控制端仍须取得新授权。只有原控制设备、访问模式和显示器列表均匹配时才能继续使用该选择。门户会话已结束或需要共享新显示器时，请在被控端重新确认。主动关闭远控窗口不会触发这段等待。

**显示器与缩放**　运行 `QT_SCALE_FACTOR=1.5 python3 tests/linux_display.py /opt/meetdesk/meetdesk`。脚本在独立 Xvfb 里向 Qt 窗口提供模拟的 Linux 画面和几何信息，切换 100%、125%、200% 三种远端缩放，检查正负偏移和点击坐标。可把本地缩放改为 1、1.25、2 复测。这项测试只检查控制端映射，实际采集和输入还需要连接被控端验证。

在实际 Wayland 桌面上安装 `python3-dbus`、`python3-gi`、`gstreamer1.0-tools` 和上述 PipeWire 插件，运行 `python3 tests/linux_portal_live.py /opt/meetdesk/streaming/sunshine/bin/sunshine`。在系统对话框选择一个显示器并确认共享。脚本使用 RemoteDesktop 门户创建会话，先通过 GStreamer 读取一帧，再检查 Sunshine 能否在同次授权下启动 PipeWire 采集并选定 H.264 编码器。最后关闭会话并检查系统拒绝新连接。脚本不发送输入，不保存画面，也不需要登录 MeetDesk。

端到端验收需另用控制端进入桌面，依次切到 RustDesk、Moonlight 和 RustDesk。每次切换后都在被控端文本编辑器中点击不同位置、输入大小写文本并回车，确认画面更新及光标位置。Wayland 下切换内核不应重复请求授权，结束共享后应停止传输。多显示器环境还需确认所选屏幕和键鼠坐标一致。

音频验收需要两端安装 `pulseaudio-utils`，使用独立的默认音频输出并调低音量。在控制端运行 `timeout 12 python3 tests/linux_audio.py listen 660`，随后在被控端运行 `python3 tests/linux_audio.py play 660`。控制端从默认输出的监听源读取 8 秒音频，只打印测试频率和参考频率的峰值，不保存录音。切到 Moonlight 后两端改用 880 Hz 复测。关闭共享并重复测试，控制端应报告未检测到测试音，同时确认旧连接不再更新画面或传递输入。

桌面应用在同级目录启动 Rust 核心和 RustDesk 会话引擎。可用 `--engine PATH` 指定会话程序。

登录时勾选「保存账号和密码」，下次启动客户端时会自动登录，网络暂时不可用时会自动重试。主界面的「退出登录」会结束当前登录，已保存的凭据可继续使用。要移除已保存的凭据，取消勾选后登录一次。

macOS 和 Windows 关闭主窗口后仍可按原有共享权限接受远程连接。点击 macOS Dock 或菜单栏图标、Windows 系统托盘图标可恢复窗口。在应用菜单或托盘菜单选择「退出 MeetDesk」可结束后台运行。「设置 → 常规 → 开机自启动」会在当前用户登录系统后后台启动客户端；已保存账号和密码时，客户端会尝试自动登录。Windows 便携版在每次登录时请求 UAC 授权，确认后以管理员身份启动，取消则跳过本次后台启动。

macOS 唤醒后会重新检查网络路径和本机在线状态。网络恢复后，客户端会重新连接，并恢复本次登录期间已开启的同账号访问。如果服务器已撤销当前会话，需要重新登录。

macOS 将服务器地址、账号和密码保存在 MeetDesk 数据目录下的 `saved-login.json`，默认路径为 `~/Library/Application Support/MeetDesk/saved-login.json`。密码以明文保存，文件权限仅允许当前用户读写。此前使用钥匙串保存过密码的用户，升级后需要重新输入密码并勾选一次。Windows 和 Linux 使用系统凭据库，Linux 需要运行支持 Secret Service 的凭据库。

### 安卓构建与使用

需要 JDK 21、Android SDK Platform 36 和 NDK 28.2.13676358。构建会从仓库内的协议定义生成 Java 类。Android 8.0 起可安装。

```sh
cd android
./gradlew assembleDebug
adb install -r build/outputs/apk/debug/MeetDesk-debug.apk
```

1. 打开 MeetDesk，填写账号服务的 HTTPS 地址和账号。如果服务使用私有 CA，点「选用私有 CA」导入 CA 证书。
2. 在设备卡片选择进入桌面、观看、文件、映射或终端。文件通过系统选择器上传或保存。可以新建远端目录，也可以长按条目重命名或删除。映射监听手机的 `127.0.0.1`，本机端口填 `0` 可自动分配。在远控画面点「操作 → 会话工具」也可以打开文件传输、远程终端或端口映射，关闭工具后返回原来的远控画面。终端支持交互键盘和「输入行」。连接支持终端恢复的桌面主机时，「保留会话并断开」会让远端进程继续运行。同一手机重连后可继续操作原来的标签页。需要结束进程时，在会话标签菜单中选择「关闭当前会话」。旧版主机断线后仍可查看本次收到的输出。
3. 要让桌面访问手机，点「共享本机屏幕」并确认系统录屏提示。远端点击或拖动还需要在系统无障碍设置中启用「MeetDesk 触屏控制」。
4. 需要远端工具时，勾选「同时开放文件、端口映射和隔离终端」。安卓被控端的共享目录为 `Android/media/com.meetdesk.mobile/Shared`。终端使用隔离用户权限。系统限制伪终端时使用行输入，支持普通 shell 命令。停止共享会断开当前连接。

设备列表的「画质」控制下一次远控或观看的请求帧率，默认 60 FPS，也可选固定帧率或跟随目标显示器。「弱网 · 20 FPS」会将 Sunshine 视频长边限制为 960 像素，按原桌面比例编码，自动码率为 1 Mbps。会话中也可以通过「操作 → 显示 → 画质与帧率」切换。会话顶部显示连接方式、远端分辨率、安卓解码器报告的渲染帧率和接收到的压缩视频码率。实际结果随画面变化、远端编码能力和网络状况变化。

会话内的「操作 → 显示 → 自定义码率」可跟随画质档位，也可固定为 8、14、30、80 Mbps 或输入 0.5 至 500 Mbps（精确到 1 kbps）。选择弱网档会恢复自动码率，随后仍可手动调整；切换其他帧率档时会保留当前码率设置。预计每小时视频流量按目标码率连续发送一小时计算，实际网络用量还受画面内容、音频和协议开销影响。

要复测 Linux 动态桌面，可在 1920×1080 的图形会话中运行 `python3 tools/linux-video-test-scene.py`（依赖 PyQt6 和 NumPy）。从安卓打开远控或观看并连接 ADB 后，运行 `python3 tools/measure-android-video.py --seconds 60`。输出包含实收视频码率、解码渲染帧率，以及 SurfaceFlinger 提供时间戳时的实际显示帧率、最低完整一秒帧数和帧间隔。

安卓优先尝试账号服务提供的局域网地址，可通过 TCP 或 WSS 中继连接。安卓接收端支持 H.264、HEVC、VP8 和 VP9，具体取决于手机解码器。使用「高清 · 60 FPS」时，支持 H.264 解码的手机会向主机请求 H.264。Debian 上的 Linux 主机可以通过 `gstreamer1.0-plugins-ugly` 提供低延迟 x264 软件编码。进入桌面和观看都支持播放远端的 Opus 音频。Android 10 及以上共享本机时，可勾选「共享设备播放的声音」并授予系统录音权限。此选项只采集允许共享的应用播放声音。

## 服务端部署

| 组件 | 用途 |
| --- | --- |
| `meetdesk-server` | 账号登录、设备注册和会话授权 |
| `hbbs` | RustDesk 设备登记、信令和打洞协调 |
| `hbbr` | 设备无法直连时转发会话流量 |

下面以在同一台 amd64 主机上部署三个服务为例。将示例域名 `desk.example.com` 替换为你的域名，让客户端能解析并访问它。为该域名准备有效的 TLS 证书链和 PEM 私钥。账号服务也可部署在另一台主机上，此时客户端登录时使用账号服务域名，配置中的信令和中继地址仍指向传输主机。

### 1. 下载并解压完整服务端

在 [v0.2.0 发布页](https://github.com/MeTerminator/MeetDesk/releases/tag/v0.2.0) 选择文件名含 `Server` 的包。以下命令用于首次部署。请在持久、可写的目录操作，后面的命令都从解压出的服务端目录运行。

**Linux amd64**

```sh
umask 077
curl -fLO https://github.com/MeTerminator/MeetDesk/releases/download/v0.2.0/MeetDesk-Server-0.2.0-linux-amd64.tar.gz
tar -xzf MeetDesk-Server-0.2.0-linux-amd64.tar.gz
cd MeetDesk-Server-0.2.0-linux-amd64
cp meetdesk-server.example.json meetdesk-server.json
```

**Windows amd64（PowerShell）**

```powershell
$package = "MeetDesk-Server-0.2.0-windows-amd64.zip"
Invoke-WebRequest "https://github.com/MeTerminator/MeetDesk/releases/download/v0.2.0/$package" -OutFile $package
Expand-Archive -Path $package -DestinationPath .
Set-Location .\MeetDesk-Server-0.2.0-windows-amd64
Copy-Item meetdesk-server.example.json meetdesk-server.json
```

### 2. 启动信令和中继，取得公钥

在防火墙和云安全组放行 `21115/TCP`、`21116/TCP+UDP`、`21117/TCP`。如果服务器在路由器后面，也要将这些端口转发到它。打开两个终端，进入**同一个服务端目录**，先在第一个终端启动信令，等目录中出现 `id_ed25519.pub` 后，再在第二个终端启动中继。保持两个进程运行。

| 操作 | Linux | Windows PowerShell |
| --- | --- | --- |
| 终端 1 · 启动信令 | `./hbbs -k _ -r desk.example.com:21117` | `.\hbbs.exe -k _ -r desk.example.com:21117` |
| 终端 2 · 启动中继 | `./hbbr -k _` | `.\hbbr.exe -k _` |
| 终端 3 · 读取公钥 | `cat id_ed25519.pub` | `Get-Content .\id_ed25519.pub` |

### 3. 配置并启动账号服务

在第三个终端所在的服务端目录编辑 `meetdesk-server.json`。保留模板的其他字段，填写下列值。

| 配置项 | 填写内容 |
| --- | --- |
| `accounts` | 把示例用户名 `owner` 和占位密码换成客户端登录用的账号和独立强密码。 |
| `transport.rendezvous` | 信令地址，例如 `desk.example.com:21116`。 |
| `transport.relay` | 中继地址，例如 `desk.example.com:21117`，与上一步的 `hbbs -r` 一致。 |
| `transport.key` | 上一步读出的整行公钥文本。私钥 `id_ed25519` 留在传输主机上。 |
| `devicesFile` | 保存设备登记信息的可写文件，建议使用绝对路径。 |

**直接提供 HTTPS** 时，保留模板的 `listen` 值 `0.0.0.0:8443`，将 `tlsCert` 和 `tlsKey` 分别设为证书链和私钥的实际路径，并放行 `8443/TCP`。Windows 的 JSON 路径可以使用正斜杠，例如 `C:/MeetDesk/certs/fullchain.pem`。

**已有 HTTPS 反向代理** 时，可由代理对外监听 `443/TCP`。若代理与账号服务同机，将 `listen` 改为 `127.0.0.1:8080`，移除 `tlsCert` 和 `tlsKey` 两个字段。在代理中将该域名的 `/` 及其子路径原样转发到 `http://127.0.0.1:8080`，包括整个 `/v1/`。

保存后启动一个账号服务实例，并保持运行。

| Linux | Windows PowerShell |
| --- | --- |
| `./meetdesk-server ./meetdesk-server.json` | `.\meetdesk-server.exe .\meetdesk-server.json` |

### 4. 从客户端验证部署

1. 从客户端所在网络访问 `https://desk.example.com:8443/`，应能打开 MeetDesk 首页。使用上述反向代理时，地址为 `https://desk.example.com/`。
2. 在同一浏览器打开该地址下的 `/v1/devices`。未登录时应返回 HTTP `401`。也可运行 `curl -i https://desk.example.com:8443/v1/devices` 查看状态码；Windows PowerShell 使用 `curl.exe`。
3. 在控制端和被控端填写同一个 HTTPS 地址，使用配置的账号登录。在被控端开启「允许同账号设备访问本机」，从控制端的设备卡片进入桌面，确认能建立会话。

长期运行时，将三个进程交给系统进程管理器，保持与首次启动相同的工作目录。限制账号配置和私钥的读取权限，备份配置、设备登记文件以及信令服务生成的密钥和数据库。升级时保留这些文件。

在浏览器访问账号服务的 `/` 可打开首页。服务优先返回进程运行目录中的 `index.html`，文件更新后刷新浏览器即可看到。没有该文件时，可通过配置中的 `indexHtml` 字符串设置首页 HTML。两者都未设置时，服务返回内置的 MeetDesk 欢迎页和 GitHub 仓库链接。通过反向代理访问首页时，也需要转发 `/`。

### 信令和中继

如使用 WSS，把反向代理的 TLS 地址填到 `transport.rendezvous` 与 `transport.relay`，分别转发到 OSS 的 `21118` 和 `21119`。开启 `transport.websocket`，并在 `transport.registration` 填写原生注册地址。

默认并行尝试局域网、IPv6、UPnP、已启用的原生打洞方式和 WebRTC ICE。ICE 通过账号服务在授权会话内交换候选地址，支持原生信令和 WSS 部署。部署自托管 STUN 后，在 `transport.iceServers` 填入客户端可访问的地址，例如 `stun:stun.example.com:3478`，供两端发现 IPv4 NAT 的公网映射。配置为空时，ICE 仍可尝试设备自身的接口地址。设置 `transport.enableWebrtc` 为 `false` 可关闭 ICE。

任一路径完成加密握手即可使用 P2P。ICE 启用时前台直连最多等待 5 秒，关闭时最多等待 1 秒，超时后使用中继。桌面会话会在后台重试直连，成功后在原窗口通过新连接重新认证。使用会话虚拟屏期间保留当前连接。局域网直连需要被控端防火墙允许 RustDesk 会话引擎接收 TCP 连接（Windows 便携版为 `meetdesk-rustdesk.exe`）。设置 `transport.forceRelay` 为 `true` 可直接使用中继。启用 ICE 需要更新两端客户端和 MeetDesk 账号服务。

账号服务保留设备登记。重启账号服务后需重新登录。使用此前版本的设备文件和原安装密钥可继续使用原有设备记录。

## 内置串流

Sunshine、Moonlight Qt 及各自使用的 GameStream 协议源码保存在 `vendor/`。被控端沿用 Sunshine 的平台采集和 FFmpeg 编码链路，控制端沿用 Moonlight 的传输和解码。两种内核共用 MeetDesk 的视频区域、设备名称、显示器标签、虚拟屏、信号、连接时长和控制中心。键鼠和音频由同一 MeetDesk 会话处理。

桌面控制会话默认勾选「控制中心 → 更多 → 远控窗口禁用输入法」，将远控画面中的按键交给被控端输入法处理。需要使用本机输入法时可取消勾选，之后的会话会记住上次选择。登录框、远程终端等其他输入区域仍可使用本机输入法。

控制中心中的目标码率、帧率和被控端分辨率对两个内核生效。RustDesk 按屏幕尺寸将目标码率转换为编码质量，且仍会根据链路自适应。Moonlight 将目标传给 Sunshine，解码后的画面交由同一个会话窗口显示。当前 Sunshine 视频仍通过 GameStream 封装，数据经过现有的加密 RustDesk 会话，RustDesk 自身的视频编码路径可随时接续。

桌面会话的「控制中心 → 画质 → 弱网 1M」适合带宽紧张时操作。Moonlight 保持桌面比例，将视频长边限制为 960 像素；使用自动帧率时最高 20 fps。需要看小字时，可切到「自定义码率」并设为 1 Mbps，以原有串流尺寸发送。手动指定帧率会覆盖自动帧率限制。

带宽更紧张时，可选「极弱网 500 kbps」。Moonlight 将视频长边限制为 640 像素，自动帧率最高 15 fps。支持 500 kbps 实时调参的主机可在原连接内切换，较早的主机会重新协商。两档都保留远端桌面分辨率。

```sh
bash tools/build-streaming.sh all
```

Linux 的构建产物放在 `bin/linux/streaming/`，其他平台放在 `bin/streaming/`。源码构建需要 Qt 6、CMake、Node.js、编译器及各平台的构建库。构建脚本会验证并缓存固定版本的第三方 FFmpeg、SDL 等构建依赖，Sunshine 的 Web 界面使用锁定的 npm 依赖。macOS 使用 Xcode 和带 Qt Quick、SVG 的 Qt 6，另需 OpenSSL、Opus、miniupnpc 及 pkg-config。Windows 分别在 Qt/MSVC 环境构建 Moonlight、在 MSYS2 UCRT64 构建 Sunshine。Linux 使用发行版的 Qt、SDL、FFmpeg、Vulkan 头文件和抓屏依赖。源码版本与本地改动见 [vendor 说明](vendor/README.md)。

macOS 打包脚本会把两套组件放入 `MeetDesk.app/Contents/Helpers/`。使用散装客户端时，把 `streaming/` 放在 `meetdesk` 和 `meetdesk-native` 同级。

1. 在被控端登录 MeetDesk 并开启「允许同账号设备访问本机」。macOS 权限面板也会检查内置 Sunshine 的录屏权限。
2. 在控制端的设备列表选择「进入桌面」。MeetDesk 自动启动两端串流组件，使用本次授权生成的临时凭据建立连接。两端升级客户端及内置组件后即可使用，无需 PIN、手动配对或开放串流防火墙端口。
3. 可在会话窗口的「控制中心 → 更多 → 远控内核」手动切换。切换内核时保留当前窗口和显示器。切换显示器时，RustDesk 立即开始发送目标屏幕，Moonlight 首帧就绪后在原窗口接续。组件缺失、启动失败或串流中断时，MeetDesk 使用 RustDesk。点击会话标题栏的信号图标可查看当前内核及详细统计。

注销、关闭被控端访问、移除设备或结束会话会关闭受该会话管理的串流。Sunshine 的串流端口仅绑定本机回环地址，管理页及设备发现已从运行流程移除。

## Windows 安装版

Windows x64 安装版使用 MSI。安装时确认 Windows 管理员授权后，程序会安装到 64 位 Program Files 下的 MeetDesk 目录，并清理安装用户的便携版登录任务和旧自启动项。便携版同级的 `data/` 保留在原处。

首次安装或升级成功后，MeetDesk 会在安装用户当前已登录的桌面打开主窗口，即使该用户关闭了登录自启动。此操作不会更改登录偏好。修复安装和后续登录仍按原设置启动。

MeetDeskDevices 服务以 LocalSystem 运行。用户登录时，服务在该用户的桌面会话内按其账户可用的最高权限启动客户端。默认开启登录自启动，可以在客户端设置中关闭。管理员账户的串流主机可启动 LocalSystem 桌面助手，供已授权的 Sunshine 会话在切换至 Windows 安全桌面时使用。

从「设置 → 应用 → 已安装的应用」卸载时，Windows Installer 使用管理员权限停止服务和安装目录内的客户端进程，并移除程序文件。交互卸载默认保留当前用户数据。选择删除会清理安装版的登录凭据、设备配置、偏好设置和诊断文件。升级和静默卸载都保留用户数据。

生成 MSI 时会检查客户端、设备服务、维护 DLL 和串流两端的接口标记。若提示组件不兼容，重新构建对应组件并更新 ZIP。安装和修复时会在启动服务前核对六个核心程序的 SHA-256、LocalSystem 账户、自动启动类型及程序路径，并等待服务进入运行状态。此检查无法确认用户登录后的桌面助手能否出画，仍需按[安全桌面验收步骤](docs/remote-kernels.md#Windows-安全桌面的实机验收)测试。

发布时先通过现有 Windows 打包流程生成客户端 ZIP，再在安装了 msitools（含 `wixl`）及 Python 包 `pefile` 的构建机上运行以下命令。版本号应与客户端发布版本一致，升级发布时递增。

```sh
python3 tools/package-windows-installer.py dist/MeetDesk-Portable-windows.zip --version 0.4.0
```

## Windows 便携版

| 包内程序 | 职责 |
| --- | --- |
| `MeetDesk.exe` | Qt 桌面入口，启动控制台和会话窗口 |
| `meetdesk-core.exe` | MeetDesk 客户端核心，负责登录、设备列表和会话进程管理 |
| `meetdesk-rustdesk.exe` | RustDesk 会话引擎，处理远控连接和文件传输；被控端局域网直连时放行此程序 |
| `streaming/sunshine/meetdesk-sunshine.exe` | 被控端采集、编码和发送画面 |
| `streaming/moonlight/meetdesk-moonlight.exe` | 控制端接收、解码和显示画面 |

三个引擎由客户端按需启动。串流程序与各自的 DLL、插件和资源放在同一组件目录。便携版按会话启动 Sunshine，打包时省略独立安装脚本和 Windows 服务启动器。

先构建 Qt 控制台。将同一架构的 `meetdesk-native.exe` 和编译好的 Windows `streaming/` 放入 `bin/`，保留脚本生成的 `bin/desktop/`，执行 `python tools/package-windows.py` 生成便携 ZIP。将完整目录解压到普通用户可写的位置，双击 `MeetDesk.exe`。便携包通过同级的 `portable.dat` 启用便携模式，将设备身份、RustDesk 配置和 Moonlight 的本地设置保存在同级 `data/` 目录。也可用 `--portable` 启用该模式。

Windows 默认用普通权限启动。登录页和设备主界面的「以管理员身份重启」会发起系统 UAC 确认。确认后旧实例结束会话，新实例接着启动，需要重新登录。取消 UAC 会回到原窗口。防火墙放行与驱动安装属于 Windows 系统配置。

如需在远控中查看 Windows 锁屏和解锁界面，请先在被控端以管理员身份启动 MeetDesk，登录 MeetDesk 并保持客户端运行。

## 虚拟显示器和超级屏

被控端与控制端都升级后，在远控窗口点击显示器旁的 `+` 添加扩展屏，或从显示器菜单启用「超级屏」。超级屏独占一个虚拟屏，关闭它或结束会话时会恢复原有显示器。macOS 使用运行时检测的系统虚拟显示器接口。

Android 控制端可从「操作 → 显示 → 虚拟显示屏」添加扩展屏，再到「显示屏」选择要操作的桌面。选中本会话创建的屏幕后可单独移除，也可以一次移除本会话的全部扩展屏。显示器列表中的 Hz 表示主机刷新率，实际串流帧率可在「网络状态」查看。

Windows x64 便携包在 `display-driver/` 中附带签名的 Virtual Display Driver。首次创建显示器时可在被控端选择「以管理员身份重启」，并确认 Windows 的驱动安装提示。控制端与被控端均更新后，P2P 连接会先使用同一会话授权登录，再接管当前显示器。交接期间窗口保留最后一帧。

首次使用 MttVDD 超级屏时，Windows 被控端会自动配置机器级硬件指针，避免远程画面重复显示鼠标。首次写入需要管理员权限；已有的较大指针尺寸会保留。

默认驱动来自 [Virtual Display Driver 25.7.23](https://github.com/VirtualDrivers/Virtual-Display-Driver/releases/tag/25.7.23)。如需使用自建的 MeetDeskDisplay，可在安装 WDK 的 Visual Studio Developer PowerShell 中运行 `tools/build-display-windows.ps1`，完成硬件驱动签名后，将 INF、DLL、CAT 放入 `bin/display-driver/` 再打包。

## 网络和代理

登录页的「网络设置」和「设置 → 网络」均可选择不启用代理、使用系统代理或自定义代理。默认为直连。自定义地址支持带端口的 HTTP、HTTPS 和 SOCKS5，例如 `http://127.0.0.1:7890`。登录后修改设置，下次登录或重连时生效。

系统模式按账号服务器地址查询系统代理。当选中代理时，账号请求和原生会话使用该代理，远控走中继。macOS 在直连和系统模式下会检查账号服务器是否位于当前 Wi-Fi 或以太网的直连子网。匹配时，账号请求以及同子网的原生 TCP、UDP 连接绑定到对应接口。自定义模式使用指定的代理。

## 远程播放音量

会话中打开「控制中心 → 声音」，拖动「播放音量」可调整控制端播放响度。Windows 版本号 20348 及以上的被控端在默认桌面音频模式下，采集各应用送出的声音，系统主音量调低或静音后仍可传声。应用自身的音量仍然生效。无法启动该采集接口时会回退到输出设备回环采集，响度可能受该设备影响。

## Windows 虚拟音频

Windows 被控端使用 [VB-CABLE](https://vb-audio.com/Cable/) 接收控制端的麦克风。请从官网获取驱动，按厂商说明在被控机安装并重启。MeetDesk 不捆绑驱动，也不会更改 Windows 默认设备。在「设置 → 音频」选择模式，点击「检测设备」，保存并重新连接，再打开控制端远控标题栏的麦克风。

- **VB-CABLE 标准版**：被控端应用使用原来的扬声器，麦克风选 CABLE Output。MeetDesk 采集桌面声音，将远端语音写到 CABLE Input。不要将 CABLE Input 设为系统默认扬声器，以免桌面声音混入麦克风。
- **VB-CABLE A+B**：需要单独获取 A+B。被控端应用的扬声器选 CABLE-A Input，麦克风选 CABLE-B Output。MeetDesk 只采集 A 线播放的声音，将远端语音写到 B 线。

旧版自研驱动的开关不会自动迁移。关闭虚拟麦克风后恢复普通音频路径。

## 客户端远程调试

在已授权的远程终端中，从被控端客户端目录运行 `cmd /c "MeetDesk.exe --diagnostics-json | more"`，可读取当前桌面的显示器、刷新率、缩放比例、随包驱动文件和会话日志目录。两端任一端可在「设置 → 杂项 → 会话调试」开启串流日志。主机和控制端的日志分别记录视频转发队列收到的累计字节数（`relay_video_bytes`）和未能入队的累计字节数（`relay_queue_drop_bytes`）。可比较同一会话相邻样本的增量，检查哪一端出现队列积压。Windows 虚拟屏操作失败时，控制端提示会显示被控端返回的失败阶段和错误码（如有）。

MSVC 构建会在 Qt 构建目录生成与客户端匹配的 `MeetDesk.pdb`。需要断点调试时，在目标电脑运行 Visual Studio Remote Debugger，使用 Windows 身份验证，从开发机附加到目标窗口对应的 `MeetDesk.exe` 进程，并加载同次构建的 PDB。

## 项目文档与许可证

- [技术报告](docs/technical-report.md)介绍会话授权、连接路径、采集、编解码和界面呈现。
- [内置源码说明](vendor/README.md)记录上游版本、固定提交和构建适配。
- MeetDesk 采用 AGPL-3.0-or-later，见[项目许可证](LICENSE)。第三方源码、依赖、资源与设计参考见[第三方版权与引用](THIRD_PARTY_NOTICES.md)。
