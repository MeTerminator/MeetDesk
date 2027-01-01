# MeetDesk

MeetDesk 是面向个人设备的自托管远程桌面。电脑、安卓和 iOS 设备登录同一个自建账号服务后，可从设备列表发起远程控制、观看、文件传输、端口映射和终端会话。

- **设备和权限**　MeetDesk 账号服务管理设备登记、在线状态、同账号访问与会话授权。
- **[锁定客户端](#锁定客户端)**　每台设备可单独设置锁定密码，锁定后保留已开启的被控能力，禁止使用本机发起连接或查看设备列表。
- **远程桌面**　RustDesk 建立加密会话，支持直连和中继。进入桌面时可优先使用 Sunshine 与 Moonlight 串流，串流组件不可用时由 RustDesk 接续。观看模式在被控端限制输入。
- **[Headless 无头模式](#headless-无头模式)**　Windows、macOS 和 Linux 主机可以通过命令行登录，向同账号设备提供文件传输、终端和端口映射。
- **桌面客户端**　macOS、Windows 和 Linux 使用 Qt Widgets，提供设备分组、远控控制中心、双栏文件传输和远程终端。
- **[无线副屏](#无线副屏)**　在电脑上邀请同账号的手机或平板，确认后将窗口拖到可触控的扩展桌面。
- **[iOS 客户端](ios/README.md)**　支持 iPhone 和 iPad 发起远控、观看、文件传输、端口映射与终端会话，不开放本机被控。
- **安卓客户端**　支持从手机连接桌面，也支持将手机屏幕共享给同账号设备。文件、端口映射和隔离终端可在开启共享时一并授权。

[快速开始](#快速开始) · [构建](#构建) · [服务端部署](#服务端部署) · [内置串流](#内置串流) · [第三方版权与引用](THIRD_PARTY_NOTICES.md)

## 快速开始

1. 按[服务端部署说明](#服务端部署)准备 MeetDesk 账号服务和 RustDesk 信令、中继服务，从 [最新发布页](https://github.com/MeTerminator/MeetDesk/releases/latest) 下载对应平台的客户端。如需自行编译，见[构建说明](#构建)。
2. 在控制端和被控端打开 MeetDesk，填写同一个账号服务 HTTPS 地址并登录同一账号。macOS 打开 `MeetDesk.app`，Windows 运行 `MeetDesk.exe`，Linux 运行 `meetdesk`。使用私有 CA 时，可通过客户端参数 `--ca /path/to/ca.pem` 指定 CA 证书。
3. 在被控电脑的「设置」中开启「允许同账号设备访问本机」，并保持客户端运行。macOS 首次开启时按提示授予录屏和辅助功能权限。Windows、macOS 和 Linux 的访问开关由账号服务按账号和设备保存。客户端按服务器、账号和设备缓存设置，离线时缓存仅供查看。重新登录并上线后以服务端设置为准。升级时请先更新账号服务。已有 Windows 设置保留，macOS 和 Linux 如果没有服务端记录，需重新勾选并保存一次。
4. 在控制端打开设备卡片，选择「进入桌面」「观看模式」「文件传输」「端口映射」或「终端」。账号服务持续核验会话。关闭访问或移除设备会撤销授权。
5. 退出 MeetDesk 会停止远程访问，重新打开后自动恢复登录。选择「退出登录」会清除本机登录。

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

- **macOS**：安装 Xcode、CMake 和包含 SVG 模块的 Qt 6.5 或更新版本，在目标架构执行 `QT_DIR=/path/to/qt bash tools/build-desktop-macos.sh`。如果 CMake 已能找到 Qt，可省略 `QT_DIR`。`bin/desktop/MeetDesk.app` 是打包用的中间产物。按照下方的 macOS 签名说明打包。最低 macOS 版本取决于构建时使用的 Qt、动态库和内置助手。
- **Windows**：安装同架构且包含 SVG 模块的 Qt 6.5 或更新版本、CMake、Visual Studio C++ 工具链及 Rust MSVC 工具链。在 Visual Studio Developer PowerShell 中执行 `powershell -File tools/build-desktop-windows.ps1 -QtDir C:/Qt/6.x.x/msvc2022_64`，把路径替换为实际的 Qt 安装目录。脚本将 Qt 应用、Rust 核心及 Qt 运行库部署到 `bin/desktop/`。
- **Linux**：使用 Qt 6（含 SVG）、CMake、Rust 和原生引擎开发库。在 Debian 13 运行 `bash tools/build-desktop-linux.sh`，然后运行 `bin/linux/meetdesk`。执行 `bash tools/package-linux.sh` 可生成当前架构的 Debian 包；用 `sudo apt install ./dist/MeetDesk-0.5.0-$(dpkg --print-architecture).deb` 安装。在已登录的图形会话中启动 MeetDesk。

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

在 Wayland 桌面上，从已登录的图形会话启动 MeetDesk。被控端需要 PipeWire、GStreamer 的 PipeWire 插件和对应桌面的 XDG Desktop Portal 后端。首次连接时，在系统对话框选择屏幕；远控还需允许远程交互。桌面声音通过 PulseAudio 或 PipeWire 的 PulseAudio 兼容服务传输。

桌面应用在同级目录启动 Rust 核心和 RustDesk 会话引擎。可用 `--engine PATH` 指定会话程序。

**手机扫码登录电脑**

1. 在电脑登录页手动填写账号服务的 HTTPS 地址，点击「手机扫码登录」。无需填写账号和密码。
2. 在已登录同一服务的 Android 或 iOS 客户端打开「我的 → 扫码登录电脑」，允许相机访问，扫描电脑屏幕上的二维码。
3. 在手机上核对电脑名称和六位核对码，点击「确认登录」。回到电脑核对账号，点击「确认登录」。

二维码由服务端生成，两分钟内有效，只能使用一次。请勿扫描别人发来的二维码。取消、拒绝或超时后，重新点击「手机扫码登录」即可获取新码。手机只向当前登录的账号服务发送授权请求。Headless 设备仍使用命令行登录。

登录后，账号服务签发访问令牌和长期有效的刷新令牌。重新启动客户端、访问令牌过期或账号服务重启后，客户端自动续期。网络临时中断时会重试。在其他设备上移除本机后，本机下次访问会返回登录界面。主动退出、修改账号密码或移除设备后，需要重新输入密码。

macOS 和 Windows 关闭主窗口后仍可按原有共享权限接受远程连接。点击 macOS Dock 或菜单栏图标、Windows 系统托盘图标可恢复窗口。在应用菜单或托盘菜单选择「退出 MeetDesk」可结束后台运行。「设置 → 常规 → 开机自启动」会在当前用户登录系统后后台启动客户端；客户端会自动恢复有效的登录。Windows 便携版在每次登录时请求 UAC 授权，确认后以管理员身份启动，取消则跳过本次后台启动。

macOS 唤醒后会重新检查网络路径和本机在线状态。网络恢复后，客户端会重新连接，并恢复本次登录期间已开启的同账号访问。如果服务器已撤销当前会话，需要重新登录。

macOS 将服务器地址、账号、设备标识和刷新令牌保存在 `~/Library/Application Support/MeetDesk/saved-login.json`，文件权限为 0600。Windows 和 Linux 桌面版使用系统凭据库，Linux 需要支持 Secret Service。升级前请先更新账号服务。旧版保存的账号密码不会用于自动登录，升级后请手动登录一次。

### macOS 签名和覆盖更新

首次安装请把 MeetDesk 拖入「应用程序」再打开，按提示授予辅助功能和录屏权限。需要使用串流时，Sunshine 助手也需要录屏权限。更新时先从菜单中退出 MeetDesk，再覆盖 `/Applications/MeetDesk.app`，不要直接从磁盘映像运行。

从临时签名版（包括 v0.5.0 的原始发布包）首次切换到 Developer ID 版时，可能需要重新授权一次。后续版本应使用同一开发团队、同一分发方式和固定标识符。macOS 根据[代码签名的指定要求](https://developer.apple.com/documentation/xcode/creating-distribution-signed-code-for-the-mac/)识别更新。系统要求定期确认、用户撤销权限或更换签名身份后，仍需按提示操作。

发布者在签名 Mac 上选定团队。将 `TEAM_ID` 替换为实际的 Apple 开发者团队 ID。设置只保存在本地仓库。若同一团队有多张有效证书，可通过 `MACOS_CODESIGN_IDENTITY` 指定 Developer ID Application 证书的完整名称或指纹。

```sh
security find-identity -v -p codesigning
git config --local meetdesk.macosTeamID TEAM_ID
```

- 本地构建后执行 `MEETDESK_NATIVE_BIN=/path/to/meetdesk-native bash tools/package-macos.sh`，打包同架构的原生引擎和 `bin/streaming/` 下的串流组件。仅测试时可显式设置 `MACOS_CODESIGN_IDENTITY=-` 生成临时签名包。
- GitHub Actions 只生成临时签名的 `-adhoc.dmg`。核对工作流的提交，在签名 Mac 上将该文件放到仓库根目录，执行本次工作流摘要中的 `python3 tools/sign-macos.py --dmg … --sha256 …`。脚本会核对输入文件、逐层签名并检查主应用、核心、原生引擎和两个助手的身份，无需重新编译或上传私钥。
- 仅在本机使用时，可为 `tools/package-macos.sh` 或 `tools/sign-macos.py` 添加 `--local-only`。生成的 `-local.dmg` 使用 Developer ID 签名，不请求联网时间戳，不提交公证。此包仅供本地使用，请勿上传。
- 对外发布前，请将 `dist/` 中不带 `-adhoc` 或 `-local` 后缀的签名 DMG 送交 [Apple 公证](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)，装订公证票据后再计算发布校验值。

### 锁定客户端

先升级 MeetDesk 账号服务，再升级要锁定的客户端。请通过 HTTPS 连接账号服务。每台设备都在本机设置和使用自己的锁定密码，独立于 MeetDesk 账号密码和被控电脑的系统登录密码。

| 客户端 | 锁定入口 | 设置或修改密码 |
| --- | --- | --- |
| Windows、macOS、Linux | 主界面左下方「锁定客户端」，也可用 Ctrl+Shift+L，macOS 用 ⌘⇧L | 设置 → 安全 |
| Android | 首页或「我的」中的锁定入口 | 我的 → 设置锁定密码 / 修改锁定密码 |
| iPhone、iPad | 我的 → 客户端安全 → 锁定客户端 | 我的 → 客户端安全 |

首次锁定会提示输入两次新密码。密码需为 8–128 个字符，不能全为空白或包含控制字符。修改密码需要原锁定密码。锁定后只显示锁定页和脱敏账号，点击「立即解锁」并联网验证锁定密码即可恢复。重启或重新登录不会解除锁定。若原账号会话失效且无法自动续期，先验证原账号，再解锁。

锁定会断开本机发起的会话并撤销授权。服务端拒绝设备列表、壁纸、设备管理、更改共享设置及发起或续期远控、观看、文件传输、远程终端和端口映射等操作。解锁后需要重新发起连接。其他已授权设备仍可按原共享权限访问本机。锁定不主动打开共享，也不会锁定操作系统。请保持客户端运行和网络在线。Android 仍需系统屏幕共享授权，iOS 本身不支持被控。

账号服务在设备登记文件中保存锁定状态和带随机盐的 Argon2id 密码哈希。验证失败后同一设备每分钟最多尝试 5 次，重新登录不会重置这一限制。客户端不保存锁定密码。断网时无法完成服务端验证，客户端会保留锁定提示，恢复联网后再确认。锁定范围是同一账号下的本次安装，不能阻止拥有系统权限的人清除应用数据或重新安装。请保护并备份服务端设备登记文件。

### 被控电脑的系统登录密码

在控制端为每台 Windows 或 macOS 电脑单独保存系统登录密码。它与上面的 MeetDesk 账号密码分开管理。请只为信任的电脑启用，Windows 请使用账号密码，不能用 PIN。

| 控制端 | 在控制桌面中保存、更新或清除 | 每次使用已保存的密码 |
| --- | --- | --- |
| Android | 操作 → 安全 → 电脑登录密码与解锁 | Android 11 及以上可用本机锁屏凭据或强生物识别，Android 9–10 需要强生物识别。需支持硬件强制验证的 Android Keystore |
| iPhone、iPad | 操作 → 会话设置 → 安全 → 自动解锁 | 使用 Face ID、Touch ID 或本机锁屏密码。密码仅保存在本机钥匙串，移除锁屏密码后需重新保存 |
| 桌面客户端 | 控制中心 → 安全状态 → 系统密码与解锁 | macOS 使用系统身份验证，支持且已配置的 Windows 11 使用 Windows Hello。其余 Windows 环境和 Linux 需手动确认使用 |

手机端在电脑报告锁屏时显示解锁按钮，点击后发起本机验证。未保存密码时可从按钮进入设置。会话中锁屏状态的实时更新需要升级被控端。控制端只检查是否已保存。被控电脑报告锁屏或登录界面时，按提示验证后才会解密并通过当前加密连接填入密码。请确认远端选中了正确的用户和密码输入框。取消验证仍可继续远控。兼容解锁协议但未报告锁屏状态的旧主机可在上述菜单中手动发起。Windows 若看不到锁屏，请检查被控端是否已用管理员权限启动。

连接**已登录但锁屏**的电脑终端时，请将两端升级到支持终端验证的版本。60 秒内手动输入当前系统用户的密码，或验证本机身份后使用已保存的密码。手动输入时可勾选在验证通过后保存。被控端通过系统接口校验，屏幕保持锁定，密码不会输入终端或经过剪贴板。尚未登录桌面时请先在被控电脑登录。未锁屏的终端、Headless、观看、文件传输及端口映射均不使用已保存的密码。

密码按账号服务、账号、被控设备及其签名公钥隔离。Android 和桌面端使用 AES-256-GCM 加密，密钥由本机系统凭据库保管，Linux 需要 Secret Service。无法安全保存时可手动输入。升级后手机端会清除旧版免验证的 Windows 解锁密码，请重新保存。

### Headless 无头模式

将 `meetdesk-headless` 和同目录的原生引擎安装到被控主机。账号、信令和中继仍按[服务端部署](#服务端部署)配置。主机不需要显示器、已登录的桌面、Qt、Sunshine 或 Moonlight。共用的原生引擎仍会链接系统图形库，无头模式会跳过桌面初始化和屏幕采集。桌面版和无头版分别登记设备。无头版只接受同账号的**文件传输、交互式终端和 TCP 端口映射**。主机会拒绝远控和观看，升级账号服务后服务端也会拒绝签发这两种授权。

以下示例中的 `owner` 是 MeetDesk 账号，请替换为自己的账号和服务器地址。使用专用的低权限系统用户登录并运行服务。**同账号控制端可以用这个用户的权限读写文件、执行命令和访问主机可达的端口**，也可能访问该用户保存的登录凭据。

- `login SERVER USER [--ca PEM]` 验证账号并保存刷新令牌。按提示输入密码或通过标准输入提供一行密码。远程服务要求 HTTPS，回环地址允许 HTTP。使用私有 CA 时，保留服务用户能读取的证书文件。
- `run` 在前台运行，信令上线后自动开启共享。按 Ctrl+C 停止。安装开机任务后由系统管理进程，启动失败时会重试。
- `logout` 删除本地登录凭据，保留同目录的设备标识 `device-key`。修改或清除凭据前先停止服务，再以运行服务的用户操作。

macOS 和 Linux 在 `~/.config/meetdesk-headless/login.json` 中保存账号、设备标识和刷新令牌，目录权限为 0700，文件权限为 0600。Windows 在 `%LOCALAPPDATA%\MeetDeskHeadless\login.dat` 中保存当前用户的 DPAPI 加密数据。不要把登录目录复制给其他用户或设备。

#### macOS Headless

在安装了 Rust、Xcode 和原生引擎开发库的 Mac 上，从仓库根目录执行 `bash tools/build-headless-macos.sh`。输出位于 `bin/macos-headless/`，可将 `dist/MeetDesk-Headless-*-macos-*.tar.gz` 解压到同架构的 Mac。已有编译好的新版引擎时可通过 `MEETDESK_NATIVE_BIN` 指定路径。

在解压后的 `macos-headless` 目录中，以准备运行服务的普通用户执行以下命令。只有安装和管理系统服务需要 sudo。

```sh
./meetdesk-headless login https://desk.example.com:8443 owner
sudo bash ./service.sh install "$(id -un)"
sudo launchctl print system/com.meetdesk.headless
```

安装脚本把程序复制到 `/Library/MeetDeskHeadless`，注册系统 LaunchDaemon，指定普通用户运行并立即启动。服务随系统启动，无需登录图形桌面。若开机停在 FileVault 解锁界面，需先解锁系统卷。文件访问仍受 macOS 隐私权限限制。日志位于 `/var/log/meetdesk-headless.log`。

```sh
cd /Library/MeetDeskHeadless
sudo bash service.sh stop
# 暂停后可用 sudo bash service.sh start 恢复。要清除登录并卸载，继续执行
./meetdesk-headless logout
sudo bash service.sh uninstall
```

#### Windows Headless

在装有 Rust MSVC、Python 和原生引擎开发库的 Visual Studio Developer PowerShell 中执行 `.\tools\build-headless-windows.ps1`。可用 `-NativeBin` 指定已编译的新版引擎。将 `dist\MeetDesk-Headless-windows.zip` 解压到固定位置，建议使用普通用户只读的 `C:\Program Files\MeetDesk-Headless`。远程终端需要系统支持 ConPTY。

用准备运行任务的普通 Windows 用户打开 PowerShell，进入安装目录，先登录 MeetDesk。

```powershell
.\meetdesk-headless.exe login https://desk.example.com:8443 owner
```

再用管理员 PowerShell 进入同一目录，将 `deskuser` 替换为上一步的 Windows 用户名。按提示输入该 Windows 账户的密码，不能使用 PIN。任务计划程序会保存启动所需的系统凭据，使用该用户的受限权限在开机时运行任务。安装后会立即启动，无需交互式桌面登录。

```powershell
.\Manage-MeetDeskHeadless.ps1 -Action Install -User .\deskuser
.\Manage-MeetDeskHeadless.ps1 -Action Status
```

管理员可用 `-Action Stop` 停止并禁用任务，用 `-Action Start` 重新启用并启动。修改 Windows 密码后请先停止再重新安装任务。用 `-Action Uninstall` 移除任务，再由原普通用户执行 `.\meetdesk-headless.exe logout` 清除登录凭据。

#### Linux Headless

无需 X Server、Wayland 合成器、Xvfb 或桌面钥匙串。共享的 RustDesk 原生引擎仍链接 GTK、X11 等客户端库，Debian 包会声明这些运行库依赖。在 Debian 13 上准备上文的原生构建依赖，可省略 `qt6-base-dev` 和 `qt6-svg-dev`。在仓库根目录构建并安装当前架构的包。

```sh
bash tools/build-desktop-linux.sh headless
bash tools/package-linux.sh headless
sudo apt install --no-install-recommends ./dist/MeetDesk-Headless-0.5.0-$(dpkg --print-architecture).deb
```

在普通用户的 SSH 或本地终端执行以下命令。`enable-linger` 让用户服务在开机时启动，退出 SSH 后继续运行。

```sh
meetdesk-headless login https://desk.example.com:8443 owner
sudo loginctl enable-linger "$(id -un)"
systemctl --user daemon-reload
systemctl --user enable --now meetdesk-headless.service
systemctl --user status meetdesk-headless.service
```

用 `journalctl --user -u meetdesk-headless.service -f` 查看日志。要关闭自启并清除凭据，执行以下命令。

```sh
systemctl --user disable --now meetdesk-headless.service
meetdesk-headless logout
```

#### Headless 端到端测试

在隔离的测试环境中，将 `hbbs`、`hbbr`、`meetdesk-server`、`meetdesk-native` 和 `meetdesk-headless` 加入 PATH，使用普通用户和 Python 3.11 或更高版本执行 `python3 tests/headless.py`。若主机名解析为回环地址，设置 `MEETDESK_TEST_RELAY_IP` 为本机局域网 IPv4 地址。测试启动临时服务，通过中继校验终端、文件双向传输、端口映射、桌面授权拒绝以及服务重启，不注册开机任务。macOS 上如果有 `sandbox-exec`，测试还会阻止被控进程访问 WindowServer 和剪贴板服务。

### 安卓构建与使用

需要 JDK 21、Android SDK Platform 36 和 NDK 28.2.13676358。构建会从仓库内的协议定义生成 Java 类。Android 8.0 起可安装。

```sh
cd android
./gradlew assembleDebug
adb install -r build/outputs/apk/debug/MeetDesk-debug.apk
```

1. 打开 MeetDesk，填写账号服务的 HTTPS 地址和账号。如果服务使用私有 CA，点「选用私有 CA」导入 CA 证书。
2. 在设备卡片选择进入桌面、观看、文件、映射或终端。文件通过系统选择器上传或保存。可以新建远端目录，也可以长按条目重命名或删除。映射监听手机的 `127.0.0.1`，本机端口填 `0` 可自动分配。在远控画面点「操作 → 会话工具」也可以打开文件传输、远程终端或端口映射，关闭工具后返回原来的远控画面。终端支持交互键盘和「输入行」。连接支持终端恢复的桌面主机时，「保留会话并断开」会让远端进程继续运行。同一手机重连后可继续操作原来的标签页。需要结束进程时，在会话标签菜单中选择「关闭当前会话」。旧版主机断线后仍可查看本次收到的输出。
3. 要让桌面访问手机，点「共享本机屏幕」并确认系统录屏提示。成功开始共享后，账号服务按账号和设备保存共享面板选项，手机保留本地缓存。登录时优先读取服务端设置，重启后不会自动开始录屏。远端点击或拖动还需要在系统无障碍设置中启用「MeetDesk 触屏控制」。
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

在 [v0.5.2 发布页](https://github.com/MeTerminator/MeetDesk/releases/tag/v0.5.2) 下载 Linux amd64 的 `MeetDesk-Server` 压缩包。升级时请先备份配置、设备数据、数据库和密钥，保留原来的工作目录。以下命令用于首次部署。请在持久、可写的目录操作，后面的命令都从解压出的服务端目录运行。

**Linux amd64**

```sh
umask 077
curl -fLO https://github.com/MeTerminator/MeetDesk/releases/download/v0.5.2/MeetDesk-Server-0.5.2-linux-amd64.tar.gz
tar -xzf MeetDesk-Server-0.5.0-linux-amd64.tar.gz
cd MeetDesk-Server-0.5.0-linux-amd64
cp meetdesk-server.example.json meetdesk-server.json
```

**Windows amd64（自行构建）**

本版仅发布 Linux amd64 服务端。要在 Windows 上运行，可按[构建说明](#构建)编译三个服务程序，把它们与 `meetdesk-server.example.json` 放入同一目录，然后在该目录中复制配置模板。

```powershell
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

构建产物放在 `bin/streaming/`。源码构建需要 Qt 6、CMake、Node.js、编译器及各平台的构建库。构建脚本会验证并缓存固定版本的第三方 FFmpeg、SDL 等构建依赖，Sunshine 的 Web 界面使用锁定的 npm 依赖。macOS 使用 Xcode 和带 Qt Quick、SVG 的 Qt 6，另需 OpenSSL、Opus、miniupnpc 及 pkg-config。Windows 分别在 Qt/MSVC 环境构建 Moonlight、在 MSYS2 UCRT64 构建 Sunshine。Linux 使用发行版的 Qt、SDL、FFmpeg、Vulkan 头文件和抓屏依赖。源码版本与本地改动见 [vendor 说明](vendor/README.md)。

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
python3 tools/package-windows-installer.py dist/MeetDesk-Portable-windows.zip --version 0.5.0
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

## 无线副屏

先更新账号服务、电脑客户端（含原生会话引擎）和移动客户端。电脑与手机或平板登录同一账号，两端都要解除客户端锁定。电脑需要开启「允许同账号设备访问本机」。移动端无需共享屏幕。

1. 在 Android 手机、平板、iPhone 或 iPad 前台打开 MeetDesk，回到设备列表。
2. 点击电脑客户端右上角的双屏图标，在「无线副屏 → 可连接设备」选择「连接」。设备在「其他设备」时，请检查移动端版本、网络和前台状态，结束正在使用的远程会话后刷新。
3. 在移动设备上确认电脑名称并接受邀请。邀请有效期为 45 秒。接收端会等待电脑创建独立扩展屏并确认屏幕身份，再展示画面和启用触控。可把电脑窗口拖入副屏，用单指点按和拖动。
4. 打开「布局方向」。在支持的 Wayland 桌面和 X11 自动创建的逻辑屏上，可在邀请前选择左侧、右侧、上方或下方，也可在连接中直接切换。方向相对于现有桌面的外沿，其他屏幕之间的相对位置保持不变。切换前请先结束拖动。选择会保存在本机，下次连接时优先使用。其他模式会打开系统显示设置。
5. 电脑可以取消邀请或断开副屏，移动设备也可以拒绝或断开。每台电脑一次连接一台移动设备。锁定任一客户端、关闭电脑共享或会话授权失效会结束副屏，电脑会移除本次创建的虚拟屏。

| 电脑系统 | 布局方向 | 使用条件 |
| --- | --- | --- |
| Windows | [设置 → 系统 → 显示](https://support.microsoft.com/zh-cn/windows/hardware/display-graphics/how-to-use-multiple-monitors-in-windows) | 使用随包的虚拟显示驱动。首次安装可能需要在电脑上以管理员身份重启并确认安装。支持时使用原生单点触控 |
| macOS | [系统设置 → 显示器 → 排列](https://support.apple.com/guide/mac-help/displays-settings-on-mac-mh40768/mac) | 需要系统支持虚拟显示器，并允许 MeetDesk 录屏和使用辅助功能。触控映射为鼠标操作 |
| Linux Wayland | 兼容的 GNOME 和 KDE Plasma 支持在客户端选择上下左右，其他桌面使用系统显示设置 | 支持虚拟屏与远程指针的桌面门户可在连接时自动创建扩展屏。触控映射为鼠标操作 |
| Linux X11 | 自动创建的逻辑屏支持在客户端选择上下左右。驱动虚拟输出使用系统显示设置 | 优先启用空闲的驱动虚拟输出，否则在兼容的 Xorg 桌面上自动创建逻辑屏。触控映射为鼠标操作 |

**Wayland** 无需预建显示器或配置 Xorg。手机接受邀请后，在电脑的系统弹窗中选择虚拟显示器（如需选择），勾选「允许远程交互」并确认共享。MeetDesk 只请求一块新的虚拟屏，按 1920×1080、最高 30 帧/秒协商画面，移动设备需支持 VP8 解码。取消、拒绝、未授权指针或只返回物理屏时，连接会终止。断开或在系统中停止共享时会回收副屏。

调整方向时会沿用当前视频流和共享授权，移动设备无需重新连接。GNOME 需要 Mutter 允许临时修改布局，并提供与共享画面对应的触控区域。KDE Plasma 需要能按 UUID 调整输出的 `kscreen-doctor`（Debian 的 `libkscreen-bin`）和 `timeout`。如果桌面不支持布局接口，或授权后无法唯一识别本次创建的副屏，请使用「系统显示设置」。更改分辨率、旋转屏幕或热插拔显示器后可能需要重新连接。

需要桌面后端在同一会话中支持 [ScreenCast 的 VIRTUAL 源](https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.ScreenCast.html)和 [RemoteDesktop 的指针输入](https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.RemoteDesktop.html)。仅支持共享已有屏幕的 Wayland 桌面无法使用该功能。Debian 桌面包已声明 `xdg-desktop-portal`、`libei1`（1.1 或更高版本）、`gstreamer1.0-pipewire`、`gstreamer1.0-plugins-base` 和 `gstreamer1.0-plugins-good` 依赖。系统还应运行 PipeWire 及与桌面匹配的门户后端（如 GNOME 的 `xdg-desktop-portal-gnome` 或 Plasma 的 `xdg-desktop-portal-kde`）。

**X11** 无需提前配置虚拟显示器、修改 Xorg 配置或占用 HDMI、DP 接口。手机接受邀请后，MeetDesk 优先通过 [xrandr](https://manpages.debian.org/trixie/x11-xserver-utils/xrandr.1.en.html) 启用驱动提供的空闲虚拟输出。没有可用输出时，会尝试扩大当前桌面，在右侧创建临时逻辑屏 `MeetDesk-X11`。右侧空间不足时尝试下方。断开时移除临时屏并恢复本次调整的显示范围。

X11 逻辑屏切换方向时，客户端会短暂停止采集，确认新位置后恢复画面，移动设备无需重新接受邀请。若方向超出显卡支持的桌面尺寸，请选择其他方向。

自动创建需要支持 RandR 1.5、可调整桌面大小和指针平移范围的 Xorg、XTEST 以及至少一个未旋转的活动显示器。副屏画面通过 GStreamer 的 `ximagesrc` 和 VP8 插件单独采集，Debian 桌面包已包含相应依赖。自定义平移、缩放变换或仅在物理输出上绘制的桌面可能不支持此方式。系统显示设置可能不会列出逻辑屏。通过系统设置更改布局，或窗口管理器拒绝移动原屏窗口时，客户端会停止共享，请重新连接。Headless 模式不支持无线副屏。

无线副屏沿用加密的 RustDesk 视频通道。账号服务只在受邀设备确认后签发副屏授权，主机按虚拟屏标识筛选画面和触控。该授权无法切到主屏，也不能用于传输文件、远程终端、端口映射、剪贴板或键盘输入。电脑原有的同账号访问权限保持不变。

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

macOS 被控端通过 ScreenCaptureKit 采集系统播放的声音。请在「系统设置 → 隐私与安全性 → 屏幕与系统音频录制」允许 MeetDesk 录制。系统不支持、未授权或采集失败时，远端将收不到桌面声音，不会改用 Mac 麦克风。控制端可单独开启麦克风发送语音。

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
