# 未使用功能与冗余代码清单

核查范围为 MeetDesk 自有代码、Qt 资源、Cargo 与 CMake 配置、Android JNI 注册和仓库内的构建、打包脚本。结论描述仓库内可见的调用关系。外部启动脚本可能使用兼容参数。

| 项目 | 核查结果 | 处理 |
| --- | --- | --- |
| 桌面 Rust 入口的私有 `run()` | 唯一调用是 `main()` 原样返回其结果，没有独立的调用场景。 | 已将函数体并入 [main](../src/bin/meetdesk.rs)。 |
| Windows 的 `menu-check.svg` | [CMake](../desktop/qt/CMakeLists.txt) 用通配符打包全部 SVG。当前[菜单样式](../desktop/qt/RemoteWindow.cpp)的选中标记使用 `menu-radio.svg`，仓库内未找到加载 `menu-check.svg` 的代码。 | 已移除，Windows 资源包不再包含该图标。 |
| 桌面启动参数 `--no-browser` | 原分支为空，仓库内未发现传入该参数的启动脚本。 | 已删除空分支，外部旧命令需去掉此参数。 |
| 桌面启动参数 `--moonlight` 和 `--sunshine` | [参数解析器](../src/bin/meetdesk.rs)仅返回从设备列表发起连接的提示。仓库内未找到通过这两个参数启动的脚本。 | 保留旧入口的提示。串流本身仍由原生会话启动。 |
| [egui 桌面界面](../src/bin/meetdesk/ui.rs)及 `eframe`、`image` | [客户端入口](../src/bin/meetdesk.rs)在 macOS、Windows、Linux 均选择 Qt bridge。[Cargo 清单](../Cargo.toml)只为其他目标启用 egui 相关依赖。 | 三个主要桌面发行目标均用不到这套界面。是否移除取决于其他目标的支持范围。 |

两处容易漏掉的调用在静态检查时已单独核对。Android 的 `SunshineStream.terminated` 和 `rumble` 通过 [JNI 方法名](../android/src/main/jni/stream.c)注册。Rust 的 [串流程序路径查找](../src/streaming_paths.rs)由 [overlay 构建脚本](../tools/overlay.py)复制到原生引擎，供 Moonlight 和 Sunshine 调用。
