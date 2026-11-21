# RustDesk 源码来源

MeetDesk 将两个上游源码树及各自使用的 `hbb_common` 版本作为普通文件纳入项目。更新上游版本时分别更新对应目录及本表，核对 Cargo 锁文件、组件许可证和 MeetDesk 适配代码，并重新构建客户端与服务端。

| 本地目录 | 上游仓库 | 固定提交 |
| --- | --- | --- |
| [meetdesk](meetdesk) | [rustdesk/rustdesk](https://github.com/rustdesk/rustdesk) | `817ba32b25c4930cd0b8ca7a89aa59b9d4cc94e2` |
| [meetdesk/libs/hbb_common](meetdesk/libs/hbb_common) | [rustdesk/hbb_common](https://github.com/rustdesk/hbb_common) | `fae47e024dd83cef6aaecde0aa7d11731df11649` |
| [meetdesk-server](meetdesk-server) | [rustdesk/rustdesk-server](https://github.com/rustdesk/rustdesk-server) | `680b60395ecf99a76f74a1d934e453bb6e5e0aa2` |
| [meetdesk-server/libs/hbb_common](meetdesk-server/libs/hbb_common) | [rustdesk/hbb_common](https://github.com/rustdesk/hbb_common) | `69cea8dafee147848ae88702029f4bf7df7224c3` |

客户端和服务端各自保留上游的许可证、构建脚本和 Cargo 配置。本项目统一管理 Git 忽略规则，以便上游提交过的图标等资源随源码发布。SQLx 编译时使用从上游建表语句生成的空数据库。部署时由 `hbbs` 创建运行期数据库。客户端 `hbb_common` 的 PEM 文件属于 WebSocket 测试夹具。

修改 MeetDesk 会话授权或原生接入时，使用 [适配脚本](../tools/overlay.py) 和 [原生接入模块](../native/session.rs)。构建脚本在 `.build/meetdesk/` 生成本地副本并应用适配。源码或适配变更后，构建会生成新的暂存版本。
