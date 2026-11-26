# 内置源码

MeetDesk 将两个上游源码树及各自使用的 `hbb_common` 版本作为普通文件纳入项目。更新上游版本时分别更新对应目录及本表，核对 Cargo 锁文件、组件许可证和 MeetDesk 适配代码，并重新构建客户端与服务端。

| 本地目录 | 上游仓库 | 固定提交 |
| --- | --- | --- |
| [rustdesk](rustdesk) | [rustdesk/rustdesk](https://github.com/rustdesk/rustdesk) | `817ba32b25c4930cd0b8ca7a89aa59b9d4cc94e2` |
| [rustdesk/libs/hbb_common](rustdesk/libs/hbb_common) | [rustdesk/hbb_common](https://github.com/rustdesk/hbb_common) | `fae47e024dd83cef6aaecde0aa7d11731df11649` |
| [rustdesk-server](rustdesk-server) | [rustdesk/rustdesk-server](https://github.com/rustdesk/rustdesk-server) | `680b60395ecf99a76f74a1d934e453bb6e5e0aa2` |
| [rustdesk-server/libs/hbb_common](rustdesk-server/libs/hbb_common) | [rustdesk/hbb_common](https://github.com/rustdesk/hbb_common) | `69cea8dafee147848ae88702029f4bf7df7224c3` |

客户端和服务端各自保留上游的许可证、构建脚本和 Cargo 配置。本项目统一管理 Git 忽略规则，以便上游提交过的图标等资源随源码发布。SQLx 编译时使用从上游建表语句生成的空数据库。部署时由 `hbbs` 创建运行期数据库。客户端 `hbb_common` 的 PEM 文件属于 WebSocket 测试夹具。

修改 MeetDesk 会话授权或原生接入时，使用 [适配脚本](../tools/overlay.py) 和 [原生接入模块](../native/session.rs)。构建脚本在 `.build/meetdesk/` 生成本地副本并应用适配。源码或适配变更后，构建会生成新的暂存版本。


## Sunshine 和 Moonlight

| 本地目录 | 上游仓库 | 固定提交 |
| --- | --- | --- |
| [sunshine](sunshine) | [SunshineStream/Sunshine](https://github.com/SunshineStream/Sunshine/tree/63d35f702ee9e362e43263742981836ec0710384) | `63d35f702ee9e362e43263742981836ec0710384`（v2026.914.233613） |
| [moonlight-qt](moonlight-qt) | [moonlight-stream/moonlight-qt](https://github.com/moonlight-stream/moonlight-qt/tree/de2467e433821664cdd2224aad8c89a625be1ad9) | `de2467e433821664cdd2224aad8c89a625be1ad9`（v6.2.0） |
| [moonlight-qt/moonlight-common-c](moonlight-qt/moonlight-common-c/moonlight-common-c) | [moonlight-stream/moonlight-common-c](https://github.com/moonlight-stream/moonlight-common-c) | `f900dd4767759c7b9d0e93bcea666b55c69ea62f` |
| [sunshine/third-party/moonlight-common-c](sunshine/third-party/moonlight-common-c) | [moonlight-stream/moonlight-common-c](https://github.com/moonlight-stream/moonlight-common-c) | `62e066388f1a1b133e0bee947b9a374311a3354b` |
| [sunshine/third-party/build-deps](sunshine/third-party/build-deps) | [LizardByte/build-deps](https://github.com/LizardByte/build-deps) | `a1fe2841cbc0d8c4501a1006d2d1cb88f219cc8c`（FFmpeg 构建依赖锁） |

串流源码和构建所需的子模块均以普通文件纳入仓库。MeetDesk 的构建范围包括原生程序和资源，已移除上游 CI、文档站、独立安装流程、示例和上游测试套件。Sunshine 的 FFmpeg 工具链依赖由固定版本的第三方构建包提供。构建从本地源码生成两套程序。每个源码树保留各自的许可证和来源记录。

Moonlight 通过 MeetDesk 提供的本机会话入口和临时证书启动。Sunshine 在回环地址上接受当前 MeetDesk 会话的 HTTPS 请求，采集、编码和串流实现沿用上游。两端的独立配对入口由 MeetDesk 会话授权替代。[内置组件构建入口](../tools/build-streaming.sh)

## 终端模拟器

Qt 远程终端静态链接 libvterm 0.3.3，用于解析 PTY 输出及编码键盘输入。源码和 MIT 许可证随项目提供。[上游发布包](https://www.leonerd.org.uk/code/libvterm/libvterm-0.3.3.tar.gz) · [许可证](libvterm-0.3.3/LICENSE)
