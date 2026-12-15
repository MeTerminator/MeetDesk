# RustDesk 与 Moonlight + Sunshine 的功能差异

此表描述 MeetDesk 客户端当前接入的功能。Moonlight 在控制端解码，Sunshine 在被控端采集和编码。切换串流后，RustDesk 会话继续承载授权、工具和部分输入指令。

| 功能 | RustDesk 画面 | Moonlight + Sunshine 画面 | 菜单或回退行为 |
| --- | --- | --- | --- |
| HDR 视频 | 当前画面路径为 SDR | 可协商 HDR，取决于主机、编码和解码能力 | Qt 与 Android 在 RustDesk 下禁用 HDR 并标明所需内核。Qt 的 HDR 码流经色调映射后显示，Android 可协商 HDR10。 |
| 桌面端强制 Moonlight 软件解码 | 该开关不参与 RustDesk 解码 | 可以指定 Moonlight 使用软件解码 | Qt 在 RustDesk 下禁用该项，使用 Moonlight 的控制和观看会话均可用。Android 的“解码方式”控制两条路径，保持可选。 |
| Android 的 Sunshine 色彩采样偏好 | 此设置不参与 RustDesk 协商 | 可以请求 4:4:4，实际格式由双方协商 | Android 在 RustDesk 下禁用该项。Qt 的“真彩”对两种内核都生效，Moonlight 启用 HDR 时沿用原有色彩限制。 |
| Android 和 iOS 触控 | 新版 Windows 被控端支持单指原生触摸。双指缩放本地画面。主机未声明触控能力时不发送单指输入 | 主机支持触摸时，屏幕触控转发单指触摸，双指缩放本地画面。平板模式转发各触点 | “平板多点触控”在操作列表和已固定的快捷栏中都显示限制原因。已进入平板模式时允许退出。 |
| Android 原生手柄与震动 | 可用手柄到键盘的映射 | 可直传最多四个手柄并接收主机反馈，需主机支持 | 原生透传自动协商，外设页报告状态。手柄键盘映射在两种内核下都可操作。 |
| Windows 安全桌面 | 已授权会话可回退到此画面路径，实际可见性取决于主机权限 | 「以管理员身份重启」后，DXGI 遇到访问拒绝时，Sunshine 可从 LocalSystem 桌面助手接收所选显示器的 BGRA 画面，继续编码给 Moonlight。键鼠沿用控制会话授权。 | 桌面恢复后重新使用直接采集。助手未运行或进入安全桌面后约 8 秒仍未送出画面时，沿用 RustDesk 回退。以 LocalSystem 身份运行的交互主机可直接采集。 |
| Android 的 VP8 / VP9 视频 | 可在本机解码器支持时协商 | 当前接入使用 H.264 / HEVC | 自动协商，界面没有逐个编解码器的开关。 |
| Qt 仅观看会话 | 支持 | 支持，需要被控端也支持观看授权串流 | Qt 观看窗口可切换内核，Android 通过同一主机能力协商。观看授权不开放键鼠、触控、手柄或会话工具。 |

码率、目标帧率、显示器切换和连接诊断在两种画面路径都有实现。文件、终端和端口映射通过独立授权会话运行，切换视频内核不会禁用这些工具。桌面收到 Moonlight 首帧就绪状态、Android 成功解码首帧后才开放串流专属选项。首帧前和回退后，这些选项均显示禁用原因。

## 手机端切回 Moonlight 后的画质

Android 和 iOS 在同一桌面会话中切回 RustDesk 后，最多保留 60 秒的 Sunshine 恢复信息。主机收到切回通知后会立即请求 RustDesk 画面，再通知 Sunshine 停止旧串流的采集和编码。进程和授权中继仍可复用。旧版主机原生组件未发送暂停通知时，新版 Sunshine 会在接受下一次恢复请求时停止旧串流。恢复时会重新协商画面尺寸、帧率和码率。新版主机在新串流启动前清除上一条串流临时设置的画质参数，包括切到后台时使用的低码率。手机端在恢复过程中修改的帧率和码率，会在首帧后按主机能力更新。

Apple 芯片的 Mac 主机可以在成功检测后的 60 秒内复用 VideoToolbox 编码能力。恢复操作不会重置这段时间。显示器配置变化、切换采集目标或检测结果过期时，主机会重新检测。每次恢复都会创建新的采集和编码会话。

[热恢复测试](../tests/stream_resume/run.py)使用 macOS 生成的移动图案和 iOS 模拟器。测试先让 Sunshine 把 1280 × 720 画面缩到 640 × 360，再连续恢复三次。第一次等待旧会话释放后恢复，第二次发出暂停通知后立即恢复，第三次模拟旧版主机直接关闭中继。测试逐次检查活动会话数、首帧尺寸、后续画面和最终断开状态。此测试不测量 Windows 显卡采集或实际网络延迟。

