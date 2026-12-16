use std::{
    io,
    net::{Ipv4Addr, SocketAddr, TcpListener, UdpSocket},
    process::Stdio,
    time::Duration,
};

use base::message_proto::{MeetdeskStreamOffer, MeetdeskStreamProfile};
use hbb_common::{
    sodiumoxide::randombytes::{randombytes_into, randombytes_uniform},
    tokio::{self, io::AsyncWriteExt, net::TcpStream, process::Command, time},
};

use crate::meetdesk_moonlight_relay::{endpoint, Relay, Sender, VideoQueueBytes, TCP, UDP};

#[path = "sunshine_startup.rs"]
mod startup;

#[cfg(target_os = "linux")]
#[path = "linux_portal.rs"]
mod linux_portal;

#[cfg(any(windows, test))]
#[path = "sunshine_frames.rs"]
pub(crate) mod helper_frames;

pub(super) struct Host {
    #[cfg(windows)]
    bridge: Option<helper_frames::Bridge>,
    debug_offset: u64,
    pub(super) debug_profile: Option<(u32, u32, u32)>,
    offer: MeetdeskStreamOffer,
    relay: Relay,
    process: Option<(tokio::process::Child, tempfile::TempDir)>,
}

impl Host {
    pub(super) async fn start(
        id: u32,
        display: String,
        _grant_id: String,
        hdr: bool,
        batch_video: bool,
        gamepad: bool,
        touchscreen: bool,
        h264_only_444: bool,
        output: Sender,
    ) -> io::Result<Self> {
        let executable = crate::meetdesk_streaming_paths::sunshine().ok_or_else(|| {
            io::Error::new(io::ErrorKind::NotFound, "bundled Sunshine is missing")
        })?;
        let data = tempfile::Builder::new()
            .prefix("meetdesk-stream-")
            .tempdir()?;
        let address = local_address()?;
        let mut secret = [0; 32];
        randombytes_into(&mut secret);
        let token: String = secret.iter().map(|byte| format!("{byte:02x}")).collect();

        tokio::fs::write(
            data.path().join("apps.json"),
            br#"{"env":{},"apps":[{"name":"Desktop","image-path":"desktop.png"}]}"#,
        )
        .await?;
        // Older portable Sunshine builds default to half the negotiated rate on
        // an idle desktop. Set the floor in the session config they already read.
        let mut command = Command::new(&executable);
        let config = "minimum_fps_target = 3\n";
        #[cfg(target_os = "linux")]
        let config = {
            command.env_remove("MEETDESK_PORTAL");
            if scrap::is_x11() {
                command.env_remove("WAYLAND_DISPLAY");
                format!("{config}capture = x11\n")
            } else {
                linux_portal::attach(&mut command, &display)?;
                format!("{config}capture = portal\n")
            }
        };
        tokio::fs::write(data.path().join("sunshine.conf"), config).await?;
        if let Some(directory) = executable.parent() {
            command.current_dir(directory);
        }
        #[cfg(windows)]
        command.creation_flags(winapi::um::winbase::CREATE_NO_WINDOW);
        #[cfg(windows)]
        let listener = if crate::platform::is_elevated(None).unwrap_or(false) && !crate::platform::is_root() {
            helper_frames::Bridge::listen().map_err(|e| hbb_common::log::warn!("Desktop capture pipe: {e}")).ok()
        } else { None };
        #[cfg(windows)]
        if let Some((name, _)) = &listener {
            command.env("MEETDESK_CAPTURE_PIPE", name)
                .env("MEETDESK_CAPTURE_HOST_PID", std::process::id().to_string());
        } else {
            command.env_remove("MEETDESK_CAPTURE_PIPE");
        }
        let mut process = command
            .env("MEETDESK_SUNSHINE_DATA", data.path())
            .env("MEETDESK_SUNSHINE_SESSION", &token)
            .env("MEETDESK_LIVE_500_KBPS", "1")
            .env("MEETDESK_H264_ONLY_444", if h264_only_444 { "1" } else { "0" })
            .env("MEETDESK_SUNSHINE_DISPLAY", &display)
            .env("MEETDESK_TOUCHSCREEN", if touchscreen { "1" } else { "0" })
            .env("MEETDESK_GAMEPAD", if gamepad { "1" } else { "0" })
            .env("MEETDESK_VIDEO_HDR", if hdr { "1" } else { "0" })
            .arg(format!("port={}", address.port()))
            .arg("--meetdesk-display-stream")
            .stdin(Stdio::piped())
            .kill_on_drop(true)
            .spawn()?;
        drop(command);

        #[cfg(windows)]
        let bridge = listener.and_then(|(_, pipe)| {
            process.id().map(|pid| helper_frames::Bridge::start(pipe, pid, display, _grant_id))
        });

        let certificate = time::timeout(
            Duration::from_secs(40),
            startup::wait(
                &data.path().join("credentials/cacert.pem"),
                endpoint(address, 21),
                endpoint(address, -5),
                || process.try_wait().map(|status| status.is_some()),
                TcpStream::connect,
            ),
        )
        .await??;
        let relay = Relay::host(address, id, output, batch_video).await?;
        Ok(Self {
            #[cfg(windows)]
            bridge,
            offer: MeetdeskStreamOffer {
                id,
                port: address.port().into(),
                // The Wayland helper inherits exactly one authorized PipeWire
                // node. A monitor switch needs a new helper for the new node.
                #[cfg(target_os = "linux")]
                live_display: scrap::is_x11(),
                #[cfg(not(target_os = "linux"))]
                live_display: true,
                gamepad,
                touchscreen,
                certificate,
                token,
                ..Default::default()
            },
            debug_offset: 0,
            debug_profile: None,
            relay,
            process: Some((process, data)),
        })
    }

