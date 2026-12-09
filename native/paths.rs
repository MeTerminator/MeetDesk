use std::{
    collections::{HashMap, HashSet},
    io,
    net::{IpAddr, SocketAddr, SocketAddrV4},
    pin::Pin,
    sync::{Arc, OnceLock},
    task::{Context as TaskContext, Poll},
    time::Duration,
};

use hbb_common::{
    anyhow::{bail, Context},
    config::Config,
    futures::future::select_ok,
    log,
    tcp::FramedStream,
    tokio::{
        self,
        io::{AsyncRead, AsyncWrite, ReadBuf},
        net::TcpStream,
        sync::{watch, Semaphore},
        time::{self, timeout},
    },
    uuid::Uuid,
    webrtc::WebRTCStream,
    ResultType, Stream,
};
use igd_next::{aio::tokio::search_gateway, PortMappingProtocol, SearchOptions};

use crate::{
    client::Client,
    meetdesk_protocol::{
        global_ipv6_candidate, lan_candidate, public_candidate, DirectHost, DirectRequest,
        IceAnswer, IceSignal, NativeHost, NativeViewer, Presence,
    },
    server::{create_tcp_connection, ConnectionMeta, ServerPtr},
};

static HOST: OnceLock<(Option<u16>, ServerPtr)> = OnceLock::new();
const LAN_TIMEOUT: Duration = Duration::from_millis(1150);
const P2P_TIMEOUT: Duration = Duration::from_secs(15);
const MAPPING_LEASE: u32 = 120;
const ICE_TIMEOUT_MS: u64 = 10_000;
const ICE_GATHER_WAIT: Duration = Duration::from_millis(850);
static ICE_ANSWERS: OnceLock<Arc<Semaphore>> = OnceLock::new();

pub(crate) async fn listen(server: ServerPtr) -> ResultType<()> {
    let listener = hbb_common::tcp::listen_any(0).await;
    let port = listener
        .as_ref()
        .ok()
        .and_then(|listener| listener.local_addr().ok())
        .map(|addr| addr.port());
    HOST.set((port, server.clone()))
        .map_err(|_| hbb_common::anyhow::anyhow!("MeetDesk direct listener already started"))?;
    let listener = listener?;
    loop {
        let (socket, _) = listener.accept().await?;
        if crate::meetdesk_session::sharing_live() {
            tokio::spawn(serve(socket, server.clone()));
        }
    }
}

async fn serve(socket: TcpStream, server: ServerPtr) {
    let result = async {
        let address = socket.peer_addr()?;
        socket.set_nodelay(true)?;
        let local = socket.local_addr()?;
        create_tcp_connection(
            server,
            Stream::from(socket, local),
            address,
            true,
            ConnectionMeta::default(),
        )
        .await
    }
    .await;
    if let Err(error) = result {
        log::trace!("MeetDesk direct connection ended: {error}");
    }
}

#[derive(Default)]
pub(crate) struct HostPaths {
    lan_addresses: Option<watch::Receiver<Vec<SocketAddr>>>,
    mapping: Option<Mapping>,
    reversed: HashSet<(String, SocketAddr)>,
    answered: HashMap<(String, String), time::Instant>,
}

