use std::{
    collections::HashMap,
    future::Future,
    io,
    net::{IpAddr, Ipv4Addr, SocketAddr},
    sync::{atomic::{AtomicU64, Ordering::Relaxed}, Arc, Mutex},
    time::{Duration, Instant},
};

use base::message_proto::{message, misc, Message, Misc};
use hbb_common::bytes::Bytes;
use hbb_common::tokio::{
    self,
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream, UdpSocket},
    sync::mpsc,
    task::JoinHandle,
    time::timeout,
};

pub(super) const TCP: [i16; 2] = [-5, 21];
pub(super) const UDP: [i16; 3] = [9, 10, 11];
const LOOPBACK: IpAddr = IpAddr::V4(Ipv4Addr::LOCALHOST);
const MAX_PACKET: usize = 16 * 1024;
const MAX_CONNECTIONS: usize = 16;
const OPEN: u8 = 0;
const DATA: u8 = 1;
const FIN: u8 = 2;
const RESET: u8 = 3;
const DATAGRAM: u8 = 4;
const VIDEO_BATCH: u8 = 5;
const BATCH_LIMIT: usize = 8;

// Batches contain only datagrams already available at the loopback socket.
fn split_datagram(batch: &[u8]) -> Option<(&[u8], &[u8])> {
    let (length, tail) = batch.split_at_checked(2)?;
    let size = u16::from_be_bytes([length[0], length[1]]) as usize;
    if size > MAX_PACKET {
        return None;
    }
    tail.split_at_checked(size)
}

fn valid_batch(mut batch: &[u8]) -> bool {
    for _ in 0..BATCH_LIMIT {
        let Some((_, rest)) = split_datagram(batch) else {
            return false;
        };
        if rest.is_empty() {
            return true;
        }
        batch = rest;
    }
    false
}

const VIDEO_QUEUE_BUDGET: Duration = Duration::from_millis(100);

struct QueuedVideo {
    since: Instant,
    bytes: u64,
    stats: Arc<VideoQueueStats>,
}

pub(super) struct Queued {
    message: Message,
    video: Option<QueuedVideo>,
}

impl Queued {
    pub(super) fn into_live_message(self) -> Option<Message> {
        if let Some(video) = self.video {
            if video.since.elapsed() >= VIDEO_QUEUE_BUDGET {
                video.stats.expired.fetch_add(video.bytes, Relaxed);
                return None;
            }
        }
        Some(self.message)
    }
}

impl From<Message> for Queued {
    fn from(message: Message) -> Self {
        Self {
            message,
            video: None,
        }
    }
}

pub(super) type Sender = mpsc::Sender<Queued>;

struct Frame<'a> {
    kind: u8,
    id: u32,
    offset: i16,
    body: &'a [u8],
}

impl<'a> Frame<'a> {
    fn decode(bytes: &'a [u8]) -> Option<Self> {
        let [kind, a, b, c, d, e, f, body @ ..] = bytes else {
            return None;
        };
        let id = u32::from_be_bytes([*a, *b, *c, *d]);
        let offset = i16::from_be_bytes([*e, *f]);
        let valid = match *kind {
            OPEN => id != 0 && TCP.contains(&offset) && body.is_empty(),
            DATA => id != 0 && offset == 0 && !body.is_empty() && body.len() <= MAX_PACKET,
            FIN | RESET => id != 0 && offset == 0 && body.is_empty(),
            VIDEO_BATCH => id == 0 && offset == UDP[0] && valid_batch(body),
            DATAGRAM => id == 0 && UDP.contains(&offset) && body.len() <= MAX_PACKET,
            _ => false,
        };
        valid.then_some(Self {
            kind: *kind,
            id,
            offset,
            body,
        })
    }
}

