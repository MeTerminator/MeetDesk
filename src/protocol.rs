use std::net::SocketAddr;

use serde::{Deserialize, Serialize};

#[derive(Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Network {
    pub rendezvous: String,
    pub relay: String,
    pub key: String,
    #[serde(default)]
    pub registration: String,
    #[serde(default)]
    pub websocket: bool,
    #[serde(default)]
    pub force_relay: bool,
    pub enable_tcp: Option<bool>,
    #[serde(default)]
    pub enable_udp: bool,
    #[serde(default = "direct_enabled_by_default", alias = "enableIPv6")]
    pub enable_ipv6: bool,
    #[serde(default = "direct_enabled_by_default")]
    pub enable_webrtc: bool,
    #[serde(default)]
    pub ice_servers: String,
}

fn direct_enabled_by_default() -> bool {
    true
}

#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Login {
    pub username: String,
    pub password: String,
    pub install_key: String,
    pub name: String,
    pub platform: String,
    pub arch: String,
}

#[derive(Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Welcome {
    #[serde(default)]
    pub refresh_token: String,
    pub token: String,
    pub device_id: String,
    pub transport: Network,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub share_options: Option<ShareOptions>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub client_lock: Option<ClientLock>,
}

/// The only lock information returned to the device itself. Older brokers
/// omit it, which is distinct from an unlocked device without a password.
#[derive(Clone, Copy, Deserialize, Serialize, PartialEq, Eq)]
pub struct ClientLock {
    pub configured: bool,
    pub locked: bool,
}

#[derive(Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Device {
    pub id: String,
    pub name: String,
    pub platform: String,
    pub arch: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub wallpaper_version: String,
    #[serde(default)]
    pub online: bool,
    #[serde(default)]
    pub sharing: bool,
    /// Own desktop only. Missing on legacy brokers. Never grants access by itself.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sharing_preference: Option<bool>,
    /// Ephemeral, scoped to the desktop requesting the directory.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub wireless_display: Option<DisplayStatus>,
}

#[derive(Clone, Deserialize, Serialize)]
pub struct DisplayStatus {
    pub ready: bool,
    pub id: String,
    pub state: String,
}

#[derive(Deserialize, Serialize)]
pub struct DisplayInvitation {
    pub id: String,
    pub device: String,
    pub name: String,
    pub platform: String,
}

/// Android dialog defaults only. Screen capture still requires a live session.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ShareOptions {
    pub root: bool,
    pub audio: bool,
    pub input: bool,
    pub tools: bool,
}

impl Device {
    pub fn is_headless(&self) -> bool {
        self.platform.ends_with("-headless")
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Mode {
    Control,
    View,
    Files,
    Tunnel,
    Terminal,
}

impl Mode {
    pub fn supports_headless(self) -> bool {
        matches!(self, Self::Files | Self::Terminal | Self::Tunnel)
    }

    pub fn supports_desktop_video(self) -> bool {
        matches!(self, Self::Control | Self::View)
    }
}

#[derive(Deserialize, Serialize)]
pub struct Start {
    pub target: String,
    pub mode: Mode,
}

#[derive(Clone, Deserialize, Serialize)]
pub struct Grant {
    pub id: String,
    pub controller: String,
    pub target: String,
    pub secret: String,
    pub mode: Mode,
    #[serde(
        default,
        rename = "wirelessDisplay",
        skip_serializing_if = "std::ops::Not::not"
    )]
    pub wireless_display: bool,
}

#[derive(Deserialize, Serialize)]
pub struct Pulse {
    pub signaling_online: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub direct: Option<DirectHost>,
}

#[derive(Deserialize, Serialize)]
pub struct Presence {
    pub sharing: bool,
    pub grants: Vec<Grant>,
    #[serde(
        default,
        rename = "clientLock",
        skip_serializing_if = "Option::is_none"
    )]
    pub client_lock: Option<ClientLock>,
    #[serde(
        default,
        rename = "wirelessDisplay",
        skip_serializing_if = "Option::is_none"
    )]
    pub wireless_display: Option<DisplayInvitation>,
    #[serde(default)]
    pub direct_requests: Vec<(String, DirectRequest)>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub ice_offers: Vec<(String, IceSignal)>,
}

