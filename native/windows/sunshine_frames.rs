// Only the managed Sunshine child can subscribe. The existing video service
// remains the single reader of the LocalSystem helper's capture buffer.
use std::{
    io,
    sync::{Arc, Mutex, Weak},
    time::Duration,
};

use hbb_common::tokio::{
    self,
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    sync::watch,
    time,
};
#[cfg(windows)]
use hbb_common::tokio::{
    net::windows::named_pipe::{NamedPipeServer, ServerOptions},
    task::JoinHandle,
};
use scrap::{Pixfmt, TraitPixelBuffer};
#[cfg(windows)]
use std::os::windows::io::AsRawHandle;
use std::sync::atomic::{AtomicBool, Ordering};
#[cfg(windows)]
use windows::Win32::{Foundation::HANDLE, System::Pipes::GetNamedPipeClientProcessId};

struct Frame {
    width: u32,
    height: u32,
    pixels: Vec<u8>,
}

struct Subscriber {
    display: String,
    frames: watch::Sender<Option<Arc<Frame>>>,
}

static SUBSCRIBERS: Mutex<Vec<Weak<Subscriber>>> = Mutex::new(Vec::new());

fn subscribers(display: &str) -> Vec<Arc<Subscriber>> {
    let mut live = Vec::new();
    SUBSCRIBERS.lock().unwrap().retain(|weak| {
        let Some(sub) = weak.upgrade() else {
            return false;
        };
        if sub.display == display {
            live.push(sub);
        }
        true
    });
    live
}

pub(crate) fn wanted(display: &str) -> bool {
    !subscribers(display).is_empty()
}

pub(crate) fn publish(display: &str, buffer: &impl TraitPixelBuffer) {
    let sinks = subscribers(display);
    if sinks.is_empty() || !matches!(buffer.pixfmt(), Pixfmt::BGRA) {
        return;
    }
    let (w, h) = (buffer.width(), buffer.height());
    if w == 0 || h == 0 || w > 16384 || h > 16384 || w * h > 8192 * 4320 {
        return;
    }
    let row = w * 4;
    let Some(&stride) = buffer.stride().first() else {
        return;
    };
    if stride < row || buffer.data().len() / stride < h {
        return;
    }
    let mut pixels = Vec::with_capacity(row * h);
    for line in buffer.data().chunks_exact(stride).take(h) {
        pixels.extend_from_slice(&line[..row]);
    }
    let frame = Some(Arc::new(Frame {
        width: w as u32,
        height: h as u32,
        pixels,
    }));
    for sink in sinks {
        sink.frames.send_replace(frame.clone());
    }
}

#[cfg(windows)]
pub(super) struct Bridge {
    task: JoinHandle<()>,
    display: watch::Sender<String>,
    delivered: Arc<AtomicBool>,
}

#[cfg(windows)]
impl Drop for Bridge {
    fn drop(&mut self) {
        self.task.abort();
    }
}

#[cfg(windows)]
impl Bridge {
    pub(super) fn listen() -> io::Result<(String, NamedPipeServer)> {
        let name = format!(r"\\.\pipe\meetdesk-capture-{}", uuid::Uuid::new_v4());
        let server = ServerOptions::new()
            .first_pipe_instance(true)
            .max_instances(1)
            .reject_remote_clients(true)
            .create(&name)?;
        Ok((name, server))
    }

    pub(super) fn start(
        mut pipe: NamedPipeServer,
        pid: u32,
        selected: String,
        grant: String,
    ) -> Self {
        let (display, mut selected) = watch::channel(selected);
        let delivered = Arc::new(AtomicBool::new(false));
        let ready = delivered.clone();
        let task = tokio::spawn(async move {
            while pipe.connect().await.is_ok() {
                let mut peer = 0;
                let verified =
                    unsafe { GetNamedPipeClientProcessId(HANDLE(pipe.as_raw_handle()), &mut peer) }
                        .is_ok()
                        && peer == pid;
                if verified {
                    let allowed = || {
                        crate::meetdesk_session::grant_live(&grant)
                            && crate::portable_service::client::running()
                    };
                    let _ = serve(&mut pipe, &mut selected, allowed, &ready).await;
                }
                ready.store(false, Ordering::Release);
                if pipe.disconnect().is_err() {
                    break;
                }
            }
        });
        Self {
            task,
            display,
            delivered,
        }
    }

    pub(super) fn select(&self, name: &str) {
        self.display.send_if_modified(|current| {
            if current == name {
                return false;
            }
            *current = name.to_owned();
            true
        });
    }