impl HostPaths {
    pub(crate) fn update_ice(
        &mut self,
        client: &reqwest::Client,
        settings: &NativeHost,
        presence: Option<&Presence>,
    ) {
        if !settings.profile.network.enable_webrtc || settings.profile.network.force_relay {
            return;
        }
        self.answered
            .retain(|_, started| started.elapsed() < Duration::from_secs(15));
        let Some((_, server)) = HOST.get() else {
            return;
        };
        let Some(presence) = presence.filter(|p| p.sharing) else {
            return;
        };
        let slots = ICE_ANSWERS.get_or_init(|| Arc::new(Semaphore::new(8)));
        for (id, offer) in &presence.ice_offers {
            let attempt = (id.clone(), offer.attempt.clone());
            if self.answered.contains_key(&attempt) || !crate::meetdesk_session::grant_live(id) {
                continue;
            }
            let Ok(slot) = slots.clone().try_acquire_owned() else {
                break;
            };
            self.answered.insert(attempt, time::Instant::now());
            let client = client.clone();
            let token = settings.token.clone();
            let url = ice_url(&settings.server, id);
            let server = server.clone();
            let offer = offer.clone();
            let id = id.clone();
            let ipv6 = settings.profile.network.enable_ipv6;
            tokio::spawn(async move {
                let connected = timeout(Duration::from_millis(ICE_TIMEOUT_MS), async {
                    let (stream, address) = answer_ice(client, &url, &token, offer, ipv6).await?;
                    if !crate::meetdesk_session::grant_live(&id) {
                        bail!("MeetDesk session grant expired during ICE");
                    }
                    Ok::<_, hbb_common::anyhow::Error>((stream, address))
                })
                .await;
                drop(slot);
                match connected {
                    Ok(Ok((stream, address))) => {
                        if let Err(error) = create_tcp_connection(
                            server,
                            stream,
                            address,
                            true,
                            ConnectionMeta::default(),
                        )
                        .await
                        {
                            log::debug!("MeetDesk ICE connection ended: {error}");
                        }
                    }
                    Ok(Err(error)) => log::debug!("MeetDesk ICE answer failed: {error}"),
                    Err(_) => log::debug!("MeetDesk ICE answer timed out"),
                }
            });
        }
    }

    pub(crate) fn offer(&mut self, enable_ipv6: bool) -> Option<DirectHost> {
        let (port, _) = HOST.get()?;
        let (_, key) = Config::get_key_pair();
        let lan = match *port {
            Some(port) => self.lan_addresses.get_or_insert_with(|| {
                let (tx, rx) = watch::channel(Vec::new());
                // Interface discovery can take several seconds on Windows. Keep it off
                // the authorization heartbeat, including the very first discovery.
                tokio::spawn(async move {
                    loop {
                        match tokio::task::spawn_blocking(move || host_lan_addresses(port, enable_ipv6)).await {
                            Ok(addresses) => {
                                if tx.send(addresses).is_err() { break; }
                            }
                            Err(error) => log::warn!("MeetDesk interface discovery failed: {error}"),
                        }
                        tokio::select! {
                            _ = tx.closed() => break,
                            _ = time::sleep(Duration::from_secs(5)) => {}
                        }
                    }
                });
                rx
            }).borrow().clone(),
            None => Vec::new(),
        };
        Some(DirectHost {
            key: crate::encode64(key),
            lan,
            mapped: self.mapping.as_ref().and_then(Mapping::address),
        })
    }

    pub(crate) fn update(&mut self, presence: Option<&Presence>, enable_ipv6: bool) {
        let Some((port, server)) = HOST.get() else {
            return;
        };
        let requests = presence
            .filter(|presence| presence.sharing)
            .map(|presence| presence.direct_requests.as_slice())
            .unwrap_or_default();
        if requests.is_empty() {
            self.mapping = None;
            self.reversed.clear();
            return;
        }
        if let Some(port) = port {
            self.mapping.get_or_insert_with(|| Mapping::start(*port));
        }
        self.reversed.retain(|(id, addr)| {
            requests.iter().any(|(active, req)| {
                active == id && (req.ipv6 == Some(*addr) || req.mapped == Some(*addr))
            })
        });
        for (id, request) in requests {
            if !crate::meetdesk_session::grant_live(id) {
                continue;
            }
            for endpoint in request
                .ipv6
                .filter(|addr| enable_ipv6 && global_ipv6_candidate(*addr))
                .into_iter()
                .chain(request.mapped.filter(|addr| public_candidate(*addr)))
            {
                if !self.reversed.insert((id.clone(), endpoint)) {
                    continue;
                }
                let server = server.clone();
                let id = id.clone();
                tokio::spawn(async move {
                    // The viewer's mapping or IPv6 route can settle after its first pulse.
                    for delay_ms in [0, 350, 900] {
                        time::sleep(Duration::from_millis(delay_ms)).await;
                        if !crate::meetdesk_session::grant_live(&id) {
                            return;
                        }
                        if let Ok(Ok(socket)) =
                            timeout(Duration::from_secs(2), connect_peer(endpoint)).await
                        {
                            if crate::meetdesk_session::grant_live(&id) {
                                serve(socket, server).await;
                            }
                            return;
                        }
                    }
                });
            }
        }
    }
}

