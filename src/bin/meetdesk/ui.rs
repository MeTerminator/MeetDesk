use std::fmt::Write;

use meetdesk::protocol::Device;

use super::{Page, SignedIn};

pub(super) fn render(
    path: &str,
    user: Option<&SignedIn>,
    mut devices: Vec<Device>,
    page: Page,
    note: &str,
) -> String {
    let mut html = String::from(
        r#"<!doctype html><html lang="zh-CN"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>MeetDesk</title><link rel="stylesheet" href="/panel.css">"#,
    );
    if user.is_some() && page.tab.as_deref() != Some("detail") {
        html.push_str(r#"<meta http-equiv="refresh" content="8">"#);
    }
    html.push_str("</head><body>");
    let notice = if note.is_empty() {
        String::new()
    } else {
        format!(r#"<p class="notice" role="status">{}</p>"#, escape(note))
    };
    let Some(user) = user else {
        let _ = write!(
            html,
            r#"<main class="login-screen"><div class="login-visual">{}<div class="orbit" aria-hidden="true"></div><div class="orb-copy"><h2>自己的设备，随时可达。</h2><p>在你管理的服务器上连接、查看和控制自己的电脑。</p></div></div><div class="login-panel"><section class="login-card"><h1>连接 MeetDesk</h1><p>输入自托管服务器地址和账号。</p>{notice}<form method="post" action="{path}"><input type="hidden" name="action" value="login"><label>服务器地址<input name="server" required placeholder="desk.example.com:8443" autocomplete="url"></label><label>账号<input name="username" required autocomplete="username"></label><label>密码<input name="password" type="password" required autocomplete="current-password"></label><button class="button primary">登录</button></form></section></div></main></body></html>"#,
            brand()
        );
        return html;
    };
    let local = user.welcome.device_id.as_str();
    devices.sort_by_key(|d| (d.id != local, d.name.to_lowercase()));
    let selected = page
        .device
        .as_ref()
        .and_then(|value| devices.iter().find(|d| &d.id == value));
    let tabs = ["general", "security", "keyboard", "network"];
    let tab = page.tab.as_deref().filter(|key| tabs.contains(key));
    let detail = page.tab.as_deref() == Some("detail");
    let current = if tab.is_some() {
        "设置"
    } else if let Some(d) = selected {
        &d.name
    } else {
        "全部设备"
    };
    let _ = write!(
        html,
        r#"<div class="shell"><aside class="sidebar">{}<nav class="nav" aria-label="设备导航"><p class="nav-label">我的设备</p><div class="sidebar-devices">"#,
        brand()
    );
    for d in devices.iter().filter(|d| d.id != local) {
        let name = escape(&d.name);
        let active = selected.is_some_and(|chosen| d.id == chosen.id) && tab.is_none();
        let _ = write!(
            html,
            r#"<a class="nav-item"{} href="{path}?device={}"><span class="device-icon">▤</span><span>{name}</span>{}</a>"#,
            aria_current(active),
            d.id,
            dot(d.online)
        );
    }
    let _ = write!(
        html,
        r#"</div><a class="nav-item"{} href="{path}"><span class="device-icon">⊞</span><span>全部设备</span></a></nav><div class="sidebar-foot"><a class="nav-item"{} href="{path}?tab=general">⚙　设置</a></div></aside><main class="workspace"><header class="topbar"><strong>{}</strong><div class="top-actions"><span class="identity">{}</span><a class="button" href="{path}">刷新</a><a class="button icon" aria-label="设置" href="{path}?tab=general">⚙</a></div></header><div class="content">{notice}"#,
        aria_current(selected.is_none() && tab.is_none()),
        aria_current(tab.is_some()),
        escape(current),
        escape(&user.username)
    );

    if let Some(tab) = tab {
        settings(
            &mut html,
            path,
            tab,
            user,
            devices.iter().find(|device| device.id == local),
        );
    } else if let Some(device) = selected.filter(|d| !detail && d.id != local) {
        let enabled = device.online && device.sharing;
        let description = if enabled {
            "连接设备后，在 RustDesk 会话窗口操作。"
        } else if device.online {
            "请在该设备上开启同账号访问。"
        } else {
            "设备上线后可连接。"
        };
        let _ = write!(
            html,
            r#"<div class="device-heading"><div><h1>{}</h1>{}</div><a class="button" href="{path}?tab=detail&amp;device={}">设备详情</a></div><section class="hero"><div class="orbit" aria-hidden="true"></div><div><h2>远程桌面</h2><p>{description}</p></div>{}</section><div class="hero-tools">{}{}{}</div>"#,
            escape(&device.name),
            status(device),
            device.id,
            form(
                path,
                "control",
                Some(&device.id),
                "进入桌面　→",
                "primary",
                !enabled
            ),
            form(path, "view", Some(&device.id), "观看模式", "", !enabled),
            form(path, "files", Some(&device.id), "文件传输", "", !enabled),
            form(path, "tunnel", Some(&device.id), "端口映射", "", !enabled)
        );
    } else {
        let _ = write!(
            html,
            r#"<div class="page-heading"><h1>全部设备</h1><p>在其他电脑上登录同一服务器和账号，即可自动登记到设备列表。</p></div><div class="group-title"><h2>电脑</h2><span>{} 台</span></div><div class="device-list">"#,
            devices.len()
        );
        for d in &devices {
            let name = escape(&d.name);
            let system = platform(&d.platform);
            let body = format!(
                r#"<span class="tile">{}</span><span><strong>{name}</strong><small>{system}</small></span>"#,
                if d.platform == "windows" {
                    "⊞"
                } else {
                    "▤"
                }
            );
            let device_link = if d.id == local {
                format!(r#"<div class="row-name">{body}</div><span class="tag">本机</span>"#)
            } else {
                format!(
                    r#"<a class="row-name" href="{path}?device={}">{body}</a>"#,
                    d.id
                )
            };
            let _ = write!(
                html,
                r#"<article class="device-row">{device_link}{}<a class="button icon" aria-label="设备详情" href="{path}?tab=detail&amp;device={}">ⓘ</a></article>"#,
                status(d),
                d.id
            );
        }
        let _ = write!(
            html,
            r#"</div><section class="local-card"><div><h2>本机远程访问</h2><p>在安全设置中管理同账号设备访问。</p></div><a class="button" href="{path}?tab=security">安全设置</a></section>"#
        );
    }
    html.push_str("</div></main></div>");
    if detail {
        if let Some(device) = selected {
            device_details(
                &mut html,
                path,
                device,
                local,
                page.message.as_deref() == Some("确认移除"),
            );
        }
    }
    html.push_str("</body></html>");
    html
}

fn settings(html: &mut String, path: &str, tab: &str, account: &SignedIn, local: Option<&Device>) {
    html.push_str(r#"<div class="page-heading"><h1>设置</h1></div><nav class="settings-nav" aria-label="设置分类">"#);
    for (id, name) in [
        ("general", "常规"),
        ("security", "安全"),
        ("keyboard", "键盘"),
        ("network", "网络"),
    ] {
        let _ = write!(
            html,
            r#"<a class="button"{} href="{path}?tab={id}">{name}</a>"#,
            aria_current(tab == id)
        );
    }
    html.push_str(r#"</nav><section class="settings-card">"#);
    match tab {
        "security" => {
            let sharing = local.is_some_and(|d| d.sharing);
            let _ = write!(
                html,
                r#"<div class="setting-row"><div><strong>允许同账号设备访问本机</strong><p>{}</p></div>{}</div>"#,
                if sharing {
                    "已开启。关闭后，当前进入本机的会话将结束。"
                } else {
                    "已关闭。开启后，同账号设备可远程访问本机。"
                },
                form(
                    path,
                    if sharing { "disable" } else { "enable" },
                    None,
                    if sharing { "关闭" } else { "开启" },
                    if sharing { "" } else { "primary" },
                    !sharing && !local.is_some_and(|d| d.online)
                )
            );
        }
        "network" => {
            let network = &account.welcome.transport;
            let _ = write!(
                html,
                r#"<div class="setting-row"><strong>账号服务器</strong><span class="value">{}</span></div><div class="setting-row"><strong>信令</strong><span class="value">{}</span></div><div class="setting-row"><strong>中继</strong><span class="value">{}</span></div>"#,
                escape(&account.server),
                escape(&network.rendezvous),
                escape(&network.relay)
            );
        }
        "keyboard" => {
            html.push_str(r#"<div class="setting-row"><div><strong>远控键盘</strong><p>键盘映射、输入模式和会话快捷键可在 RustDesk 远控窗口中设置。</p></div></div>"#);
        }
        _ => {
            if let Some(device) = local {
                let _ = write!(
                    html,
                    r#"<div class="setting-row"><div><strong>本机</strong><p>{}</p></div><a class="button" href="{path}?tab=detail&amp;device={}">设备详情</a></div>"#,
                    escape(&device.name),
                    device.id
                );
            }
            let _ = write!(
                html,
                r#"<div class="setting-row"><div><strong>当前账号</strong><p>{}</p></div>{}</div>"#,
                escape(&account.username),
                form(path, "logout", None, "退出登录", "danger", false)
            );
        }
    }
    html.push_str("</section>");
}

fn device_details(html: &mut String, path: &str, device: &Device, local: &str, confirmation: bool) {
    let name = escape(&device.name);
    let system = platform(&device.platform);
    let arch = escape(&device.arch);
    let id = &device.id;
    let _ = write!(
        html,
        r#"<div class="sheet-backdrop"><section class="sheet" role="dialog" aria-labelledby="device-title"><header><h2 id="device-title">设备详情</h2><a class="button" href="{path}">关闭</a></header><dl><div><dt>系统</dt><dd>{system}</dd></div><div><dt>架构</dt><dd>{arch}</dd></div><div><dt>状态</dt><dd>{}</dd></div></dl><form method="post" action="{path}"><input type="hidden" name="action" value="rename"><input type="hidden" name="device" value="{id}"><label>设备名称<input name="name" value="{name}" required maxlength="64"></label><button class="button primary">保存名称</button></form>"#,
        status(device)
    );
    if device.id != local {
        if confirmation {
            let _ = write!(
                html,
                r#"<p>移除后，该设备的登录和远控会话将失效。</p>{}"#,
                form(path, "remove", Some(id), "确认移除", "danger", false)
            );
        } else {
            let _ = write!(
                html,
                r#"<a class="button danger" href="{path}?tab=detail&amp;device={id}&amp;message=%E7%A1%AE%E8%AE%A4%E7%A7%BB%E9%99%A4">移除设备</a>"#
            );
        }
    }
    html.push_str("</section></div>");
}

fn brand() -> &'static str {
    r#"<div class="brand"><span class="brand-mark" aria-hidden="true">▣</span>MeetDesk</div>"#
}

fn aria_current(selected: bool) -> &'static str {
    if selected {
        r#" aria-current="page""#
    } else {
        ""
    }
}

fn platform(value: &str) -> String {
    match value {
        "windows" => "Windows".into(),
        "darwin" | "macos" => "macOS".into(),
        "linux" => "Linux".into(),
        _ => escape(value),
    }
}

fn dot(online: bool) -> &'static str {
    if online {
        r#"<span class="dot on"></span>"#
    } else {
        r#"<span class="dot"></span>"#
    }
}

fn status(device: &Device) -> String {
    format!(
        r#"<span class="status{}">{}{}</span>"#,
        if device.online { " on" } else { "" },
        dot(device.online),
        if device.online { "在线" } else { "离线" }
    )
}

fn form(
    path: &str,
    action: &str,
    device: Option<&str>,
    label: &str,
    style: &str,
    disabled: bool,
) -> String {
    let input = device
        .map(|d| format!(r#"<input type="hidden" name="device" value="{d}">"#))
        .unwrap_or_default();
    format!(
        r#"<form method="post" action="{path}" class="op"><input type="hidden" name="action" value="{action}">{input}<button class="button {style}"{}>{label}</button></form>"#,
        if disabled { " disabled" } else { "" }
    )
}

fn escape(value: &str) -> String {
    value
        .replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
        .replace('\'', "&#39;")
}