    pub(super) fn delivered(&self) -> bool {
        self.delivered.load(Ordering::Acquire)
    }
}

async fn serve(
    pipe: &mut (impl AsyncRead + AsyncWrite + Unpin),
    selected: &mut watch::Receiver<String>,
    allowed: impl Fn() -> bool,
    delivered: &AtomicBool,
) -> io::Result<()> {
    let len = time::timeout(Duration::from_secs(1), pipe.read_u8()).await?? as usize;
    let mut name = vec![0; len];
    time::timeout(Duration::from_secs(1), pipe.read_exact(&mut name)).await??;
    let name = String::from_utf8(name).map_err(io::Error::other)?;
    if *selected.borrow_and_update() != name || !allowed() {
        return Ok(());
    }
    let (frames, mut latest) = watch::channel(None);
    let sub = Arc::new(Subscriber {
        display: name,
        frames,
    });
    SUBSCRIBERS.lock().unwrap().push(Arc::downgrade(&sub));
    loop {
        let frame = tokio::select! {
            _ = selected.changed() => return Ok(()),
            updated = latest.changed() => {
                if updated.is_err() { return Ok(()); }
                latest.borrow_and_update().clone()
            }
            _ = time::sleep(Duration::from_millis(250)) => None,
        };
        if !allowed() {
            return Ok(());
        }
        time::timeout(Duration::from_secs(3), async {
            if let Some(frame) = frame {
                pipe.write_u32_le(frame.width).await?;
                pipe.write_u32_le(frame.height).await?;
                pipe.write_all(&frame.pixels).await?;
                delivered.store(true, Ordering::Release);
            } else {
                pipe.write_all(&[0; 8]).await?;
            }
            io::Result::Ok(())
        })
        .await??;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    struct PaddedPixels;

    impl TraitPixelBuffer for PaddedPixels {
        fn width(&self) -> usize {
            1
        }
        fn height(&self) -> usize {
            2
        }
        fn pixfmt(&self) -> Pixfmt {
            Pixfmt::BGRA
        }
        fn stride(&self) -> Vec<usize> {
            vec![8]
        }
        fn data(&self) -> &[u8] {
            &[1, 2, 3, 4, 0, 0, 0, 0, 5, 6, 7, 8, 0, 0, 0, 0]
        }
    }

    #[test]
    fn forwards_selected_display_until_revoked() {
        tokio::runtime::Runtime::new().unwrap().block_on(async {
            let (mut client, mut host) = tokio::io::duplex(64);
            let (_selected, mut display) = watch::channel("monitor-A".to_owned());
            let live = AtomicBool::new(true);
            let delivered = AtomicBool::new(false);
            let consumer = async {
                client.write_all(b"\x09monitor-A").await.unwrap();
                time::timeout(Duration::from_secs(2), async {
                    while !wanted("monitor-A") {
                        tokio::task::yield_now().await;
                    }
                })
                .await
                .unwrap();
                assert!(!wanted("monitor-B"));
                publish("monitor-B", &PaddedPixels);
                publish("monitor-A", &PaddedPixels);
                let mut packet = [0; 16];
                client.read_exact(&mut packet).await.unwrap();
                assert_eq!(packet, [1, 0, 0, 0, 2, 0, 0, 0, 1, 2, 3, 4, 5, 6, 7, 8]);
                live.store(false, Ordering::Release);
                publish("monitor-A", &PaddedPixels);
            };
            let (result, _) = tokio::join!(
                serve(
                    &mut host,
                    &mut display,
                    || live.load(Ordering::Acquire),
                    &delivered
                ),
                consumer
            );
            result.unwrap();
            drop(host);
            assert!(delivered.load(Ordering::Acquire));
            assert!(!wanted("monitor-A"));
            assert_eq!(client.read(&mut [0; 1]).await.unwrap(), 0);
        });
    }

    #[test]
    fn rejects_wrong_display_and_expired_grant() {
        tokio::runtime::Runtime::new().unwrap().block_on(async {
            for (request, live) in [(b"\x01B", true), (b"\x01A", false)] {
                let (mut client, mut host) = tokio::io::duplex(16);
                let (_selected, mut display) = watch::channel("A".to_owned());
                client.write_all(request).await.unwrap();
                serve(&mut host, &mut display, || live, &AtomicBool::new(false))
                    .await
                    .unwrap();
                drop(host);
                assert_eq!(client.read(&mut [0; 1]).await.unwrap(), 0);
            }
        });
    }
}