fn packet(stream_id: u32, kind: u8, id: u32, offset: i16, body: &[u8]) -> Message {
    let mut bytes = Vec::with_capacity(11 + body.len());
    bytes.extend(stream_id.to_be_bytes());
    bytes.push(kind);
    bytes.extend(id.to_be_bytes());
    bytes.extend(offset.to_be_bytes());
    bytes.extend_from_slice(body);
    let mut misc = Misc::new();
    misc.set_meetdesk_moonlight_relay(bytes.into());
    let mut msg = Message::new();
    msg.set_misc(misc);
    msg
}

pub(super) fn payload(msg: &Message) -> Option<&Bytes> {
    if let Some(message::Union::Misc(misc)) = &msg.union {
        if let Some(misc::Union::MeetdeskMoonlightRelay(bytes)) = &misc.union {
            return Some(bytes);
        }
    }
    None
}

#[derive(Default)]
struct VideoQueueStats {
    received: AtomicU64,
    rejected: AtomicU64,
    expired: AtomicU64,
}

#[derive(Default)]
pub(super) struct VideoQueueBytes {
    pub received: u64,
    pub rejected: u64,
    pub expired: u64,
}

#[derive(Clone)]
struct Output {
    id: u32,
    sender: Sender,
    video_queue: Arc<VideoQueueStats>,
}

impl Output {
    fn try_send(&self, kind: u8, id: u32, offset: i16, body: &[u8]) {
        let _ = self
            .sender
            .try_send(packet(self.id, kind, id, offset, body).into());
    }

    fn video(&self, kind: u8, body: &[u8]) -> io::Result<()> {
        let bytes = body.len() as u64;
        self.video_queue.received.fetch_add(bytes, Relaxed);
        // Leave a slot for control traffic during a burst of video.
        if self.sender.capacity() <= 1 && !self.sender.is_closed() {
            self.video_queue.rejected.fetch_add(bytes, Relaxed);
            return Ok(());
        }
        match self.sender.try_reserve() {
            Ok(slot) => {
                slot.send(Queued {
                    message: packet(self.id, kind, 0, UDP[0], body),
                    video: Some(QueuedVideo { since: Instant::now(), bytes, stats: self.video_queue.clone() }),
                });
                Ok(())
            }
            Err(mpsc::error::TrySendError::Full(_)) => {
                self.video_queue.rejected.fetch_add(bytes, Relaxed);
                Ok(())
            }
            Err(mpsc::error::TrySendError::Closed(_)) => Err(io::ErrorKind::BrokenPipe.into()),
        }
    }

    async fn send(&self, kind: u8, id: u32, offset: i16, body: &[u8]) -> io::Result<()> {
        self.sender
            .send(packet(self.id, kind, id, offset, body).into())
            .await
            .map_err(|_| io::ErrorKind::BrokenPipe.into())
    }
}

struct Channel {
    input: mpsc::Sender<Option<Bytes>>,
    task: JoinHandle<()>,
}

impl Drop for Channel {
    fn drop(&mut self) {
        self.task.abort();
    }
}

type Channels = Arc<Mutex<Option<HashMap<u32, Channel>>>>;

pub(super) struct Relay {
    channels: Channels,
    sockets: Vec<JoinHandle<()>>,
    datagrams: HashMap<i16, mpsc::Sender<(u8, Bytes)>>,
    output: Output,
    host: Option<SocketAddr>,
}

impl Relay {
    pub(super) async fn viewer(port: u16, id: u32, sender: Sender) -> io::Result<Self> {
        Self::open(
            SocketAddr::new(LOOPBACK, port),
            false,
            false,
            Output { id, sender, video_queue: Default::default() },
        )
        .await
    }

    pub(super) async fn host(
        address: SocketAddr,
        id: u32,
        sender: Sender,
        batch_video: bool,
    ) -> io::Result<Self> {
        Self::open(address, true, batch_video, Output { id, sender, video_queue: Default::default() }).await
    }