fn ice_url(server: &str, grant: &str) -> String {
    format!("{server}/v1/sessions/{grant}/ice")
}

async fn gathered_ice(stream: &WebRTCStream) -> ResultType<String> {
    match timeout(ICE_GATHER_WAIT, stream.get_local_endpoint()).await {
        Ok(endpoint) => endpoint,
        Err(_) => stream.local_endpoint_with_candidates().await,
    }
}

async fn connected_ice(stream: &mut WebRTCStream) -> ResultType<SocketAddr> {
    stream.wait_connected(ICE_TIMEOUT_MS).await?;
    if stream.is_relayed().await != Some(false) {
        bail!("ICE did not select a direct pair");
    }
    stream
        .selected_remote_addr()
        .await
        .context("ICE selected no peer address")
}

async fn answer_ice(
    client: reqwest::Client,
    url: &str,
    token: &str,
    offer: IceSignal,
    ipv6: bool,
) -> ResultType<(Stream, SocketAddr)> {
    let mut stream =
        Stream::WebRTC(WebRTCStream::new_direct(&offer.endpoint, ipv6, ICE_TIMEOUT_MS).await?);
    let Stream::WebRTC(ice) = &mut stream else {
        unreachable!()
    };
    let (_, key) = Config::get_key_pair();
    let answer = IceAnswer {
        signal: IceSignal {
            attempt: offer.attempt,
            endpoint: gathered_ice(ice).await?,
        },
        key: crate::encode64(key),
    };
    client
        .post(url)
        .bearer_auth(token)
        .json(&answer)
        .send()
        .await?
        .error_for_status()?;
    let address = connected_ice(ice).await?;
    Ok((stream, address))
}

pub(crate) async fn ice(
    viewer: &NativeViewer,
) -> ResultType<(Stream, Option<Vec<u8>>, &'static str)> {
    let network = &viewer.profile.network;
    if !network.enable_webrtc || network.force_relay {
        bail!("MeetDesk ICE is disabled");
    }
    let account = viewer
        .account
        .as_ref()
        .context("MeetDesk account unavailable")?;
    let client = crate::meetdesk_session::account_client(&viewer.profile, &account.server)?;
    let url = ice_url(&account.server, &viewer.grant.id);
    let mut stream =
        Stream::WebRTC(WebRTCStream::new_direct("", network.enable_ipv6, ICE_TIMEOUT_MS).await?);
    let Stream::WebRTC(ice) = &mut stream else {
        unreachable!()
    };
    let offer = IceSignal {
        attempt: Uuid::new_v4().simple().to_string(),
        endpoint: gathered_ice(ice).await?,
    };
    client
        .put(&url)
        .bearer_auth(&account.token)
        .json(&offer)
        .send()
        .await?
        .error_for_status()?;
    let answer = timeout(Duration::from_millis(ICE_TIMEOUT_MS), async {
        loop {
            let answer: Option<IceAnswer> = client
                .get(&url)
                .bearer_auth(&account.token)
                .send()
                .await?
                .error_for_status()?
                .json()
                .await?;
            if let Some(answer) = answer.filter(|answer| answer.signal.attempt == offer.attempt) {
                return Ok::<_, hbb_common::anyhow::Error>(answer);
            }
            time::sleep(Duration::from_millis(250)).await;
        }
    })
    .await??;
    ice.set_remote_endpoint(&answer.signal.endpoint).await?;
    let address = connected_ice(ice).await?;
    let pk =
        Client::secure_direct_connection(&viewer.grant.target, &answer.key, &mut stream).await?;
    let transport = if address.is_ipv6() {
        "P2P/ICE IPv6"
    } else {
        "P2P/ICE IPv4"
    };
    Ok((stream, pk, transport))
}

