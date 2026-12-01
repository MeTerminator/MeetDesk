#pragma once

#include <QCoreApplication>
#include <QDir>
#include <QFileInfo>
#include <QHostInfo>
#include <QJsonObject>
#include <QNetworkInterface>
#include <QNetworkProxyFactory>
#include <QSettings>
#include <QUrl>

struct NetworkPreferences {
    QString mode;
    QString address;

    static QString fileName() {
        const auto args = QCoreApplication::arguments();
        const int data = args.indexOf("--data-dir");
        if (data >= 0 && data + 1 < args.size())
            return QDir(args[data + 1]).absoluteFilePath("network.ini");
        QDir beside(QCoreApplication::applicationDirPath());
        if (beside.exists("portable.dat") || args.contains("--portable"))
            return beside.filePath("data/network.ini");
        return QSettings(QSettings::IniFormat, QSettings::UserScope, "MeetDesk", "network").fileName();
    }

    static NetworkPreferences load() {
        QSettings settings(fileName(), QSettings::IniFormat);
        return {settings.value("mode", "direct").toString(), settings.value("address").toString()};
    }

    bool save() const {
        QSettings settings(fileName(), QSettings::IniFormat);
        settings.setValue("mode", mode);
        settings.setValue("address", address);
        settings.sync();
        return settings.status() == QSettings::NoError;
    }

    bool valid() const {
        if (mode != "custom") return mode == "system" || mode == "direct";
        const QUrl url(address, QUrl::StrictMode);
        return url.isValid() && (url.scheme() == "http" || url.scheme() == "https" || url.scheme() == "socks5")
            && !url.host().isEmpty() && url.port(-1) > 0 && url.userInfo().isEmpty()
            && (url.path().isEmpty() || url.path() == "/") && !url.hasFragment() && !url.hasQuery();
    }

    QJsonObject route(const QUrl &server) const {
        if (!valid()) return {{"error", "请检查网络设置中的代理地址。"}};
        if (mode == "custom") return {{"proxy", address}};
#ifdef Q_OS_MACOS
        QHostAddress literal(server.host());
        const auto targets = literal.isNull() ? QHostInfo::fromName(server.host()).addresses()
                                              : QList<QHostAddress>{literal};
        int longest = 0;
        QJsonObject local;
        for (const auto &iface : QNetworkInterface::allInterfaces()) {
            if (!iface.flags().testFlag(QNetworkInterface::IsRunning)
                || iface.flags().testFlag(QNetworkInterface::IsPointToPoint)
                || iface.name().startsWith("utun") || iface.name().startsWith("tap")
                || (iface.type() != QNetworkInterface::Ethernet && iface.type() != QNetworkInterface::Wifi
                    && !iface.name().startsWith("bridge"))) continue;
            for (const auto &entry : iface.addressEntries()) {
                for (const auto &ip : targets) {
                    if (entry.prefixLength() <= longest || ip.isLoopback() || ip.isMulticast()
                        || !ip.isInSubnet(entry.ip(), entry.prefixLength())) continue;
                    longest = entry.prefixLength();
                    local = {{"interface", iface.name()}, {"lan_address", ip.toString().section('%',0,0)},
                             {"prefix", longest}};
                }
            }
        }
        if (!local.isEmpty()) return local;
#endif
        if (mode == "system") {
            for (const auto &proxy : QNetworkProxyFactory::systemProxyForQuery(QNetworkProxyQuery(server))) {
                if (proxy.type() == QNetworkProxy::NoProxy) return {};
                if (proxy.type() != QNetworkProxy::HttpProxy && proxy.type() != QNetworkProxy::Socks5Proxy
                    && proxy.type() != QNetworkProxy::HttpCachingProxy) continue;
                QUrl url;
                url.setScheme(proxy.type() == QNetworkProxy::Socks5Proxy ? "socks5" : "http");
                url.setHost(proxy.hostName());
                url.setPort(proxy.port());
                return {{"proxy", url.toString(QUrl::FullyEncoded)}};
            }
        }
        return {};
    }
};