    #[cfg(windows)]
    pub(super) fn helper_delivered(&self) -> bool {
        self.bridge.as_ref().is_some_and(|bridge| bridge.delivered())
    }

    pub(super) fn debug_frames(&mut self) -> Option<[f64; 3]> {
        use std::io::{Read, Seek, SeekFrom};
        let mut file = std::fs::File::open(self.process.as_ref()?.1.path().join("sunshine.log")).ok()?;
        let size = file.metadata().ok()?.len();
        if self.debug_offset == size { return None; }
        let start = if self.debug_offset > size { 0 } else { self.debug_offset }.max(size.saturating_sub(16384));
        file.seek(SeekFrom::Start(start)).ok()?;
        let mut bytes = Vec::new();
        file.take(size - start).read_to_end(&mut bytes).ok()?;
        let complete = bytes.iter().rposition(|b| *b == b'\n')? + 1;
        self.debug_offset = start + complete as u64;
        let text = String::from_utf8_lossy(&bytes[..complete]);
        let tail = text.lines().rev().find_map(|s| s.split_once("MeetDesk host frames: ").map(|(_,v)| v))?;
        let mut fields = tail.split_ascii_whitespace();
        let mut number = |prefix: &str| fields.next()?.strip_prefix(prefix)?.parse::<f64>().ok().filter(|x| x.is_finite());
        Some([number("target=")?, number("capture_fps=")?, number("encode_fps=")?])
    }

    pub(super) fn video_queue_bytes(&self) -> VideoQueueBytes {
        self.relay.video_queue_bytes()
    }

    pub(super) fn offer(&self) -> MeetdeskStreamOffer {
        self.offer.clone()
    }

    // Keep the authorized helper and relay alive for a warm /resume. The
    // client closes its relay before ENet can deliver a disconnect packet.
    pub(super) async fn pause(&mut self) -> io::Result<()> {
        self.stdin()?.write_all(b"pause\n").await
    }

    fn stdin(&mut self) -> io::Result<&mut tokio::process::ChildStdin> {
        self.process
            .as_mut()
            .and_then(|(process, _)| process.stdin.as_mut())
            .ok_or_else(|| io::Error::from(io::ErrorKind::BrokenPipe))
    }

    pub(super) async fn update_profile(
        &mut self,
        profile: &MeetdeskStreamProfile,
        display: Option<&str>,
    ) -> io::Result<()> {
        if !(5..=crate::meetdesk_video_profile::MAX_VIDEO_FPS).contains(&profile.fps)
            || !(500..=crate::meetdesk_video_profile::MAX_VIDEO_MBPS * 1000)
                .contains(&profile.bitrate_kbps)
        {
            return Ok(());
        }
        if let Some(name) = display.filter(|s| !s.is_empty() && !s.contains(['\r', '\n'])) {
            #[cfg(windows)]
            if let Some(bridge) = &self.bridge { bridge.select(name); }
            self.stdin()?.write_all(format!("display {name}\n").as_bytes()).await?;
        }
        let command = if profile.width >= 2 && profile.height >= 2
            && profile.width <= 4096 && profile.height <= 4096
            && profile.width * profile.height <= 3840 * 2160
        {
            format!("video {} {} {} {} {} {}\n", profile.fps, profile.bitrate_kbps,
                profile.width, profile.height, u8::from(profile.hdr), u8::from(profile.true_color))
        } else {
            format!("profile {} {}\n", profile.fps, profile.bitrate_kbps)
        };
        self.stdin()?.write_all(command.as_bytes()).await?;
        self.debug_profile = Some((profile.width, profile.height, profile.bitrate_kbps));
        Ok(())
    }

    pub(super) fn receive(&self, payload: &hbb_common::bytes::Bytes) {
        self.relay.receive(payload);
    }
}

impl Drop for Host {
    fn drop(&mut self) {
        if let Some((mut process, data)) = self.process.take() {
            // EOF also shuts down the helper if the native host itself exits.
            drop(process.stdin.take());
            tokio::spawn(async move {
                if !matches!(
                    time::timeout(Duration::from_secs(2), process.wait()).await,
                    Ok(Ok(_))
                ) {
                    if let Err(error) = process.kill().await {
                        hbb_common::log::warn!("Could not stop managed Sunshine: {error}");
                    }
                }
                drop(data);
            });
        }
    }
}

fn local_address() -> io::Result<SocketAddr> {
    for _ in 0..16 {
        let port = (35000 + randombytes_uniform(20000)) as u16;
        let address = SocketAddr::from((Ipv4Addr::LOCALHOST, port));
        if TCP
            .iter()
            .all(|&offset| TcpListener::bind(endpoint(address, offset)).is_ok())
            && UDP
                .iter()
                .all(|&offset| UdpSocket::bind(endpoint(address, offset)).is_ok())
        {
            return Ok(address);
        }
    }
    Err(io::Error::new(
        io::ErrorKind::AddrInUse,
        "no local GameStream ports are available",
    ))
}