    async fn open(
        address: SocketAddr,
        host: bool,
        batch_video: bool,
        output: Output,
    ) -> io::Result<Self> {
        let port = address.port();
        if port <= 5 || port > u16::MAX - 21 {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "invalid GameStream port",
            ));
        }
        let mut relay = Self {
            channels: Arc::new(Mutex::new(Some(HashMap::new()))),
            sockets: Vec::new(),
            datagrams: HashMap::new(),
            output,
            host: host.then_some(address),
        };
        if !host {
            let next_id = Arc::new(std::sync::atomic::AtomicU32::new(1));
            for offset in TCP {
                let listener = TcpListener::bind(endpoint(address, offset)).await?;
                let channels = relay.channels.clone();
                let output = relay.output.clone();
                let next_id = next_id.clone();
                relay.sockets.push(tokio::spawn(async move {
                    while let Ok((socket, _)) = listener.accept().await {
                        let id = next_id.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                        register(&channels, id, output.clone(), Some(offset), async move {
                            Ok(socket)
                        });
                    }
                }));
            }
        }
        for offset in UDP {
            let socket = if host && offset == UDP[0] {
                // A high-bitrate frame arrives in bursts even over loopback.
                hbb_common::udp::bind_udp(SocketAddr::new(address.ip(), 0), false, 2 * 1024 * 1024)?
            } else if host {
                UdpSocket::bind((address.ip(), 0)).await?
            } else {
                UdpSocket::bind(endpoint(address, offset)).await?
            };
            // A large video frame can arrive from the tunnel in one burst.
            // The loopback writer drains it concurrently with the next tunnel read.
            let capacity = if !host && offset == UDP[0] { 256 } else { 64 };
            let (send, receive) = mpsc::channel(capacity);
            relay.datagrams.insert(offset, send);
            relay.sockets.push(tokio::spawn(forward_udp(
                socket,
                host.then(|| endpoint(address, offset)),
                offset,
                receive,
                batch_video && offset == UDP[0],
                relay.output.clone(),
            )));
        }
        Ok(relay)
    }

    pub(super) fn video_queue_bytes(&self) -> VideoQueueBytes {
        let stats = &self.output.video_queue;
        VideoQueueBytes {
            received: stats.received.load(Relaxed),
            rejected: stats.rejected.load(Relaxed),
            expired: stats.expired.load(Relaxed),
        }
    }

    pub(super) fn receive(&self, bytes: &Bytes) {
        let Some(frame) = bytes
            .strip_prefix(&self.output.id.to_be_bytes())
            .and_then(Frame::decode)
        else {
            return;
        };
        if frame.kind == DATAGRAM || frame.kind == VIDEO_BATCH {
            if frame.kind == VIDEO_BATCH && self.host.is_some() {
                return;
            }
            if let Some(send) = self.datagrams.get(&frame.offset) {
                let video = self.host.is_none() && frame.offset == UDP[0];
                let len = frame.body.len() as u64;
                if video {
                    self.output.video_queue.received.fetch_add(len, Relaxed);
                }
                if let Ok(slot) = send.try_reserve() {
                    slot.send((frame.kind, bytes.slice_ref(frame.body)));
                } else if video {
                    self.output.video_queue.rejected.fetch_add(len, Relaxed);
                }
            }
            return;
        }
        if frame.kind == OPEN {
            if let Some(address) = self.host {
                let target = endpoint(address, frame.offset);
                if !register(
                    &self.channels,
                    frame.id,
                    self.output.clone(),
                    None,
                    TcpStream::connect(target),
                ) {
                    self.output.try_send(RESET, frame.id, 0, &[]);
                }
            }
            return;
        }
        let Ok(mut guard) = self.channels.lock() else {
            return;
        };
        let Some(channels) = guard.as_mut() else {
            return;
        };
        if frame.kind == RESET {
            channels.remove(&frame.id);
        } else if let Some(channel) = channels.get(&frame.id) {
            let input = (frame.kind == DATA).then(|| bytes.slice_ref(frame.body));
            if channel.input.try_send(input).is_err() {
                channels.remove(&frame.id);
                self.output.try_send(RESET, frame.id, 0, &[]);
            }
        }
    }
}

