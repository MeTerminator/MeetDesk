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

use crate::meetdesk_moonlight_relay::{endpoint, Relay, Sender, TCP, UDP};

pub(super) struct Host {
    offer: MeetdeskStreamOffer,
    relay: Relay,
    process: Option<(tokio::process::Child, tempfile::TempDir)>,
}

impl Host {
    pub(super) async fn start(
        id: u32,
        display: String,
        hdr: bool,
        batch_video: bool,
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
        let mut command = Command::new(&executable);
        if let Some(directory) = executable.parent() {
            command.current_dir(directory);
        }
        #[cfg(windows)]
        command.creation_flags(winapi::um::winbase::CREATE_NO_WINDOW);
        let mut process = command
            .env("MEETDESK_SUNSHINE_DATA", data.path())
            .env("MEETDESK_SUNSHINE_SESSION", &token)
            .env("MEETDESK_SUNSHINE_DISPLAY", display)
            .env("MEETDESK_VIDEO_HDR", if hdr { "1" } else { "0" })
            .arg(format!("port={}", address.port()))
            .arg("--meetdesk-display-stream")
            .stdin(Stdio::piped())
            .kill_on_drop(true)
            .spawn()?;

        let certificate = time::timeout(Duration::from_secs(40), async {
            let cert_path = data.path().join("credentials/cacert.pem");
            loop {
                if process.try_wait()?.is_some() {
                    return Err(io::Error::other(
                        "Sunshine exited before opening the stream",
                    ));
                }
                if let Ok(cert) = tokio::fs::read_to_string(&cert_path).await {
                    if TcpStream::connect(endpoint(address, -5)).await.is_ok()
                        && TcpStream::connect(endpoint(address, 21)).await.is_ok()
                    {
                        return Ok(cert);
                    }
                }
                time::sleep(Duration::from_millis(100)).await;
            }
        })
        .await??;
        let relay = Relay::host(address, id, output, batch_video).await?;
        Ok(Self {
            offer: MeetdeskStreamOffer {
                id,
                port: address.port().into(),
                live_display: true,
                certificate,
                token,
                ..Default::default()
            },
            relay,
            process: Some((process, data)),
        })
    }

    pub(super) fn offer(&self) -> MeetdeskStreamOffer {
        self.offer.clone()
    }

    pub(super) async fn update_profile(
        &mut self,
        profile: &MeetdeskStreamProfile,
        display: Option<&str>,
    ) -> io::Result<()> {
        if !(5..=crate::meetdesk_moonlight::MAX_VIDEO_FPS).contains(&profile.fps)
            || !(1000..=crate::meetdesk_moonlight::MAX_VIDEO_MBPS * 1000)
                .contains(&profile.bitrate_kbps)
        {
            return Ok(());
        }
        let stdin = self
            .process
            .as_mut()
            .and_then(|(process, _)| process.stdin.as_mut())
            .ok_or_else(|| io::Error::from(io::ErrorKind::BrokenPipe))?;
        if let Some(name) = display.filter(|s| !s.is_empty() && !s.contains(['\r', '\n'])) {
            stdin.write_all(format!("display {name}\n").as_bytes()).await?;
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
        stdin.write_all(command.as_bytes()).await
    }

    pub(super) fn receive(&self, payload: &[u8]) {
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
