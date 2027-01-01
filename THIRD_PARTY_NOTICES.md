# 第三方版权与引用

MeetDesk 采用 AGPL-3.0-or-later，见[项目许可证](LICENSE)。下列组件的版权归各自权利人，仓库中的许可证、源文件声明和上游通知记录了各组件的许可条款。

## 随源码附带的主要组件

| 组件 | 在 MeetDesk 中的用途 | 许可证与版权记录 | 上游来源 |
| --- | --- | --- | --- |
| RustDesk 客户端 | 原生远程会话、画面、输入、剪贴板、文件传输及 macOS、Windows 与 Android 临时应用图标 | [GNU AGPL v3 许可证文本](vendor/rustdesk/LICENCE)及[源码声明](vendor/rustdesk) | [rustdesk/rustdesk](https://github.com/rustdesk/rustdesk) |
| RustDesk Server OSS | `hbbs` 信令与 `hbbr` 中继 | [GNU AGPL v3 许可证文本](vendor/rustdesk-server/LICENSE)及[源码声明](vendor/rustdesk-server) | [rustdesk/rustdesk-server](https://github.com/rustdesk/rustdesk-server) |
| RustDesk `hbb_common` | 协议、连接和配置共用代码，客户端与服务端各包含一个版本 | [客户端副本](vendor/rustdesk/libs/hbb_common)与[服务端副本](vendor/rustdesk-server/libs/hbb_common)未附单独的许可证文件，适用条款待确认 | [rustdesk/hbb_common](https://github.com/rustdesk/hbb_common) |
| Sunshine | 被控端采集、编码与 GameStream 服务 | [GNU GPL v3 许可证文本](vendor/sunshine/LICENSE)及[上游 NOTICE](vendor/sunshine/NOTICE) | [SunshineStream/Sunshine](https://github.com/SunshineStream/Sunshine) |
| Moonlight Qt | 控制端串流、解码与播放 | [GNU GPL v3 许可证文本](vendor/moonlight-qt/LICENSE) | [moonlight-stream/moonlight-qt](https://github.com/moonlight-stream/moonlight-qt) |
| moonlight-common-c | Sunshine、Moonlight Qt 及 Android 控制端使用的 GameStream 协议实现 | [Sunshine 副本的 GNU GPL v3 文本](vendor/sunshine/third-party/moonlight-common-c/LICENSE.txt)及 [Moonlight Qt 副本的 GNU GPL v3 文本](vendor/moonlight-qt/moonlight-common-c/moonlight-common-c/LICENSE.txt) | [moonlight-stream/moonlight-common-c](https://github.com/moonlight-stream/moonlight-common-c) |
| libvterm 0.3.3 | Qt 远程终端的 VT 解析和键盘输入编码 | [MIT，© 2008 Paul Evans](vendor/libvterm-0.3.3/LICENSE) | [libvterm 0.3.3 源码包](https://www.leonerd.org.uk/code/libvterm/libvterm-0.3.3.tar.gz) |
| Virtual Display Driver 25.7.23 | Windows x64 便携包默认使用的预编译虚拟显示驱动 | [MIT，© 2024 Virtual Display](vendor/virtual-display-driver/LICENSE) | [VirtualDrivers 25.7.23 发布页](https://github.com/VirtualDrivers/Virtual-Display-Driver/releases/tag/25.7.23) |
| Microsoft IddSample | 可选的 MeetDeskDisplay 虚拟显示驱动所基于的 Windows 驱动示例 | [Microsoft Public License（MS-PL），© 2015 Microsoft](native/windows/MeetDeskDisplay/LICENSE)及[驱动源码声明](native/windows/MeetDeskDisplay/Driver.cpp) | [Microsoft IddSample](https://learn.microsoft.com/en-us/samples/microsoft/windows-driver-samples/indirect-display-driver-sample/) |

RustDesk、Sunshine、Moonlight 及其相关组件的固定提交见[内置源码说明](vendor/README.md)。构建时使用[适配脚本](tools/overlay.py)将上游组件接入 MeetDesk 会话体系。第三方源码树还保留各自捆绑组件的许可证，例如 [ENet](vendor/moonlight-qt/moonlight-common-c/moonlight-common-c/enet/LICENSE)、[nanors](vendor/moonlight-qt/moonlight-common-c/moonlight-common-c/nanors/LICENSE)、[qmdnsengine](vendor/moonlight-qt/qmdnsengine/qmdnsengine/LICENSE.txt)、[SDL GameControllerDB](vendor/moonlight-qt/app/SDL_GameControllerDB/LICENSE)、[glad](vendor/sunshine/third-party/glad/LICENSE)及 [NVIDIA NVAPI](vendor/sunshine/third-party/nvapi/License.txt)。

## 按构建平台引入的依赖

| 依赖 | 使用范围与许可来源 |
| --- | --- |
| Qt 6 | macOS、Windows、Linux 桌面界面和 Moonlight Qt。实际许可取决于部署的 Qt 模块和所采用的授权方式。见 [Qt 官方许可说明](https://www.qt.io/development/open-source-lgpl-obligations)。 |
| FFmpeg | Sunshine 编码和 Moonlight 解码。适用条款随构建配置与启用组件而变化。Sunshine 的构建依赖版本见[构建脚本](tools/build-streaming.sh)。参阅 [FFmpeg 官方许可说明](https://ffmpeg.org/legal.html)。 |
| 扫码登录 | 服务端使用 [Project Nayuki QR Code Generator](https://www.nayuki.io/page/qr-code-generator-library)（MIT）。Android 使用 [ZXing Android Embedded](https://github.com/journeyapps/zxing-android-embedded) 和 [ZXing](https://github.com/zxing/zxing)（Apache-2.0）。 |
| Android 依赖 | 协议使用 Protobuf Java Lite，连接使用 TweetNaCl Java、Bouncy Castle 和 Java-WebSocket，接收消息以 libsodium 1.0.22（ISC）完成原生认证解密，文件压缩使用 zstd-jni，终端界面使用 xterm.js。Android GameStream 库静态链接 Moonlight Android 随附的 OpenSSL libcrypto（Apache-2.0），其固定归档和 SHA-256 见 [Android 构建配置](android/build.gradle)。 |
| Rust、vcpkg、npm 生态依赖 | 精确版本和来源见 [MeetDesk Cargo.lock](Cargo.lock)、[RustDesk Cargo.lock](vendor/rustdesk/Cargo.lock)、[RustDesk Server Cargo.lock](vendor/rustdesk-server/Cargo.lock)、[vcpkg 清单](vendor/rustdesk/vcpkg.json)和 [Sunshine npm 锁文件](vendor/sunshine/package-lock.json)。各依赖的许可证以相应版本随附的声明为准。 |

构建目标、平台与选项决定最终安装包实际包含哪些依赖。核对发布包时，应以该构建产物为准，随包提供适用的版权声明、许可证文本和许可证要求提供的对应源码或获取方式。

## 界面与资源引用

- 网易 UU 远程是 MeetDesk 设备列表与操作流程的交互参考。
- macOS 会话工具栏通过系统接口使用 Apple SF Symbols。实现见 [MacSessionToolbar.mm](desktop/qt/MacSessionToolbar.mm)，符号说明见 [Apple SF Symbols](https://developer.apple.com/sf-symbols/)。
- Qt [控制菜单 PNG](desktop/qt/control-menu-icons)和[登录页配图](assets/desktop-cover.jpg)均编入应用资源。仓库未单独记录这两处资源的来源及许可。
- RustDesk 图标等随上游源码保留。macOS 打包脚本默认使用 [RustDesk 应用图标](vendor/rustdesk/res/mac-icon.png)。Sunshine 附带的商标通知见 [Sunshine NOTICE](vendor/sunshine/NOTICE)。

## QR Code generator library (Rust)

Copyright (c) Project Nayuki. (MIT License)
https://www.nayuki.io/page/qr-code-generator-library

Permission is hereby granted, free of charge, to any person obtaining a copy of
this software and associated documentation files (the "Software"), to deal in
the Software without restriction, including without limitation the rights to
use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of
the Software, and to permit persons to whom the Software is furnished to do so,
subject to the following conditions:
- The above copyright notice and this permission notice shall be included in
  all copies or substantial portions of the Software.
- The Software is provided "as is", without warranty of any kind, express or
  implied, including but not limited to the warranties of merchantability,
  fitness for a particular purpose and noninfringement. In no event shall the
  authors or copyright holders be liable for any claim, damages or other
  liability, whether in an action of contract, tort or otherwise, arising from,
  out of or in connection with the Software or the use or other dealings in the
  Software.