fn host_lan_addresses(port: u16, enable_ipv6: bool) -> Vec<SocketAddr> {
    let mut lan: Vec<_> = local_networks()
        .map(|(ip, _)| SocketAddr::new(ip, port))
        .filter(|addr| lan_candidate(*addr) && (enable_ipv6 || addr.is_ipv4()))
        .collect();
    lan.sort_unstable();
    lan.dedup();
    if enable_ipv6 && lan.len() > 16 {
        // Reserve space for each family on machines with many virtual interfaces.
        let mut preferred: Vec<_> = lan.iter().copied()
            .filter(|addr| global_ipv6_candidate(*addr)).take(8).collect();
        lan.retain(|addr| !preferred.contains(addr));
        preferred.extend(lan.into_iter().take(16 - preferred.len()));
        lan = preferred;
    }
    lan.truncate(16);
    lan
}

fn local_networks() -> impl Iterator<Item = (IpAddr, u8)> {
    default_net::get_interfaces()
        .into_iter()
        .flat_map(|interface| {
            interface
                .ipv4
                .into_iter()
                .map(|net| (net.addr.into(), net.prefix_len))
                .chain(
                    interface
                        .ipv6
                        .into_iter()
                        .map(|net| (net.addr.into(), net.prefix_len)),
                )
        })
}

fn local_global_ipv6(port: u16) -> Option<SocketAddr> {
    local_networks()
        .map(|(ip, _)| SocketAddr::new(ip, port))
        .find(|addr| global_ipv6_candidate(*addr))
}

async fn connect_peer(address: SocketAddr) -> io::Result<TcpStream> {
    #[cfg(windows)]
    if global_ipv6_candidate(address) {
        // Try one global source per interface within the same time budget. The
        // first adapter can be a disconnected tunnel even with usable Ethernet.
        let mut seen = HashSet::new();
        let attempts: Vec<_> = default_net::get_interfaces()
            .into_iter()
            .filter_map(|interface| {
                interface
                    .ipv6
                    .into_iter()
                    .map(|net| IpAddr::V6(net.addr))
                    .find(|ip| global_ipv6_candidate(SocketAddr::new(*ip, address.port())))
            })
            .filter(|ip| seen.insert(*ip))
            .take(8)
            .map(|ip| {
                Box::pin(async move {
                    let socket = tokio::net::TcpSocket::new_v6()?;
                    socket.bind(SocketAddr::new(ip, 0))?;
                    socket.connect(address).await
                })
            })
            .collect();
        if !attempts.is_empty() {
            if let Ok(Ok((stream, _))) =
                timeout(Duration::from_millis(500), select_ok(attempts)).await
            {
                return Ok(stream);
            }
        }
    }
    #[cfg(target_os = "macos")]
    {
        let socket = if address.is_ipv4() { tokio::net::TcpSocket::new_v4()? } else { tokio::net::TcpSocket::new_v6()? };
        hbb_common::tcp::bind_lan_interface(&socket, address.ip())?;
        return socket.connect(address).await;
    }
    #[cfg(not(target_os = "macos"))]
    TcpStream::connect(address).await
}

fn same_subnet(address: SocketAddr, networks: &[(IpAddr, u8)]) -> bool {
    lan_candidate(address)
        && networks
            .iter()
            .any(|&(local, prefix)| match (address.ip(), local) {
                (IpAddr::V4(peer), IpAddr::V4(local)) if (1..=32).contains(&prefix) => {
                    (u32::from(peer) ^ u32::from(local)) >> (32 - prefix) == 0
                }
                (IpAddr::V6(peer), IpAddr::V6(local)) if (1..=128).contains(&prefix) => {
                    (u128::from(peer) ^ u128::from(local)) >> (128 - prefix) == 0
                }
                _ => false,
            })
}

struct Exchange<'a> {
    client: reqwest::Client,
    viewer: &'a NativeViewer,
    url: String,
}

impl<'a> Exchange<'a> {
    fn new(viewer: &'a NativeViewer) -> Option<Self> {
        let account = viewer.account.as_ref()?;
        Some(Self {
            client: crate::meetdesk_session::account_client(&viewer.profile, &viewer.account.as_ref()?.server).ok()?,
            viewer,
            url: format!("{}/v1/sessions/{}/direct", account.server, viewer.grant.id),
        })
    }

