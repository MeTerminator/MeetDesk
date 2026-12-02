#pragma once

#include <QCoreApplication>
#include <QDeadlineTimer>
#include <QDir>
#include <QFileInfo>
#include <QHostInfo>
#include <QJsonObject>
#include <QNetworkInterface>
#include <QNetworkProxyFactory>
#include <QSettings>
#include <QUrl>

#ifdef Q_OS_MACOS
#include <dns_sd.h>
#include <poll.h>
#endif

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
        QList<QNetworkInterface> lanInterfaces;
        bool hasTunnel = false;
        QJsonObject local;
        for (const auto &iface : QNetworkInterface::allInterfaces()) {
            if (!iface.flags().testFlag(QNetworkInterface::IsUp)
                || !iface.flags().testFlag(QNetworkInterface::IsRunning)) continue;
            if (iface.flags().testFlag(QNetworkInterface::IsPointToPoint)
                || iface.name().startsWith("utun") || iface.name().startsWith("tap")) {
                for (const auto &entry : iface.addressEntries())
                    hasTunnel |= !entry.ip().isLinkLocal() && !entry.ip().isLoopback();
                continue;
            }
            if (iface.type() != QNetworkInterface::Ethernet && iface.type() != QNetworkInterface::Wifi
                && !iface.name().startsWith("bridge")) continue;
            if (iface.addressEntries().isEmpty()) continue;
            lanInterfaces.append(iface);
            const auto candidate = localRoute(iface, targets);
            if (candidate.value("prefix").toInt() > local.value("prefix").toInt()) local = candidate;
        }
        if (local.isEmpty() && mode == "direct" && hasTunnel && literal.isNull()
            && !server.host().isEmpty()) {
            const auto host = QUrl::toAce(server.host());
            const QDeadlineTimer deadline(1200);
            for (const auto &iface : lanInterfaces) {
                if (deadline.hasExpired()) break;
                if (iface.name().startsWith("awdl") || iface.name().startsWith("llw")) continue;
                local = scopedRoute(iface, host, qMin<qint64>(500, deadline.remainingTime()));
                if (!local.isEmpty()) break;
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

#ifdef Q_OS_MACOS
private:
    static QJsonObject localRoute(const QNetworkInterface &iface, const QList<QHostAddress> &targets) {
        int longest = 0;
        QJsonObject local;
        for (const auto &entry : iface.addressEntries()) {
            for (const auto &ip : targets) {
                if (entry.prefixLength() <= longest || ip.isLoopback() || ip.isMulticast()
                    || (ip.protocol() == QAbstractSocket::IPv6Protocol && ip.isLinkLocal())
                    || !ip.isInSubnet(entry.ip(), entry.prefixLength())) continue;
                longest = entry.prefixLength();
                local = {{"interface", iface.name()}, {"lan_address", ip.toString()}, {"prefix", longest}};
            }
        }
        return local;
    }

    static QJsonObject scopedRoute(const QNetworkInterface &iface, const QByteArray &host, int timeout) {
        QList<QHostAddress> addresses;
        DNSServiceRef query = nullptr;
        const auto onAddress = [](DNSServiceRef, DNSServiceFlags flags, uint32_t, DNSServiceErrorType error,
                                   const char *, const sockaddr *address, uint32_t, void *context) {
            if (!error && address && (flags & kDNSServiceFlagsAdd))
                static_cast<QList<QHostAddress> *>(context)->append(QHostAddress(address));
        };
        // Qualifying the lookup with the LAN interface selects its scoped DNS resolver.
        if (DNSServiceGetAddrInfo(&query, kDNSServiceFlagsTimeout, iface.index(),
                                  kDNSServiceProtocol_IPv4 | kDNSServiceProtocol_IPv6,
                                  host.constData(), onAddress, &addresses) != kDNSServiceErr_NoError)
            return {};
        pollfd fd{DNSServiceRefSockFD(query), POLLIN, 0};
        const QDeadlineTimer deadline(timeout);
        QJsonObject local;
        while (local.isEmpty() && !deadline.hasExpired()
               && poll(&fd, 1, deadline.remainingTime()) > 0 && (fd.revents & POLLIN)) {
            if (DNSServiceProcessResult(query) != kDNSServiceErr_NoError) break;
            local = localRoute(iface, addresses);
            addresses.clear();
        }
        DNSServiceRefDeallocate(query);
        return local;
    }
#endif
};