## Windows 安全桌面的实机验收

被控端同时更新 MeetDesk 原生组件和内置 Sunshine，以管理员身份重启并登录。控制端连接主显示器，确认 Moonlight 已出画面，再于被控端对记事本选择「以管理员身份运行」。验收时观察 UAC 窗口是否在同一 Moonlight 会话中出现，使用鼠标选择「否」，再触发一次并通过键盘选择「是」。两次关闭提示后都应恢复普通桌面。仅观看会话应能看到提示，并保持无法点击或键入。被控端 Sunshine 日志中的 `Using MeetDesk desktop helper for this display` 表示已打开助手画面通道。

## 桌面控制会话的按键验证

在 Mac 远控画面启用「远控窗口禁用输入法」，向 Qt 画面控件注入 Shift 和数字 1 的按下事件，先松开 Shift，再松开数字 1，最后单独输入 A。将控件生成的六条指令经 MeetDesk 原生控制会话发往 MeT-ASUS。Windows 测试窗口仅记录自身收到的事件。

主机依次收到 Shift 按下、数字 1 按下、字符 `!`、Shift 松开、数字 1 松开。后续 A 的按下和松开均不带 Shift，产生小写 `a`。该测试覆盖 Qt 按键处理、原生会话传输及 Windows 窗口回读；输入源为合成的 Qt 按键事件。

启用「远控窗口禁用输入法」后，Qt 控制窗口也会转发日文键盘的变换、假名锁定、汉字键，以及韩文键盘的韩英和汉字转换键。在 macOS 上向实际画面控件注入这五种 Qt 按键，各得到一对对应的远端按下和松开指令。在 MeT-ASUS 上用独立窗口验证时，先确认点击位置位于测试窗口内，通过控制会话点击窗口，再用 Windows 的前台窗口句柄确认它已获得输入焦点。在两个对照字母 A 和 B 之间发送上述五键，窗口按顺序回报 IMEConvert、KanaMode、HanjaMode、KanaMode、HanjaMode 的按下与松开。两个对照字母分别产生小写 a 和 b。此项测试验证了控制链路和 Windows 虚拟键，已安装的日、韩输入法的候选词行为仍待验证。

## 代码入口

- [共享的视频参数、帧率上限与码率换算](../native/video_profile.rs)
- [桌面内核状态解释](../desktop/qt/VideoKernel.h) 和 [Qt 菜单绑定](../desktop/qt/RemoteWindow.cpp)
- [桌面视频协商](../native/moonlight.rs) 和 [Qt 指令处理](../native/qt_session.rs)
- [Android 会话与能力判断](../android/src/main/java/com/meetdesk/mobile/DesktopSession.java)、[动态菜单](../android/src/main/java/com/meetdesk/mobile/KernelMenu.java) 和 [Sunshine 协商](../android/src/main/java/com/meetdesk/mobile/SunshineStream.java)

## Mac 控制 Windows 时的指针边缘

MeT-ASUS 主屏为 2560 × 1440，Windows 显示缩放为 150%。在 Mac 的 Qt 远控画面控件中，将串流缩放到 640 × 360，上下各留 20 像素空白，向可见画面的左上、中部和右下位置注入鼠标移动。

旧版点击坐标换算把画面右下角映射为 (2556, 1436)。用原 Windows 测试主机运行真实控制会话，在具备每显示器 DPI 感知的线程中回读物理指针，实际落点为 (2555, 1435)。仅更新 Qt 后，同一会话发出的右下坐标为 (2559, 1439)，原 Windows 主机落在 (2558, 1438)。

Windows 端现将每个目标像素映射到其绝对输入坐标区间的中心。另将修改后的 Rust 换算函数用于上述 Qt 控件生成的三个位置，在 MeT-ASUS 上通过独立程序调用 SendInput 并用 GetPhysicalCursorPos 回读，分别得到 (0, 0)、(1277, 717)、(2559, 1439)。这组结果验证了 Windows 输入换算。

随后在 MeT-ASUS 的独立测试构建目录中应用相同修复，重新编译完整的 x64 Release 主机。测试程序 SHA-256 为 6f9311b61bf5f4a0476a4611e92346464015f4ee48a99fcaba25175f3cae3。Mac 使用 Qt 控件生成移动指令，经 MeetDesk 桌面控制会话发送到这台测试主机。在同一 Windows 桌面上，由独立观察程序用每显示器 DPI 感知模式回读物理指针，依次得到 (0, 0)、(1277, 717)、(2559, 1439)，与三个目标逐点一致。测试结束后已关闭独立主机并核对临时防火墙规则已清理。