impl Drop for Relay {
    fn drop(&mut self) {
        for socket in &self.sockets {
            socket.abort();
        }
        if let Ok(mut channels) = self.channels.lock() {
            channels.take();
        }
    }
}

pub(super) fn endpoint(address: SocketAddr, offset: i16) -> SocketAddr {
    SocketAddr::new(
        address.ip(),
        (i32::from(address.port()) + i32::from(offset)) as u16,
    )
}

fn register(
    channels: &Channels,
    id: u32,
    output: Output,
    open: Option<i16>,
    connect: impl Future<Output = io::Result<TcpStream>> + Send + 'static,
) -> bool {
    let Ok(mut guard) = channels.lock() else {
        return false;
    };
    let Some(channels) = guard.as_mut() else {
        return false;
    };
    channels.retain(|_, channel| !channel.task.is_finished());
    if id == 0 || channels.len() >= MAX_CONNECTIONS || channels.contains_key(&id) {
        return false;
    }
    let (input, receive) = mpsc::channel(32);
    let task = tokio::spawn(async move {
        if forward_tcp(id, &output, open, connect, receive)
            .await
            .is_err()
        {
            let _ = output.send(RESET, id, 0, &[]).await;
        }
    });
    channels.insert(id, Channel { input, task });
    true
}

async fn forward_tcp(
    id: u32,
    output: &Output,
    open: Option<i16>,
    connect: impl Future<Output = io::Result<TcpStream>>,
    mut input: mpsc::Receiver<Option<Bytes>>,
) -> io::Result<()> {
    let socket = timeout(Duration::from_secs(5), connect).await??;
    socket.set_nodelay(true)?;
    let (mut reader, mut writer) = socket.into_split();
    let to_peer = async {
        if let Some(offset) = open {
            output.send(OPEN, id, offset, &[]).await?;
        }
        let mut buffer = vec![0; MAX_PACKET];
        loop {
            let len = reader.read(&mut buffer).await?;
            if len == 0 {
                return output.send(FIN, id, 0, &[]).await;
            }
            output.send(DATA, id, 0, &buffer[..len]).await?;
        }
    };
    let from_peer = async {
        while let Some(Some(data)) = input.recv().await {
            writer.write_all(&data).await?;
        }
        writer.shutdown().await
    };
    tokio::try_join!(to_peer, from_peer)?;
    Ok(())
}