    async fn offer(&self, update: Option<DirectRequest>) -> ResultType<Option<DirectHost>> {
        let account = self
            .viewer
            .account
            .as_ref()
            .context("MeetDesk account unavailable")?;
        let request = match update {
            Some(update) => self.client.put(&self.url).json(&update),
            None => self.client.get(&self.url),
        };
        Ok(request
            .bearer_auth(&account.token)
            .send()
            .await?
            .error_for_status()?
            .json()
            .await?)
    }

    async fn authenticate(
        &self,
        socket: TcpStream,
        offer: &DirectHost,
        mapping: Option<Arc<Mapping>>,
    ) -> ResultType<(Stream, Option<Vec<u8>>)> {
        let local = socket.local_addr()?;
        socket.set_nodelay(true)?;
        let mut stream = match mapping {
            Some(mapping) => Stream::Tcp(FramedStream::from(
                MappedSocket {
                    socket,
                    _mapping: mapping,
                },
                local,
            )),
            None => Stream::from(socket, local),
        };
        let pk =
            Client::secure_direct_connection(&self.viewer.grant.target, &offer.key, &mut stream)
                .await?;
        Ok((stream, pk))
    }

    async fn dial(
        &self,
        address: SocketAddr,
        offer: &DirectHost,
    ) -> ResultType<(Stream, Option<Vec<u8>>)> {
        self.authenticate(connect_peer(address).await?, offer, None)
            .await
    }
}

pub(crate) async fn advertised(
    viewer: &NativeViewer,
) -> Option<(Stream, Option<Vec<u8>>, &'static str)> {
    let exchange = Exchange::new(viewer)?;
    let offer = timeout(LAN_TIMEOUT, exchange.offer(None))
        .await
        .ok()?
        .ok()??;
    let networks = local_networks().collect::<Vec<_>>();
    let candidates = offer.lan.iter().copied().filter_map(|address| {
        if address.is_ipv6() && !viewer.profile.network.enable_ipv6 {
            return None;
        }
        let transport = if same_subnet(address, &networks) {
            "LAN"
        } else if viewer.profile.network.enable_ipv6 && global_ipv6_candidate(address) {
            "P2P/IPv6"
        } else if viewer.profile.network.enable_tcp.unwrap_or(true) && public_candidate(address) {
            "P2P/TCP"
        } else {
            return None;
        };
        Some((address, transport))
    });
    let attempts = candidates
        .map(|(address, transport)| {
            let dial = exchange.dial(address, &offer);
            Box::pin(async move { dial.await.map(|(stream, pk)| (stream, pk, transport)) })
        })
        .collect::<Vec<_>>();
    if attempts.is_empty() {
        return None;
    }
    let (connection, _) = timeout(Duration::from_secs(5), select_ok(attempts))
        .await
        .ok()?
        .ok()?;
    Some(connection)
}

pub(crate) async fn mapped(
    viewer: &NativeViewer,
) -> Option<(Stream, Option<Vec<u8>>, &'static str)> {
    let exchange = Exchange::new(viewer)?;
    let offer = timeout(LAN_TIMEOUT, exchange.offer(None))
        .await
        .ok()?
        .ok()??;
    let listener = hbb_common::tcp::listen_any(0).await.ok();
    let ipv6 = listener
        .as_ref()
        .and_then(|listener| listener.local_addr().ok())
        .filter(|addr| viewer.profile.network.enable_ipv6 && addr.is_ipv6())
        .and_then(|addr| local_global_ipv6(addr.port()));
    let mapping = listener
        .as_ref()
        .and_then(|listener| listener.local_addr().ok())
        .map(|addr| Arc::new(Mapping::start(addr.port())));
    timeout(P2P_TIMEOUT, async {
        tokio::select! {
            result = async {
                loop {
                    let local = mapping.as_deref().and_then(Mapping::address);
                    let request = DirectRequest { p2p: true, ipv6, mapped: local };
                    if let Some(offer) = exchange.offer(Some(request)).await? {
                        if let Some(endpoint) = offer.mapped.filter(|addr| public_candidate(*addr)) {
                            if let Ok(Ok((stream, pk))) =
                                timeout(Duration::from_secs(3), exchange.dial(endpoint, &offer)).await
                            {
                                return Ok::<_, hbb_common::anyhow::Error>((stream, pk, "P2P/UPnP"));
                            }
                        }
                    }
                    time::sleep(Duration::from_millis(350)).await;
                }
            } => result,
            result = async {
                loop {
                    let Some(listener) = listener.as_ref() else {
                        return std::future::pending().await;
                    };
                    let (socket, peer) = listener.accept().await?;
                    let v6 = matches!(peer.ip(), IpAddr::V6(ip) if ip.to_ipv4_mapped().is_none());
                    if v6 && ipv6.is_none() { continue; }
                    if let Ok(Ok((stream, pk))) =
                        timeout(LAN_TIMEOUT, exchange.authenticate(socket, &offer, if v6 { None } else { mapping.clone() })).await
                    {
                        return Ok((stream, pk, if v6 { "P2P/IPv6" } else { "P2P/UPnP" }));
                    }
                }
            } => result,
        }
    }).await.ok()?.ok()
}

