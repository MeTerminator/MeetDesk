use std::{
    collections::HashMap,
    future::Future,
    io,
    net::{IpAddr, Ipv4Addr, SocketAddr},
    sync::{Arc, Mutex},
    time::Duration,
};

use base::message_proto::{message, misc, Message, Misc};
use hbb_common::tokio::{
    self,
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream, UdpSocket},
    sync::mpsc,
    task::JoinHandle,
    time::timeout,
};

const TCP: [i16; 3] = [-5, 0, 21];
const UDP: [i16; 3] = [9, 10, 11];
const LOOPBACK: IpAddr = IpAddr::V4(Ipv4Addr::LOCALHOST);
const MAX_PACKET: usize = 16 * 1024;
const MAX_CONNECTIONS: usize = 16;
const OPEN: u8 = 0;
const DATA: u8 = 1;
const FIN: u8 = 2;
const RESET: u8 = 3;
const DATAGRAM: u8 = 4;

pub(super) type Sender = mpsc::Sender<Message>;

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

fn packet(kind: u8, id: u32, offset: i16, body: &[u8]) -> Message {
    let mut bytes = Vec::with_capacity(7 + body.len());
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

pub(super) fn payload(msg: &Message) -> Option<&[u8]> {
    if let Some(message::Union::Misc(misc)) = &msg.union {
        if let Some(misc::Union::MeetdeskMoonlightRelay(bytes)) = &misc.union {
            return Some(bytes.as_ref());
        }
    }
    None
}

struct Channel {
    input: mpsc::Sender<Option<Vec<u8>>>,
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
    datagrams: HashMap<i16, mpsc::Sender<Vec<u8>>>,
    output: Sender,
    host: Option<SocketAddr>,
}

impl Relay {
    pub(super) async fn viewer(port: u16, output: Sender) -> io::Result<Self> {
        Self::open(SocketAddr::new(LOOPBACK, port), false, output).await
    }

    pub(super) async fn host(address: SocketAddr, output: Sender) -> io::Result<Self> {
        Self::open(address, true, output).await
    }

    async fn open(address: SocketAddr, host: bool, output: Sender) -> io::Result<Self> {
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
            let socket = if host {
                let bind_ip = if address.is_ipv4() {
                    IpAddr::V4(Ipv4Addr::UNSPECIFIED)
                } else {
                    IpAddr::V6(std::net::Ipv6Addr::UNSPECIFIED)
                };
                let socket = UdpSocket::bind((bind_ip, 0)).await?;
                socket.connect(endpoint(address, offset)).await?;
                socket
            } else {
                UdpSocket::bind(endpoint(address, offset)).await?
            };
            let (send, receive) = mpsc::channel(64);
            relay.datagrams.insert(offset, send);
            relay.sockets.push(tokio::spawn(forward_udp(
                socket,
                host,
                offset,
                receive,
                relay.output.clone(),
            )));
        }
        Ok(relay)
    }

    pub(super) fn receive(&self, bytes: &[u8]) {
        let Some(frame) = Frame::decode(bytes) else {
            return;
        };
        if frame.kind == DATAGRAM {
            if let Some(send) = self.datagrams.get(&frame.offset) {
                let _ = send.try_send(frame.body.to_vec());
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
                    let _ = self.output.try_send(packet(RESET, frame.id, 0, &[]));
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
            let input = (frame.kind == DATA).then(|| frame.body.to_vec());
            if channel.input.try_send(input).is_err() {
                channels.remove(&frame.id);
                let _ = self.output.try_send(packet(RESET, frame.id, 0, &[]));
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

fn endpoint(address: SocketAddr, offset: i16) -> SocketAddr {
    SocketAddr::new(
        address.ip(),
        (i32::from(address.port()) + i32::from(offset)) as u16,
    )
}

fn register(
    channels: &Channels,
    id: u32,
    output: Sender,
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
            let _ = output.send(packet(RESET, id, 0, &[])).await;
        }
    });
    channels.insert(id, Channel { input, task });
    true
}

async fn forward_tcp(
    id: u32,
    output: &Sender,
    open: Option<i16>,
    connect: impl Future<Output = io::Result<TcpStream>>,
    mut input: mpsc::Receiver<Option<Vec<u8>>>,
) -> io::Result<()> {
    let socket = timeout(Duration::from_secs(5), connect).await??;
    socket.set_nodelay(true)?;
    let (mut reader, mut writer) = socket.into_split();
    let to_peer = async {
        if let Some(offset) = open {
            send(output, packet(OPEN, id, offset, &[])).await?;
        }
        let mut buffer = vec![0; MAX_PACKET];
        loop {
            let len = reader.read(&mut buffer).await?;
            if len == 0 {
                return send(output, packet(FIN, id, 0, &[])).await;
            }
            send(output, packet(DATA, id, 0, &buffer[..len])).await?;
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

async fn send(output: &Sender, msg: Message) -> io::Result<()> {
    output
        .send(msg)
        .await
        .map_err(|_| io::ErrorKind::BrokenPipe.into())
}

async fn forward_udp(
    socket: UdpSocket,
    host: bool,
    offset: i16,
    mut input: mpsc::Receiver<Vec<u8>>,
    output: Sender,
) {
    let mut buffer = vec![0; MAX_PACKET + 1];
    let mut local_client = None;
    loop {
        tokio::select! {
            received = async {
                if host {
                    socket.recv(&mut buffer).await.map(|len| (len, None))
                } else {
                    socket.recv_from(&mut buffer).await.map(|(len, from)| (len, Some(from)))
                }
            } => {
                let Ok((len, from)) = received else { break };
                if len > MAX_PACKET { continue; }
                if from.is_some() { local_client = from; }
                let _ = output.try_send(packet(DATAGRAM, 0, offset, &buffer[..len]));
            }
            received = input.recv() => {
                let Some(data) = received else { break };
                if host {
                    let _ = socket.send(&data).await;
                } else if let Some(address) = local_client {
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
    fn relay_frames_only_open_gamestream_ports_and_bound_packets() {
        let open = packet(OPEN, 1, 21, &[]);
        assert!(Frame::decode(payload(&open).unwrap()).is_some());
        let admin_port = packet(OPEN, 1, 1, &[]);
        assert!(Frame::decode(payload(&admin_port).unwrap()).is_none());
        let datagram = packet(DATAGRAM, 0, 9, b"media");
        assert_eq!(
            Frame::decode(payload(&datagram).unwrap()).unwrap().body,
            b"media"
        );
        let too_large = packet(DATAGRAM, 0, 9, &vec![0; MAX_PACKET + 1]);
        assert!(Frame::decode(payload(&too_large).unwrap()).is_none());
    }

    #[tokio::test]
    async fn relay_forwards_tcp_half_close_and_udp_both_ways() {
        timeout(Duration::from_secs(5), async {
            let tcp = TcpListener::bind((std::net::Ipv6Addr::LOCALHOST, 0))
                .await
                .unwrap();
            let target = tcp.local_addr().unwrap();
            let udp = UdpSocket::bind(endpoint(target, UDP[0])).await.unwrap();
            let (viewer_tx, mut from_viewer) = mpsc::channel(128);
            let (host_tx, mut from_host) = mpsc::channel(128);
            let viewer = Relay::viewer(target.port(), viewer_tx).await.unwrap();
            let host = Relay::host(target, host_tx).await.unwrap();
            let pump = tokio::spawn(async move {
                loop {
                    tokio::select! {
                        Some(msg) = from_viewer.recv() => host.receive(payload(&msg).unwrap()),
                        Some(msg) = from_host.recv() => viewer.receive(payload(&msg).unwrap()),
                    }
                }
            });
            let server = tokio::spawn(async move {
                let (mut stream, _) = tcp.accept().await.unwrap();
                let mut request = Vec::new();
                stream.read_to_end(&mut request).await.unwrap();
                stream.write_all(&request).await.unwrap();
                stream.shutdown().await.unwrap();
                let mut buf = [0; 32];
                let (size, sender) = udp.recv_from(&mut buf).await.unwrap();
                udp.send_to(&buf[..size], sender).await.unwrap();
            });

            let local = SocketAddr::new(LOOPBACK, target.port());
            let mut stream = TcpStream::connect(local).await.unwrap();
            stream.write_all(b"GameStream").await.unwrap();
            stream.shutdown().await.unwrap();
            let mut result = Vec::new();
            stream.read_to_end(&mut result).await.unwrap();
            assert_eq!(result, b"GameStream");
            let socket = UdpSocket::bind((LOOPBACK, 0)).await.unwrap();
            socket
                .send_to(b"video", endpoint(local, UDP[0]))
                .await
                .unwrap();
            let mut buf = [0; 32];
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