async fn forward_udp(
    socket: UdpSocket,
    host_target: Option<SocketAddr>,
    offset: i16,
    mut input: mpsc::Receiver<(u8, Bytes)>,
    batch_video: bool,
    output: Output,
) {
    let mut buffer = vec![0; MAX_PACKET + 1];
    let mut local_client = None;
    let mut batch = Vec::new();
    loop {
        tokio::select! {
            received = socket.recv_from(&mut buffer) => {
                let (len, from) = match received {
                    Ok(packet) => packet,
                    // Audio pings can precede Sunshine binding its media sockets.
                    Err(error) if matches!(error.kind(),
                        io::ErrorKind::ConnectionRefused | io::ErrorKind::ConnectionReset) => continue,
                    Err(_) => break,
                };
                if len > MAX_PACKET || host_target.is_some_and(|target| target != from) {
                    continue;
                }
                if host_target.is_none() {
                    local_client = Some(from);
                }
                if batch_video {
                    batch.clear();
                    let mut size = len;
                    for index in 0..BATCH_LIMIT {
                        batch.extend_from_slice(&(size as u16).to_be_bytes());
                        batch.extend_from_slice(&buffer[..size]);
                        if index + 1 == BATCH_LIMIT { break; }
                        match socket.try_recv_from(&mut buffer) {
                            Ok((n, peer)) if n <= MAX_PACKET && Some(peer) == host_target => size = n,
                            _ => break,
                        }
                    }
                    if output.video(VIDEO_BATCH, &batch).is_err() { break; }
                } else if host_target.is_some() && offset == UDP[0] {
                    if output.video(DATAGRAM, &buffer[..len]).is_err() { break; }
                } else if output.send(DATAGRAM, 0, offset, &buffer[..len]).await.is_err() {
                    break;
                }
            }
            received = input.recv() => {
                let Some((kind, data)) = received else { break };
                let Some(address) = host_target.or(local_client) else { continue };
                if kind == VIDEO_BATCH {
                    let mut batch = data.as_ref();
                    while let Some((packet, rest)) = split_datagram(batch) {
                        let _ = socket.send_to(packet, address).await;
                        batch = rest;
                    }
                } else {
                    let _ = socket.send_to(&data, address).await;
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn queued_video_keeps_the_received_batch_storage_alive() {
        let (sender, _) = mpsc::channel(1);
        let (video, mut queued) = mpsc::channel(1);
        let relay = Relay {
            channels: Arc::new(Mutex::new(None)),
            sockets: Vec::new(),
            datagrams: HashMap::from([(UDP[0], video)]),
            output: Output { id: 1, sender, video_queue: Default::default() },
            host: None,
        };
        let batch = [0, 2, 1, 2, 0, 1, 3];
        let message = packet(1, VIDEO_BATCH, 0, UDP[0], &batch);
        let bytes = payload(&message).unwrap();
        let body = Frame::decode(&bytes[4..]).unwrap().body;
        relay.receive(bytes);
        let (kind, queued_body) = queued.try_recv().unwrap();
        assert_eq!(kind, VIDEO_BATCH);
        assert_eq!(queued_body.as_ptr(), body.as_ptr());
        drop(message);
        assert_eq!(&queued_body[..], &batch);
    }

    #[test]
    fn congestion_sheds_video_and_preserves_control() {
        let (sender, mut queue) = mpsc::channel(2);
        let output = Output { id: 1, sender, video_queue: Default::default() };
        output.video(DATAGRAM, b"first").unwrap();
        for _ in 0..256 {
            output.video(VIDEO_BATCH, &[0, 1, 42]).unwrap();
        }
        assert_eq!(output.video_queue.received.load(Relaxed), 5 + 256 * 3);
        assert_eq!(output.video_queue.rejected.load(Relaxed), 256 * 3);
        output.try_send(RESET, 3, 0, &[]);
        let mut video = queue.try_recv().unwrap();
        assert_eq!(
            Frame::decode(&payload(&video.message).unwrap()[4..])
                .unwrap()
                .body,
            b"first"
        );
        video.video.as_mut().unwrap().since = Instant::now() - VIDEO_QUEUE_BUDGET;
        assert!(video.into_live_message().is_none());
        let reset = queue.try_recv().unwrap().into_live_message().unwrap();
        assert_eq!(
            Frame::decode(&payload(&reset).unwrap()[4..]).unwrap().kind,
            RESET
        );
        output.video(VIDEO_BATCH, &[0, 1, 42]).unwrap();
        assert!(queue.try_recv().unwrap().into_live_message().is_some());
        assert_eq!(output.video_queue.rejected.load(Relaxed), 256 * 3);
        assert_eq!(output.video_queue.expired.load(Relaxed), 5);
        drop(queue);
        assert!(output.video(DATAGRAM, b"closed").is_err());
    }

    #[test]
    fn relay_frames_only_open_gamestream_ports_and_bound_packets() {
        let open = packet(1, OPEN, 1, 21, &[]);
        assert!(Frame::decode(payload(&open).unwrap().get(4..).unwrap()).is_some());
        let admin_port = packet(1, OPEN, 1, 1, &[]);
        assert!(Frame::decode(payload(&admin_port).unwrap().get(4..).unwrap()).is_none());
        let pairing_port = packet(1, OPEN, 1, 0, &[]);
        assert!(Frame::decode(payload(&pairing_port).unwrap().get(4..).unwrap()).is_none());
        let datagram = packet(1, DATAGRAM, 0, 9, b"media");
        assert_eq!(
            Frame::decode(&payload(&datagram).unwrap()[4..])
                .unwrap()
                .body,
            b"media"
        );
        assert!(valid_batch(&[0, 2, 1, 2, 0, 1, 3]));
        assert!(!valid_batch(&[0, 3, 1, 2]));
        assert!(!valid_batch(&[0; (BATCH_LIMIT + 1) * 2]));
        let too_large = packet(1, DATAGRAM, 0, 9, &vec![0; MAX_PACKET + 1]);
        assert!(Frame::decode(payload(&too_large).unwrap().get(4..).unwrap()).is_none());
    }

    #[tokio::test]
    async fn relay_forwards_tcp_half_close_and_udp_both_ways() {
        timeout(Duration::from_secs(5), async {
            let tcp = TcpListener::bind((std::net::Ipv6Addr::LOCALHOST, 0))
                .await
                .unwrap();
            let bound = tcp.local_addr().unwrap();
            let target = SocketAddr::new(bound.ip(), bound.port() + 5);
            let (viewer_tx, mut from_viewer) = mpsc::channel(128);
            let (host_tx, mut from_host) = mpsc::channel(128);
            let viewer = Relay::viewer(target.port(), 1, viewer_tx.clone())
                .await
                .unwrap();
            let host = Relay::host(target, 1, host_tx, true).await.unwrap();
            let pump = tokio::spawn(async move {
                loop {
                    tokio::select! {
                        Some(msg) = from_viewer.recv() => host.receive(payload(&msg.message).unwrap()),
                        Some(msg) = from_host.recv() => viewer.receive(payload(&msg.message).unwrap()),
                    }
                }
            });
            let server = tokio::spawn(async move {
                let (mut stream, _) = tcp.accept().await.unwrap();
                let mut request = Vec::new();
                stream.read_to_end(&mut request).await.unwrap();
                stream.write_all(&request).await.unwrap();
                stream.shutdown().await.unwrap();
            });

            let local = SocketAddr::new(LOOPBACK, target.port());
            let mut stream = TcpStream::connect(endpoint(local, TCP[0])).await.unwrap();
            stream.write_all(b"GameStream").await.unwrap();
            stream.shutdown().await.unwrap();
            let mut result = Vec::new();
            stream.read_to_end(&mut result).await.unwrap();
            assert_eq!(result, b"GameStream");
            let socket = UdpSocket::bind((LOOPBACK, 0)).await.unwrap();
            socket
                .send_to(b"early", endpoint(local, UDP[0]))
                .await
                .unwrap();
            tokio::time::sleep(Duration::from_millis(30)).await;

            let udp = UdpSocket::bind(endpoint(target, UDP[0])).await.unwrap();
            let stale = packet(2, DATAGRAM, 0, UDP[0], b"previous display");
            viewer_tx.send(stale.into()).await.unwrap();
            socket
                .send_to(b"video", endpoint(local, UDP[0]))
                .await
                .unwrap();
            let mut buf = [0; 32];
            let (size, sender) = udp.recv_from(&mut buf).await.unwrap();
            assert_eq!(&buf[..size], b"video");
            udp.send_to(&buf[..size], sender).await.unwrap();
            let (size, from) = socket.recv_from(&mut buf).await.unwrap();
            assert_eq!(from, endpoint(local, UDP[0]));
            assert_eq!(&buf[..size], b"video");
            server.await.unwrap();
            pump.abort();
        })
        .await
        .unwrap();
    }
}
