# MeetDesk

自托管的个人远程桌面。客户端登录你管理的服务器后自动登记设备。控制台提供全部设备、状态、详情、改名、安全设置及会话入口，参考网易 UU 远程的设备操作流程。远控默认使用 RustDesk 原生会话，直连桌面可接入 Sunshine 与 Moonlight。

- 账号、设备注册、被控权限和会话授权由 MeetDesk 的 Rust 服务管理。
- 进入桌面时优先尝试 Moonlight。RustDesk 会话走中继时，两端支持的情况下，Moonlight 可通过加密会话转发。观看模式使用 RustDesk，并在被控端限制输入。
- 文件传输与加密的多路端口映射使用同版本 RustDesk 的 Sciter 工具。
- 设备控制台在本机桌面窗口中显示设备分组、详情、工具和快速启动。会话窗口基于 RustDesk Sciter，提供等比自适应缩放及双栏文件传输。
- 参考版本中仅 Flutter 界面提供的入口和工具，例如终端，超出此次 Sciter 构建的覆盖范围。

## 构建

需要 Rust、Python 3、Git 和目标平台的 RustDesk 原生构建依赖。使用 [随项目管理的 vcpkg 清单](vendor/meetdesk/vcpkg.json) 准备依赖，指定 `VCPKG_ROOT`。原版 RustDesk 编解码器在同一构建中链接。macOS 27 的 SDK 与较旧 Rust 工具链组合遇到 `mis-aligned LINKEDIT string pool` 时，可指定 `CARGO_PROFILE_DEV_STRIP=none`。

```sh
cargo build --locked
tools/build-meetdesk.sh server build
tools/build-meetdesk.sh client build
```

`cargo build` 产生 `target/debug/meetdesk` 与 `target/debug/meetdesk-server`。RustDesk 客户端、服务端及各自使用的 `hbb_common` 随项目保存在 [vendor](vendor/README.md)。构建从这些源码生成 `.build/meetdesk/` 下的暂存目录，并应用 MeetDesk 适配。发布源码时把 `vendor/` 一并打包，原来的 `reference/` 可删除。可运行 `tools/build-meetdesk.sh client prepare` 和 `tools/build-meetdesk.sh server prepare` 查到具体路径。其 `target/debug/` 中分别有 `meetdesk-native` 和 `hbbs`／`hbbr`。设置了 `CARGO_TARGET_DIR` 时使用指定输出目录。

部署时将 `meetdesk`、`meetdesk-native` 和对应平台的原版 Sciter 运行库放在一起。运行库文件在 macOS 上是 `libsciter.dylib`，Windows 上是 `sciter.dll`，Linux 上是 `libsciter-gtk.so`。平台对应下载地址见 [随附的 RustDesk README](vendor/meetdesk/docs/README-ZH.md)。Cargo 按锁文件解析外部依赖，Sciter 运行库按部署平台单独准备。也可用 `--engine PATH` 或 `MEETDESK_SCITER` 指定本机安装路径。

## 服务端

1. 在同一个持久目录运行 `hbbs -k _ -r desk.example.com:21117` 与 `hbbr -k _`。将域名替换为客户端可访问的自托管地址。
2. 复制 [配置模板](meetdesk-server.example.json) 得到 `meetdesk-server.json`。填写账号密码、TLS 证书及私钥，填写信令与中继地址，把 `hbbs` 生成的 `id_ed25519.pub` 内容填到 `transport.key`。配置含明文密码，限制配置和私钥文件的读取权限。
3. 运行 `./bin/meetdesk-server meetdesk-server.json`。默认示例账号服务端口为 `8443/TCP`，信令为 `21115/TCP` 和 `21116/TCP+UDP`，中继为 `21117/TCP`。
4. 如使用 WSS，把反向代理的 TLS 地址填到 `transport.rendezvous` 与 `transport.relay`，分别转发到 OSS 的 `21118` 和 `21119`。开启 `transport.websocket`，并在 `transport.registration` 填写原生注册地址。可选 `forceRelay`、`enableTcp`、`enableUdp`、`enableIpv6` 和 `enableWebrtc` 对应原版连接入口。需要跨 NAT 的 ICE 服务器时建议填写自托管 `iceServers`。

局域网测试时将 `transport.forceRelay` 保持为 `false`，并启用 TCP 直连。直连失败后客户端会回退到中继。

账号服务保留设备登记。重启账号服务后需重新登录。使用此前版本的设备文件和原安装密钥可继续使用原有设备记录。

## 客户端

1. 运行 `./bin/meetdesk`，在 MeetDesk 桌面窗口输入自托管 HTTPS 地址和账号。使用私有 CA 时运行 `./bin/meetdesk --ca /path/to/ca.pem`。
2. 在被控电脑上打开「设置」，开启同账号设备访问，并保持会话桌面和客户端运行。macOS 的画面采集和键鼠输入分别需要给运行原生引擎的应用授予屏幕录制和辅助功能权限。
3. 在控制端选择设备，使用「进入桌面」「观看模式」「文件传输」或「端口映射」。账号服务持续核验会话。关闭访问或移除设备会撤销授权。
4. 退出登录或关闭 MeetDesk 窗口会结束本机登录和远程访问。

### 构建和启用内置串流