#[derive(Clone, Deserialize, Serialize)]
pub struct IceSignal {
    pub attempt: String,
    pub endpoint: String,
}

#[derive(Clone, Deserialize, Serialize)]
pub struct IceAnswer {
    #[serde(flatten)]
    pub signal: IceSignal,
    pub key: String,
}

#[derive(Clone, Deserialize, Serialize)]
pub struct DirectHost {
    pub key: String,
    pub lan: Vec<SocketAddr>,
    pub mapped: Option<SocketAddr>,
}

#[derive(Clone, Default, Deserialize, Serialize)]
pub struct DirectRequest {
    pub p2p: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ipv6: Option<SocketAddr>,
    pub mapped: Option<SocketAddr>,
}

pub fn lan_candidate(addr: SocketAddr) -> bool {
    addr.port() != 0
        && match addr {
            SocketAddr::V4(addr) => {
                let ip = addr.ip();
                !ip.is_unspecified()
                    && !ip.is_loopback()
                    && !ip.is_multicast()
                    && !ip.is_broadcast()
            }
            SocketAddr::V6(addr) => {
                let ip = addr.ip();
                addr.scope_id() == 0
                    && matches!(ip.segments()[0], 0x2000..=0x3fff | 0xfc00..=0xfdff)
            }
        }
}

pub fn global_ipv6_candidate(addr: SocketAddr) -> bool {
    matches!(addr, SocketAddr::V6(v6) if v6.port() != 0 && v6.scope_id() == 0
        && (0x2000..=0x3fff).contains(&v6.ip().segments()[0]))
}

pub fn public_candidate(addr: SocketAddr) -> bool {
    let std::net::IpAddr::V4(ip) = addr.ip() else {
        return false;
    };
    let [a, b, ..] = ip.octets();
    addr.port() != 0
        && (1..224).contains(&a)
        && !(a == 100 && (64..128).contains(&b))
        && !ip.is_loopback()
        && !ip.is_private()
        && !ip.is_link_local()
        && !ip.is_documentation()
}

#[derive(Clone, Default, Deserialize, PartialEq, Serialize)]
pub struct ConnectionRoute {
    #[serde(default)]
    pub proxy: Option<String>,
    #[serde(default)]
    pub interface: Option<String>,
    #[serde(default)]
    pub lan_address: Option<std::net::IpAddr>,
    #[serde(default)]
    pub prefix: Option<u8>,
}

#[derive(Deserialize, Serialize)]
pub struct NativeProfile {
    pub id: String,
    pub network: Network,
    #[serde(default)]
    pub route: ConnectionRoute,
    pub ca: Option<String>,
}

#[derive(Deserialize, Serialize)]
pub struct NativeHost {
    pub profile: NativeProfile,
    pub server: String,
    pub token: String,
}

#[derive(Deserialize, Serialize)]
pub struct NativeViewer {
    pub profile: NativeProfile,
    pub grant: Grant,
    pub tool: Mode,
    #[serde(default)]
    pub target_name: String,
    #[serde(default)]
    pub account: Option<NativeAccount>,
}

#[derive(Clone, Deserialize, Serialize)]
pub struct NativeAccount {
    pub server: String,
    pub token: String,
}

#[derive(Clone, Copy, Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum PowerOperation {
    Restart,
    Shutdown,
}

#[derive(Deserialize, Serialize)]
pub struct NativeViewerLaunch {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub power: Option<PowerOperation>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub start_menu: Option<String>,
    pub profile: NativeProfile,
    pub target: String,
    pub target_name: String,
    pub tool: Mode,
    pub account: NativeAccount,
}

pub fn peer_id(device: &str) -> String {
    format!("m{}", &device[..23])
}