struct MappedSocket {
    socket: TcpStream,
    _mapping: Arc<Mapping>,
}

impl AsyncRead for MappedSocket {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut TaskContext<'_>,
        buffer: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        Pin::new(&mut self.socket).poll_read(cx, buffer)
    }
}

impl AsyncWrite for MappedSocket {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut TaskContext<'_>,
        buffer: &[u8],
    ) -> Poll<io::Result<usize>> {
        Pin::new(&mut self.socket).poll_write(cx, buffer)
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut TaskContext<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.socket).poll_flush(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut TaskContext<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.socket).poll_shutdown(cx)
    }
}

struct Mapping {
    address: watch::Receiver<Option<SocketAddr>>,
}

impl Mapping {
    fn start(port: u16) -> Self {
        let (tx, address) = watch::channel(None);
        tokio::spawn(async move {
            loop {
                if let Err(error) = maintain_mapping(port, &tx).await {
                    log::debug!("MeetDesk UPnP unavailable: {error}");
                }
                tokio::select! {
                    _ = tx.closed() => break,
                    _ = time::sleep(Duration::from_secs(5)) => {}
                }
            }
        });
        Self { address }
    }

    fn address(&self) -> Option<SocketAddr> {
        *self.address.borrow()
    }
}

async fn maintain_mapping(
    port: u16,
    address: &watch::Sender<Option<SocketAddr>>,
) -> ResultType<()> {
    const TCP: PortMappingProtocol = PortMappingProtocol::TCP;
    const DESCRIPTION: &str = "MeetDesk";
    let (gateway, local, external) = timeout(Duration::from_secs(5), async {
        let interface =
            default_net::get_default_interface().map_err(hbb_common::anyhow::Error::msg)?;
        let ip = interface
            .ipv4
            .first()
            .context("no local IPv4 address")?
            .addr;
        let local = SocketAddrV4::new(ip, port).into();
        let mut options = SearchOptions::default();
        options.bind_addr = SocketAddrV4::new(ip, 0).into();
        let gateway = search_gateway(options).await?;
        let external = gateway
            .get_any_address(TCP, local, MAPPING_LEASE, DESCRIPTION)
            .await?;
        Ok::<_, hbb_common::anyhow::Error>((gateway, local, external))
    })
    .await??;

    if public_candidate(external) {
        let _ = address.send(Some(external));
        let refresh = Duration::from_secs(u64::from(MAPPING_LEASE / 3));
        loop {
            tokio::select! {
                _ = address.closed() => break,
                _ = time::sleep(refresh) => {
                    if !matches!(timeout(Duration::from_secs(2),
                        gateway.add_port(TCP, external.port(), local, MAPPING_LEASE, DESCRIPTION)
                    ).await, Ok(Ok(()))) {
                        let _ = address.send(None);
                        break;
                    }
                }
            }
        }
    }
    let _ = timeout(
        Duration::from_secs(2),
        gateway.remove_port(TCP, external.port()),
    )
    .await;
    if !public_candidate(external) {
        bail!("gateway has no reachable public IPv4 address");
    }
    Ok(())
}