Sunshine、Moonlight Qt 及各自使用的 GameStream 协议源码保存在 `vendor/`。被控端沿用 Sunshine 的平台采集和 FFmpeg 编码链路，控制端沿用 Moonlight 的解码、渲染、音频和输入。MeetDesk 等待内置 Moonlight 渲染首帧，再切换会话内核。

```sh
bash tools/build-streaming.sh all
```

构建产物放在 `bin/streaming/`。源码构建需要 Qt 6、CMake、Node.js、编译器及各平台的构建库。构建脚本会验证并缓存固定版本的第三方 FFmpeg、SDL 等构建依赖，Sunshine 的 Web 界面使用锁定的 npm 依赖。macOS 使用 Xcode 和带 Qt Quick、SVG 的 Qt 6，另需 OpenSSL、Opus、miniupnpc 及 pkg-config。Windows 分别在 Qt/MSVC 环境构建 Moonlight、在 MSYS2 UCRT64 构建 Sunshine。Linux 使用发行版的 Qt、SDL、FFmpeg、Vulkan 头文件和抓屏依赖。源码版本与本地改动见 [vendor 说明](vendor/README.md)。

macOS 打包脚本会把两套组件放入 `MeetDesk.app/Contents/Helpers/`。使用安装包时，下列命令里的 `./bin/meetdesk` 对应 `MeetDesk.app/Contents/MacOS/meetdesk`。使用散装客户端时，把 `streaming/` 放在 `meetdesk` 和 `meetdesk-native` 同级。

1. 在被控端启动内置主机。Windows 可在 MeetDesk「设置」点击「启动 Sunshine 局域网串流」，也可执行 `./bin/meetdesk --sunshine`。打开本机管理页并保留 `Desktop` 应用。macOS 需要为内置 Sunshine 授予系统录屏和辅助功能权限。[本机 Sunshine 管理页](https://localhost:47990)
2. 在控制端执行 `./bin/meetdesk --moonlight` 打开内置客户端，通过可直达的 Sunshine 地址添加并配对被控端。两套组件均使用 MeetDesk 专用的配对配置。
3. 局域网内，MeetDesk 会尝试用当前连接的被控端地址探测内置 Sunshine 的默认串流端口。自定义端口或跨网 P2P 时，在被控端设置 `MEETDESK_SUNSHINE_ADDRESS`，例如 `192.168.1.20:47989` 或 `[fd00::20]:47989`。控制端需要能直达 Sunshine 的 TCP 和 UDP 串流端口。
4. 选择「进入桌面」。可在 MeetDesk 会话窗口的「控制中心 → 画质 → 远控内核」手动切换。Moonlight 使用独立串流窗口，切回 MeetDesk 窗口即可操作画质菜单。

Moonlight 中继沿用原来的 Sunshine 配对。控制端会临时在本机回环地址监听对应的 GameStream 端口，并在会话结束后释放这些端口。若端口已被占用，客户端保留 RustDesk。选择「控制中心 → 更多 → 显示网络状态」可在会话窗口右下角查看连接方式和当前内核的统计。

Sunshine 由被控端单独启动，Sunshine 的配对允许已配对客户端直接访问该主机。MeetDesk 的授权撤销会关闭由该 MeetDesk 会话启动的 Moonlight 进程。需要撤销 Sunshine 的长期配对时，在本机管理界面解除配对。

Windows 上，从设置页或通过 `meetdesk.exe --sunshine` 启动内置 Sunshine 时，MeetDesk 会检查局域网防火墙规则。缺少规则时会请求 UAC 确认，仅允许私有网络的本地子网访问 Sunshine 的串流端口。取消 UAC 后 Sunshine 仍会启动，失败详情保存在 Sunshine 配置目录的 `meetdesk-firewall.log`。使用自定义配置文件启动时，由该配置的维护方管理防火墙规则。由设置页启动的 Sunshine 随 MeetDesk 退出或注销。

### Windows 便携版

将同一架构的 `meetdesk.exe`、`meetdesk-native.exe`、`sciter.dll` 和编译好的 Windows `streaming/` 放入 `bin/`，执行 `python tools/package-windows.py` 生成便携 ZIP。将完整目录解压到普通用户可写的位置，双击 `meetdesk.exe`。便携包通过同级的 `portable.dat` 启用便携模式，将设备身份、RustDesk 配置和两套串流组件的数据保存在同级 `data/` 目录。也可用 `--portable` 启用该模式。

Windows 默认用普通权限启动。登录页和设备主界面的「以管理员身份重启」会发起系统 UAC 确认。确认后旧实例结束会话，新实例接着启动，需要重新登录。取消 UAC 会回到原窗口。防火墙放行与驱动安装属于 Windows 系统配置。

### Windows 虚拟屏

被控端需要 Windows 10 2004 或更新版本。首次使用时，从 [Amyuni 下载虚拟显示驱动](https://www.amyuni.com/downloads/usbmmidd_v2.zip)，将完整的 `usbmmidd_v2` 文件夹放在被控端的 `meetdesk-native.exe` 同级目录。用管理员权限启动被控端 MeetDesk，再从远控窗口点击顶部 `+`，让引擎安装驱动并创建显示屏。驱动安装成功后可用普通权限启动 MeetDesk，再用 `+` 添加显示屏。

完整链路见 [技术报告](docs/technical-report.md)。
