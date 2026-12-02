#pragma once

#include <QString>

namespace meetdesk::session {

// The native engine reports "moonlight" only after the stream is ready.
struct VideoKernel {
  QString state;

  bool streaming() const { return state == "moonlight"; }
  bool starting() const { return state == "starting"; }
  bool canStart() const { return state == "available" || state == "failed"; }

  QString streamRequirement() const {
    if (streaming()) return {};
    if (starting()) return QStringLiteral("等待 Moonlight 首帧");
    return QStringLiteral("需切换到 Moonlight");
  }

  QString selectionStatus() const {
    if (streaming()) return QStringLiteral("使用中");
    if (starting()) return QStringLiteral("启动中");
    if (state == "available") return QStringLiteral("可切换");
    if (state == "failed") return QStringLiteral("连接失败，可重试");
    if (state == "client-missing") return QStringLiteral("缺少客户端组件");
    if (state == "host-unavailable") return QStringLiteral("被控端暂未就绪");
    if (state == "relay-ports-busy") return QStringLiteral("本地转发端口被占用");
    if (state == "secure-desktop") return QStringLiteral("安全桌面使用 RustDesk");
    return QStringLiteral("等待被控端提供串流");
  }
};

} // namespace meetdesk::session
