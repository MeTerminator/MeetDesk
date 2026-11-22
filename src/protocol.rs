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
    #[serde(default)]
    pub enable_ipv6: bool,
    #[serde(default)]
    pub enable_webrtc: bool,
    #[serde(default)]
    pub ice_servers: String,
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
    pub token: String,
    pub device_id: String,
    pub transport: Network,
}

#[derive(Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Device {
    pub id: String,
    pub name: String,
    pub platform: String,
    pub arch: String,
    #[serde(default)]
    pub online: bool,
    #[serde(default)]
    pub sharing: bool,
}

#[derive(Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Mode {
    Control,
    View,
    Files,
    Tunnel,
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
}

#[derive(Deserialize, Serialize)]
pub struct Pulse {
    pub signaling_online: bool,
}

#[derive(Deserialize, Serialize)]
pub struct Presence {
    pub sharing: bool,
    pub grants: Vec<Grant>,
}

#[derive(Deserialize, Serialize)]
pub struct NativeProfile {
    pub id: String,
    pub network: Network,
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
}

pub fn peer_id(device: &str) -> String {
    format!("m{}", &device[..23])
}
