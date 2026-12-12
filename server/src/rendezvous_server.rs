use crate::common::*;
use crate::peer::*;
use hbb_common::{
    allow_err, bail,
    bytes::{Bytes, BytesMut},
    bytes_codec::BytesCodec,
    config,
    futures::future::join_all,
    futures_util::{
        sink::SinkExt,
        stream::{SplitSink, StreamExt},
    },
    log,
    protobuf::{Message as _, MessageField},
    rendezvous_proto::{
        register_pk_response::Result::{SERVER_ERROR, TOO_FREQUENT, UUID_MISMATCH},
        *,
    },
    tcp::{listen_any, FramedStream},
    timeout,
    tokio::{
        self,
        io::{AsyncReadExt, AsyncWriteExt},
        net::{TcpListener, TcpStream, UdpSocket},
        sync::{mpsc, Mutex},
        time::{interval, Duration, MissedTickBehavior},
    },
    tokio_util::codec::Framed,
    try_into_v4,
    udp::FramedSocket,
    AddrMangle, ResultType,
};
use ipnetwork::Ipv4Network;
use once_cell::sync::{Lazy, OnceCell};
use sodiumoxide::crypto::sign;
use std::{
    collections::{HashMap, VecDeque},
    net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr},
    path::Path,
    sync::{
        atomic::{AtomicBool, AtomicUsize, Ordering},
        Arc,
    },
    time::Instant,
};

#[derive(Clone, Debug)]
enum Data {
    Msg(Box<RendezvousMessage>, SocketAddr),
    RelayServers0(String),
    RelayServers(RelayServers),
}

const REG_TIMEOUT: i64 = 30_000;
type TcpStreamSink = SplitSink<Framed<TcpStream, BytesCodec>, Bytes>;
type WsSink = SplitSink<tokio_tungstenite::WebSocketStream<TcpStream>, tungstenite::Message>;
enum Sink {
    TcpStream(TcpStreamSink),
    Ws(WsSink),
}
type Sender = mpsc::UnboundedSender<Data>;
type Receiver = mpsc::UnboundedReceiver<Data>;
static ROTATION_RELAY_SERVER: AtomicUsize = AtomicUsize::new(0);
type RelayServers = Vec<String>;
const CHECK_RELAY_TIMEOUT: u64 = 3_000;
static ALWAYS_USE_RELAY: AtomicBool = AtomicBool::new(false);

// Pre-serialized constant UDP response frames (zero protobuf encoding / allocation on hot path).
static REG_PEER_RESP_FALSE: OnceCell<Bytes> = OnceCell::new();
static REG_PEER_RESP_TRUE: OnceCell<Bytes> = OnceCell::new();
static REG_PK_RESP_OK: OnceCell<Bytes> = OnceCell::new();
static REG_PK_RESP_UUID_MISMATCH: OnceCell<Bytes> = OnceCell::new();
static REG_PK_RESP_TOO_FREQUENT: OnceCell<Bytes> = OnceCell::new();
static REG_PK_RESP_SERVER_ERROR: OnceCell<Bytes> = OnceCell::new();

#[inline]
fn preencoded_reg_peer_resp(request_pk: bool) -> &'static [u8] {
    let cell = if request_pk {
        &REG_PEER_RESP_TRUE
    } else {
        &REG_PEER_RESP_FALSE
    };
    cell.get_or_init(|| {
        let mut msg = RendezvousMessage::new();
        msg.set_register_peer_response(RegisterPeerResponse {
            request_pk,
            ..Default::default()
        });
        Bytes::from(msg.write_to_bytes().unwrap_or_default())
    })
}

#[inline]
fn preencoded_reg_pk_resp(res: register_pk_response::Result) -> Option<&'static [u8]> {
    let cell = match res {
        register_pk_response::Result::OK => &REG_PK_RESP_OK,
        UUID_MISMATCH => &REG_PK_RESP_UUID_MISMATCH,
        TOO_FREQUENT => &REG_PK_RESP_TOO_FREQUENT,
        SERVER_ERROR => &REG_PK_RESP_SERVER_ERROR,
        _ => return None,
    };
    Some(cell.get_or_init(|| {
        let mut msg = RendezvousMessage::new();
        msg.set_register_pk_response(RegisterPkResponse {
            result: res.into(),
            ..Default::default()
        });
        Bytes::from(msg.write_to_bytes().unwrap_or_default())
    }))
}

#[inline]
async fn send_udp_msg(socket: &UdpSocket, msg: &RendezvousMessage, addr: SocketAddr) {
    if let Ok(bytes) = msg.write_to_bytes() {
        let _ = socket.send_to(&bytes, addr).await;
    }
}

#[inline]
async fn send_rk_res(socket: &UdpSocket, addr: SocketAddr, res: register_pk_response::Result) {
    if let Some(raw) = preencoded_reg_pk_resp(res) {
        let _ = socket.send_to(raw, addr).await;
        return;
    }
    let mut msg_out = RendezvousMessage::new();
    msg_out.set_register_pk_response(RegisterPkResponse {
        result: res.into(),
        ..Default::default()
    });
    send_udp_msg(socket, &msg_out, addr).await;
}

// Store punch hole requests
use tokio::sync::Mutex as TokioMutex;
#[derive(Clone)]
struct PunchReqEntry {
    tm: Instant,
    from_ip: String,
    to_ip: String,
    to_id: String,
}
static PUNCH_REQS: Lazy<TokioMutex<VecDeque<PunchReqEntry>>> =
    Lazy::new(|| TokioMutex::new(VecDeque::new()));
const PUNCH_REQ_DEDUPE_SEC: u64 = 60;
const MAX_PUNCH_REQS: usize = 1_000;
const STALE_CLEANUP_INTERVAL_SECS: u64 = 600;
const STALE_PEER_IDLE_SECS: u64 = 3_600;

#[derive(Clone)]
struct Inner {
    serial: i32,
    version: String,
    software_url: String,
    mask: Option<Ipv4Network>,
    local_ip: String,
    sk: Option<sign::SecretKey>,
    key_required: bool,
}

#[derive(Clone)]
pub struct RendezvousServer {
    tcp_punch: Arc<Mutex<HashMap<SocketAddr, Sink>>>,
    pm: PeerMap,
    tx: Sender,
    relay_servers: Arc<RelayServers>,
    relay_servers0: Arc<RelayServers>,
    rendezvous_servers: Arc<Vec<String>>,
    inner: Arc<Inner>,
}

enum LoopFailure {
    UdpSocket,
    Listener3,
    Listener2,
    Listener,
}

impl RendezvousServer {
    #[tokio::main(flavor = "multi_thread")]
    pub async fn start(port: i32, serial: i32, key: &str, rmem: usize) -> ResultType<()> {
        let (key, sk) = Self::get_server_sk(key)?;
        let nat_port = port - 1;
        let ws_port = port + 2;
        let pm = PeerMap::new().await?;
        log::info!("serial={}", serial);
        let rendezvous_servers = get_servers(&get_arg("rendezvous-servers"), "rendezvous-servers");
        log::info!("Listening on tcp/udp :{}", port);
        log::info!("Listening on tcp :{}, extra port for NAT test", nat_port);
        log::info!("Listening on websocket :{}", ws_port);
        let mut socket = create_udp_listener(port, rmem).await?;
        let (tx, mut rx) = mpsc::unbounded_channel::<Data>();
        let software_url = get_arg("software-url");
        let version = hbb_common::get_version_from_url(&software_url);
        if !version.is_empty() {
            log::info!("software_url: {}, version: {}", software_url, version);
        }
        let mask = get_arg("mask").parse().ok();
        let local_ip = if mask.is_none() {
            "".to_owned()
        } else {
            get_arg_or(
                "local-ip",
                local_ip_address::local_ip()
                    .map(|x| x.to_string())
                    .unwrap_or_default(),
            )
        };
        let mut rs = Self {
            tcp_punch: Arc::new(Mutex::new(HashMap::new())),
            pm,
            tx: tx.clone(),
            relay_servers: Default::default(),
            relay_servers0: Default::default(),
            rendezvous_servers: Arc::new(rendezvous_servers),
            inner: Arc::new(Inner {
                serial,
                version,
                software_url,
                sk,
                mask,
                local_ip,
                key_required: !key.is_empty(),
            }),
        };
        log::info!("mask: {:?}", rs.inner.mask);
        log::info!("local-ip: {:?}", rs.inner.local_ip);
        rs.parse_relay_servers(&get_arg("relay-servers"));
        let mut listener = create_tcp_listener(port).await?;
        let mut listener2 = create_tcp_listener(nat_port).await?;
        let mut listener3 = create_tcp_listener(ws_port).await?;
        let test_addr = std::env::var("TEST_HBBS").unwrap_or_default();
        if std::env::var("ALWAYS_USE_RELAY")
            .unwrap_or_default()
            .to_uppercase()
            == "Y"
        {
            ALWAYS_USE_RELAY.store(true, Ordering::SeqCst);
        }
        log::info!(
            "ALWAYS_USE_RELAY={}",
            if ALWAYS_USE_RELAY.load(Ordering::SeqCst) {
                "Y"
            } else {
                "N"
            }
        );
        if test_addr.to_lowercase() != "no" {
            let test_addr = if test_addr.is_empty() {
                listener.local_addr()?
            } else {
                test_addr.parse()?
            };
            tokio::spawn(async move {
                if let Err(err) = test_hbbs(test_addr).await {
                    if test_addr.is_ipv6() && test_addr.ip().is_unspecified() {
                        let mut test_addr = test_addr;
                        test_addr.set_ip(IpAddr::V4(Ipv4Addr::UNSPECIFIED));
                        if let Err(err) = test_hbbs(test_addr).await {
                            log::error!("Failed to run hbbs test with {test_addr}: {err}");
                            std::process::exit(1);
                        }
                    } else {
                        log::error!("Failed to run hbbs test with {test_addr}: {err}");
                        std::process::exit(1);
                    }
                }
            });
        };
        let main_task = async move {
            loop {
                log::info!("Start");
                match rs
                    .io_loop(
                        &mut rx,
                        &mut listener,
                        &mut listener2,
                        &mut listener3,
                        &socket,
                        &key,
                    )
                    .await
                {
                    LoopFailure::UdpSocket => {
                        drop(socket);
                        socket = create_udp_listener(port, rmem).await?;
                    }
                    LoopFailure::Listener => {
                        drop(listener);
                        listener = create_tcp_listener(port).await?;
                    }
                    LoopFailure::Listener2 => {
                        drop(listener2);
                        listener2 = create_tcp_listener(nat_port).await?;
                    }
                    LoopFailure::Listener3 => {
                        drop(listener3);
                        listener3 = create_tcp_listener(ws_port).await?;
                    }
                }
            }
        };
        let listen_signal = listen_signal();
        tokio::select!(
            res = main_task => res,
            res = listen_signal => res,
        )
    }

    async fn io_loop(
        &mut self,
        rx: &mut Receiver,
        listener: &mut TcpListener,
        listener2: &mut TcpListener,
        listener3: &mut TcpListener,
        socket: &Arc<UdpSocket>,
        key: &str,
    ) -> LoopFailure {
        let mut timer_check_relay = interval(Duration::from_millis(CHECK_RELAY_TIMEOUT));
        timer_check_relay.set_missed_tick_behavior(MissedTickBehavior::Skip);
        let mut timer_cleanup = interval(Duration::from_secs(STALE_CLEANUP_INTERVAL_SECS));
        timer_cleanup.set_missed_tick_behavior(MissedTickBehavior::Skip);
        let mut udp_buf = [0u8; 4096];
        loop {
            tokio::select! {
                res = socket.recv_from(&mut udp_buf) => {
                    match res {
                        Ok((n, addr)) => {
                            self.handle_udp(&udp_buf[..n], addr, socket).await;
                        }
                        Err(err) => {
                            log::error!("udp recv failure: {}", err);
                            return LoopFailure::UdpSocket;
                        }
                    }
                }
                Some(data) = rx.recv() => {
                    match data {
                        Data::Msg(msg, addr) => {
                            send_udp_msg(socket, msg.as_ref(), addr).await;
                        }
                        Data::RelayServers0(rs) => { self.parse_relay_servers(&rs); }
                        Data::RelayServers(rs) => { self.relay_servers = Arc::new(rs); }
                    }
                }
                res = listener.accept() => {
                    match res {
                        Ok((stream, addr)) => {
                            stream.set_nodelay(true).ok();
                            self.handle_listener(stream, addr, key, false).await;
                        }
                        Err(err) => {
                            log::error!("listener.accept failed: {}", err);
                            return LoopFailure::Listener;
                        }
                    }
                }
                res = listener3.accept() => {
                    match res {
                        Ok((stream, addr)) => {
                            stream.set_nodelay(true).ok();
                            self.handle_listener(stream, addr, key, true).await;
                        }
                        Err(err) => {
                            log::error!("listener3.accept failed: {}", err);
                            return LoopFailure::Listener3;
                        }
                    }
                }
                res = listener2.accept() => {
                    match res {
                        Ok((stream, addr)) => {
                            stream.set_nodelay(true).ok();
                            self.handle_listener2(stream, addr).await;
                        }
                        Err(err) => {
                            log::error!("listener2.accept failed: {}", err);
                            return LoopFailure::Listener2;
                        }
                    }
                }
                _ = timer_check_relay.tick() => {
                    if self.relay_servers0.len() > 1 {
                        let rs = self.relay_servers0.clone();
                        let tx = self.tx.clone();
                        tokio::spawn(async move {
                            check_relay_servers(rs, tx).await;
                        });
                    }
                }
                _ = timer_cleanup.tick() => {
                    let pm = self.pm.clone();
                    tokio::spawn(async move {
                        let removed = prune_stale_state(&pm, Duration::from_secs(STALE_PEER_IDLE_SECS)).await;
                        if removed > 0 {
                            log::debug!("Pruned {} stale peer entries from memory", removed);
                        }
                    });
                }
            }
        }
    }

    pub async fn run_ephemeral_for_bench(
        db_url: &str,
        key: &str,
        relay_servers: &str,
    ) -> ResultType<(SocketAddr, SocketAddr, tokio::task::JoinHandle<()>)> {
        let pm = PeerMap::from_db(crate::database::Database::new(db_url).await?);
        let (tx, mut rx) = mpsc::unbounded_channel::<Data>();
        let mut rs = Self {
            tcp_punch: Arc::new(Mutex::new(HashMap::new())),
            pm,
            tx,
            relay_servers: Default::default(),
            relay_servers0: Default::default(),
            rendezvous_servers: Default::default(),
            inner: Arc::new(Inner {
                serial: 0,
                version: String::new(),
                software_url: String::new(),
                mask: None,
                local_ip: String::new(),
                sk: None,
                key_required: !key.is_empty(),
            }),
        };
        rs.parse_relay_servers(relay_servers);
        let socket = Arc::new(UdpSocket::bind("127.0.0.1:0").await?);
        let udp_addr = socket.local_addr()?;
        let mut listener = TcpListener::bind("127.0.0.1:0").await?;
        let tcp_addr = listener.local_addr()?;
        let mut listener2 = TcpListener::bind("127.0.0.1:0").await?;
        let mut listener3 = TcpListener::bind("127.0.0.1:0").await?;
        let key_owned = key.to_owned();
        let handle = tokio::spawn(async move {
            let _ = rs
                .io_loop(
                    &mut rx,
                    &mut listener,
                    &mut listener2,
                    &mut listener3,
                    &socket,
                    &key_owned,
                )
                .await;
        });
        Ok((udp_addr, tcp_addr, handle))
    }

    #[inline]
    async fn handle_udp(&mut self, bytes: &[u8], addr: SocketAddr, socket: &Arc<UdpSocket>) {
        if let Ok(msg_in) = RendezvousMessage::parse_from_bytes(bytes) {
            match msg_in.union {
                Some(rendezvous_message::Union::RegisterPeer(rp)) => {
                    if !rp.id.is_empty() {
                        self.update_addr(&rp.id, addr, socket).await;
                        if self.inner.serial > rp.serial {
                            let mut msg_out = RendezvousMessage::new();
                            msg_out.set_configure_update(ConfigUpdate {
                                serial: self.inner.serial,
                                rendezvous_servers: (*self.rendezvous_servers).clone(),
                                ..Default::default()
                            });
                            send_udp_msg(socket, &msg_out, addr).await;
                        }
                    }
                }
                Some(rendezvous_message::Union::RegisterPk(rk)) => {
                    if rk.uuid.is_empty() || rk.pk.is_empty() {
                        return;
                    }
                    // Offload SQLite-backed RegisterPk to Tokio worker pool so UDP heartbeats never stall.
                    let pm = self.pm.clone();
                    let sock = socket.clone();
                    tokio::spawn(async move {
                        handle_register_pk(pm, sock, rk, addr).await;
                    });
                }
                Some(rendezvous_message::Union::PunchHoleRequest(_ph)) => {
                    // UDP PunchHoleRequest is intentionally unsupported.
                    // The supported client path sends PunchHoleRequest over TCP/WS.
                }
                Some(rendezvous_message::Union::PunchHoleSent(phs)) => {
                    self.handle_hole_sent(phs, addr, Some(socket)).await;
                }
                Some(rendezvous_message::Union::LocalAddr(la)) => {
                    self.handle_local_addr(la, addr, Some(socket)).await;
                }
                Some(rendezvous_message::Union::ConfigureUpdate(mut cu)) => {
                    if try_into_v4(addr).ip().is_loopback() && cu.serial > self.inner.serial {
                        let mut inner: Inner = (*self.inner).clone();
                        inner.serial = cu.serial;
                        self.inner = Arc::new(inner);
                        self.rendezvous_servers = Arc::new(
                            cu.rendezvous_servers
                                .drain(..)
                                .filter(|x| {
                                    !x.is_empty()
                                        && test_if_valid_server(x, "rendezvous-server").is_ok()
                                })
                                .collect(),
                        );
                        log::info!(
                            "configure updated: serial={} rendezvous-servers={:?}",
                            self.inner.serial,
                            self.rendezvous_servers
                        );
                    }
                }
                Some(rendezvous_message::Union::SoftwareUpdate(su)) => {
                    if !self.inner.version.is_empty() && su.url != self.inner.version {
                        let mut msg_out = RendezvousMessage::new();
                        msg_out.set_software_update(SoftwareUpdate {
                            url: self.inner.software_url.clone(),
                            ..Default::default()
                        });
                        send_udp_msg(socket, &msg_out, addr).await;
                    }
                }
                _ => {}
            }
        }
    }

    #[inline]
    async fn handle_tcp(
        &mut self,
        bytes: &[u8],
        sink: &mut Option<Sink>,
        addr: SocketAddr,
        key: &str,
        ws: bool,
    ) -> bool {
        if let Ok(msg_in) = RendezvousMessage::parse_from_bytes(bytes) {
            match msg_in.union {
                Some(rendezvous_message::Union::PunchHoleRequest(ph)) => {
                    if let Some(sink) = sink.take() {
                        self.tcp_punch.lock().await.insert(try_into_v4(addr), sink);
                    }
                    allow_err!(self.handle_tcp_punch_hole_request(addr, ph, key, ws).await);
                    return true;
                }
                Some(rendezvous_message::Union::RequestRelay(mut rf)) => {
                    // Enforce mandatory `-k` key authentication on TCP/WS RequestRelay (fixes S-CE3).
                    if !key.is_empty() && rf.licence_key != key {
                        log::warn!(
                            "RequestRelay authentication failed from {} for peer {} - invalid key",
                            addr,
                            rf.id
                        );
                        let mut msg_out = RendezvousMessage::new();
                        msg_out.set_relay_response(RelayResponse {
                            refuse_reason: "Invalid key".to_owned(),
                            ..Default::default()
                        });
                        Self::send_to_sink(sink, msg_out).await;
                        return false;
                    }
                    if let Some(sink) = sink.take() {
                        self.tcp_punch.lock().await.insert(try_into_v4(addr), sink);
                    }
                    if let Some(peer) = self.pm.get_in_memory_sync(&rf.id) {
                        let mut msg_out = RendezvousMessage::new();
                        rf.socket_addr = AddrMangle::encode(addr).into();
                        msg_out.set_request_relay(rf);
                        let peer_addr = peer.read().socket_addr;
                        self.tx.send(Data::Msg(msg_out.into(), peer_addr)).ok();
                    }
                    return true;
                }
                Some(rendezvous_message::Union::RelayResponse(mut rr)) => {
                    let addr_b = AddrMangle::decode(&rr.socket_addr);
                    rr.socket_addr = Default::default();
                    let id = rr.id();
                    if !id.is_empty() {
                        let pk = self.get_pk(&rr.version, id.to_owned()).await;
                        rr.set_pk(pk);
                    }
                    let mut msg_out = RendezvousMessage::new();
                    if !rr.relay_server.is_empty() && !self.inner.local_ip.is_empty() {
                        if self.is_lan(addr_b) {
                            rr.relay_server = self.inner.local_ip.clone();
                        } else if rr.relay_server == self.inner.local_ip {
                            rr.relay_server = self.get_relay_server(addr.ip(), addr_b.ip());
                        }
                    }
                    msg_out.set_relay_response(rr);
                    allow_err!(self.send_to_tcp_sync(msg_out, addr_b).await);
                }
                Some(rendezvous_message::Union::PunchHoleSent(phs)) => {
                    self.handle_hole_sent(phs, addr, None).await;
                }
                Some(rendezvous_message::Union::LocalAddr(la)) => {
                    self.handle_local_addr(la, addr, None).await;
                }
                Some(rendezvous_message::Union::TestNatRequest(tar)) => {
                    let mut msg_out = RendezvousMessage::new();
                    let mut res = TestNatResponse {
                        port: addr.port() as _,
                        ..Default::default()
                    };
                    if self.inner.serial > tar.serial {
                        let mut cu = ConfigUpdate::new();
                        cu.serial = self.inner.serial;
                        cu.rendezvous_servers = (*self.rendezvous_servers).clone();
                        res.cu = MessageField::from_option(Some(cu));
                    }
                    msg_out.set_test_nat_response(res);
                    Self::send_to_sink(sink, msg_out).await;
                }
                Some(rendezvous_message::Union::RegisterPk(_)) => {
                    let res = register_pk_response::Result::NOT_SUPPORT;
                    let mut msg_out = RendezvousMessage::new();
                    msg_out.set_register_pk_response(RegisterPkResponse {
                        result: res.into(),
                        ..Default::default()
                    });
                    Self::send_to_sink(sink, msg_out).await;
                }
                _ => {}
            }
        }
        false
    }

    #[inline]
    async fn update_addr(&self, id: &str, socket_addr: SocketAddr, socket: &UdpSocket) {
        let (request_pk, ip_change) = if let Some(old) = self.pm.get_in_memory_sync(id) {
            // Fast path: unchanged socket_addr + non-empty pk takes only a read lock + atomic timestamp store.
            let fast_ok = {
                let r = old.read();
                !r.pk.is_empty() && r.socket_addr == socket_addr
            };
            if fast_ok {
                old.touch_now();
                (false, None)
            } else {
                let mut w = old.write();
                let ip = socket_addr.ip();
                let ip_change = if w.socket_addr.port() != 0 {
                    ip != w.socket_addr.ip()
                } else {
                    ip.to_string() != w.info.ip
                } && !ip.is_loopback();
                let request_pk = w.pk.is_empty() || ip_change;
                if !request_pk {
                    w.socket_addr = socket_addr;
                    old.touch_now();
                }
                let ip_change_log = if ip_change && w.reg_pk.0 <= 2 {
                    Some(if w.socket_addr.port() == 0 {
                        w.info.ip.clone()
                    } else {
                        w.socket_addr.to_string()
                    })
                } else {
                    None
                };
                (request_pk, ip_change_log)
            }
        } else {
            (true, None)
        };
        if let Some(old_ip) = ip_change {
            log::info!("IP change of {} from {} to {}", id, old_ip, socket_addr);
        }
        let _ = socket
            .send_to(preencoded_reg_peer_resp(request_pk), socket_addr)
            .await;
    }

    #[inline]
    async fn handle_hole_sent(
        &mut self,
        phs: PunchHoleSent,
        addr: SocketAddr,
        socket: Option<&UdpSocket>,
    ) {
        let addr_a = AddrMangle::decode(&phs.socket_addr);
        log::debug!(
            "{} punch hole response to {:?} from {:?}",
            if socket.is_none() { "TCP" } else { "UDP" },
            &addr_a,
            &addr
        );
        let mut msg_out = RendezvousMessage::new();
        let mut p = PunchHoleResponse {
            socket_addr: AddrMangle::encode(addr).into(),
            pk: self.get_pk(&phs.version, phs.id).await,
            relay_server: phs.relay_server.clone(),
            ..Default::default()
        };
        if let Ok(t) = phs.nat_type.enum_value() {
            p.set_nat_type(t);
        }
        msg_out.set_punch_hole_response(p);
        if let Some(socket) = socket {
            send_udp_msg(socket, &msg_out, addr_a).await;
        } else {
            self.send_to_tcp(msg_out, addr_a).await;
        }
    }

    #[inline]
    async fn handle_local_addr(
        &mut self,
        la: LocalAddr,
        addr: SocketAddr,
        socket: Option<&UdpSocket>,
    ) {
        let addr_a = AddrMangle::decode(&la.socket_addr);
        log::debug!(
            "{} local addrs response to {:?} from {:?}",
            if socket.is_none() { "TCP" } else { "UDP" },
            &addr_a,
            &addr
        );
        let mut msg_out = RendezvousMessage::new();
        let mut p = PunchHoleResponse {
            socket_addr: la.local_addr.clone(),
            pk: self.get_pk(&la.version, la.id).await,
            relay_server: la.relay_server,
            ..Default::default()
        };
        p.set_is_local(true);
        msg_out.set_punch_hole_response(p);
        if let Some(socket) = socket {
            send_udp_msg(socket, &msg_out, addr_a).await;
        } else {
            self.send_to_tcp(msg_out, addr_a).await;
        }
    }

    #[inline]
    async fn handle_punch_hole_request(
        &mut self,
        addr: SocketAddr,
        ph: PunchHoleRequest,
        key: &str,
        ws: bool,
    ) -> ResultType<(RendezvousMessage, Option<SocketAddr>)> {
        let mut ph = ph;
        if !key.is_empty() && ph.licence_key != key {
            log::warn!(
                "Authentication failed from {} for peer {} - invalid key",
                addr,
                ph.id
            );
            let mut msg_out = RendezvousMessage::new();
            msg_out.set_punch_hole_response(PunchHoleResponse {
                failure: punch_hole_response::Failure::LICENSE_MISMATCH.into(),
                ..Default::default()
            });
            return Ok((msg_out, None));
        }
        let id = ph.id;
        if let Some(peer) = self.pm.get(&id).await {
            let (elapsed, peer_addr) = {
                let elapsed = peer.elapsed_since_reg_ms();
                let sa = peer.read().socket_addr;
                (elapsed, sa)
            };
            if elapsed >= REG_TIMEOUT as u64 {
                let mut msg_out = RendezvousMessage::new();
                msg_out.set_punch_hole_response(PunchHoleResponse {
                    failure: punch_hole_response::Failure::OFFLINE.into(),
                    ..Default::default()
                });
                return Ok((msg_out, None));
            }

            {
                let from_ip = try_into_v4(addr).ip().to_string();
                let to_ip = try_into_v4(peer_addr).ip().to_string();
                let to_id_clone = id.clone();
                let mut lock = PUNCH_REQS.lock().await;
                let mut dup = false;
                for e in lock.iter().rev().take(30) {
                    if e.from_ip == from_ip && e.to_id == to_id_clone {
                        if e.tm.elapsed().as_secs() < PUNCH_REQ_DEDUPE_SEC {
                            dup = true;
                        }
                        break;
                    }
                }
                if !dup {
                    while lock.len() >= MAX_PUNCH_REQS {
                        lock.pop_front();
                    }
                    lock.push_back(PunchReqEntry {
                        tm: Instant::now(),
                        from_ip,
                        to_ip,
                        to_id: to_id_clone,
                    });
                }
            }

            let mut msg_out = RendezvousMessage::new();
            let peer_is_lan = self.is_lan(peer_addr);
            let is_lan = self.is_lan(addr);
            let mut relay_server = self.get_relay_server(addr.ip(), peer_addr.ip());
            if ALWAYS_USE_RELAY.load(Ordering::SeqCst) || (peer_is_lan ^ is_lan) {
                if peer_is_lan && !self.inner.local_ip.is_empty() {
                    relay_server = self.inner.local_ip.clone()
                }
                ph.nat_type = NatType::SYMMETRIC.into();
            }
            let same_intranet: bool = !ws
                && (peer_is_lan && is_lan || {
                    match (peer_addr, addr) {
                        (SocketAddr::V4(a), SocketAddr::V4(b)) => a.ip() == b.ip(),
                        (SocketAddr::V6(a), SocketAddr::V6(b)) => a.ip() == b.ip(),
                        _ => false,
                    }
                });
            let socket_addr = AddrMangle::encode(addr).into();
            if same_intranet {
                log::debug!(
                    "Fetch local addr {:?} {:?} request from {:?}",
                    id,
                    peer_addr,
                    addr
                );
                msg_out.set_fetch_local_addr(FetchLocalAddr {
                    socket_addr,
                    relay_server,
                    ..Default::default()
                });
            } else {
                log::debug!(
                    "Punch hole {:?} {:?} request from {:?}",
                    id,
                    peer_addr,
                    addr
                );
                msg_out.set_punch_hole(PunchHole {
                    socket_addr,
                    nat_type: ph.nat_type,
                    relay_server,
                    ..Default::default()
                });
            }
            Ok((msg_out, Some(peer_addr)))
        } else {
            let mut msg_out = RendezvousMessage::new();
            msg_out.set_punch_hole_response(PunchHoleResponse {
                failure: punch_hole_response::Failure::ID_NOT_EXIST.into(),
                ..Default::default()
            });
            Ok((msg_out, None))
        }
    }

    #[inline]
    async fn handle_online_request(
        &mut self,
        stream: &mut FramedStream,
        peers: Vec<String>,
    ) -> ResultType<()> {
        let mut states = BytesMut::zeroed((peers.len() + 7) / 8);
        for (i, peer_id) in peers.iter().enumerate() {
            if let Some(peer) = self.pm.get_in_memory_sync(peer_id) {
                if peer.elapsed_since_reg_ms() < REG_TIMEOUT as u64 {
                    let states_idx = i / 8;
                    let bit_idx = 7 - i % 8;
                    states[states_idx] |= 0x01 << bit_idx;
                }
            }
        }

        let mut msg_out = RendezvousMessage::new();
        msg_out.set_online_response(OnlineResponse {
            states: states.into(),
            ..Default::default()
        });
        stream.send(&msg_out).await?;

        Ok(())
    }

    #[inline]
    async fn send_to_tcp(&mut self, msg: RendezvousMessage, addr: SocketAddr) {
        let mut tcp = self.tcp_punch.lock().await.remove(&try_into_v4(addr));
        tokio::spawn(async move {
            Self::send_to_sink(&mut tcp, msg).await;
        });
    }

    #[inline]
    async fn send_to_sink(sink: &mut Option<Sink>, msg: RendezvousMessage) {
        if let Some(sink) = sink.as_mut() {
            if let Ok(bytes) = msg.write_to_bytes() {
                match sink {
                    Sink::TcpStream(s) => {
                        allow_err!(s.send(Bytes::from(bytes)).await);
                    }
                    Sink::Ws(ws) => {
                        allow_err!(ws.send(tungstenite::Message::Binary(bytes.into())).await);
                    }
                }
            }
        }
    }

    #[inline]
    async fn send_to_tcp_sync(
        &mut self,
        msg: RendezvousMessage,
        addr: SocketAddr,
    ) -> ResultType<()> {
        let mut sink = self.tcp_punch.lock().await.remove(&try_into_v4(addr));
        Self::send_to_sink(&mut sink, msg).await;
        Ok(())
    }

    #[inline]
    async fn handle_tcp_punch_hole_request(
        &mut self,
        addr: SocketAddr,
        ph: PunchHoleRequest,
        key: &str,
        ws: bool,
    ) -> ResultType<()> {
        let (msg, to_addr) = self.handle_punch_hole_request(addr, ph, key, ws).await?;
        if let Some(addr) = to_addr {
            self.tx.send(Data::Msg(msg.into(), addr))?;
        } else {
            self.send_to_tcp_sync(msg, addr).await?;
        }
        Ok(())
    }

    fn parse_relay_servers(&mut self, relay_servers: &str) {
        let rs = get_servers(relay_servers, "relay-servers");
        self.relay_servers0 = Arc::new(rs);
        self.relay_servers = self.relay_servers0.clone();
    }

    fn get_relay_server(&self, _pa: IpAddr, _pb: IpAddr) -> String {
        if self.relay_servers.is_empty() {
            return "".to_owned();
        } else if self.relay_servers.len() == 1 {
            return self.relay_servers[0].clone();
        }
        let i = ROTATION_RELAY_SERVER.fetch_add(1, Ordering::Relaxed) % self.relay_servers.len();
        self.relay_servers[i].clone()
    }

    async fn check_cmd(&self, cmd: &str) -> String {
        use std::fmt::Write as _;

        let mut res = "".to_owned();
        let mut fds = cmd.trim().split(' ');
        match fds.next() {
            Some("h") => {
                res = format!(
                    "{}\n{}\n{}\n{}\n{}\n{}\n{}\n",
                    "status(st)",
                    "relay-servers(rs) <separated by ,>",
                    "ip-blocker(ib) [<ip>|<number>] [-]",
                    "ip-changes(ic) [<id>|<number>] [-]",
                    "punch-requests(pr) [<number>] [-]",
                    "always-use-relay(aur) [Y|N]",
                    "test-geo(tg) <ip1> <ip2>"
                )
            }
            Some("status" | "st") => {
                let (cached_peers, online_peers) = self.pm.stats(REG_TIMEOUT).await;
                let _ = writeln!(res, "peers_cached: {}", cached_peers);
                let _ = writeln!(res, "peers_online: {}", online_peers);
                let _ = writeln!(res, "relay_servers: {}", self.relay_servers.join(","));
                let _ = writeln!(
                    res,
                    "always_use_relay: {}",
                    if ALWAYS_USE_RELAY.load(Ordering::SeqCst) {
                        "Y"
                    } else {
                        "N"
                    }
                );
                let _ = writeln!(res, "key_required: {}", self.inner.key_required);
            }
            Some("relay-servers" | "rs") => {
                if let Some(rs) = fds.next() {
                    self.tx.send(Data::RelayServers0(rs.to_owned())).ok();
                } else {
                    for ip in self.relay_servers.iter() {
                        let _ = writeln!(res, "{ip}");
                    }
                }
            }
            Some("ip-blocker" | "ib") => {
                IP_BLOCKER.retain_fresh();
                res = format!("{}\n", IP_BLOCKER.total_len());
                let ip = fds.next();
                let mut start = ip.map(|x| x.parse::<i32>().unwrap_or(-1)).unwrap_or(-1);
                if start < 0 {
                    if let Some(ip_str) = ip {
                        if let Ok(parsed_ip) = ip_str.parse::<IpAddr>() {
                            if let Some((a0, a1, b0, b1)) = IP_BLOCKER.get_snapshot(parsed_ip) {
                                let _ = writeln!(res, "{}/{}s {}/{}s", a0, a1, b0, b1);
                            }
                            if fds.next() == Some("-") {
                                IP_BLOCKER.remove(parsed_ip);
                            }
                        }
                    } else {
                        start = 0;
                    }
                }
                if start >= 0 {
                    for (ip, a0, a1, b0, b1) in IP_BLOCKER.page(start as usize, 10) {
                        let _ = writeln!(res, "{}: {}/{}s {}/{}s", ip, a0, a1, b0, b1);
                    }
                }
            }
            Some("ip-changes" | "ic") => {
                IP_CHANGES.retain_fresh();
                res = format!("{}\n", IP_CHANGES.total_len());
                let id = fds.next();
                let mut start = id.map(|x| x.parse::<i32>().unwrap_or(-1)).unwrap_or(-1);
                if !(0..=10_000_000).contains(&start) {
                    if let Some(id) = id {
                        if let Some((age, ips)) = IP_CHANGES.get_snapshot(id) {
                            let _ = writeln!(res, "{}s {:?}", age, ips);
                        }
                        if fds.next() == Some("-") {
                            IP_CHANGES.remove(id);
                        }
                    } else {
                        start = 0;
                    }
                }
                if start >= 0 {
                    for (id, age, ips) in IP_CHANGES.page(start as usize, 10) {
                        let _ = writeln!(res, "{}: {}s {:?}", id, age, ips);
                    }
                }
            }
            Some("punch-requests" | "pr") => {
                let mut lock = PUNCH_REQS.lock().await;
                let arg = fds.next();
                if let Some("-") = arg {
                    lock.clear();
                } else {
                    let start = arg.and_then(|x| x.parse::<usize>().ok()).unwrap_or(0);
                    let mut page_size = fds
                        .next()
                        .and_then(|x| x.parse::<usize>().ok())
                        .unwrap_or(10);
                    if page_size == 0 {
                        page_size = 10;
                    }
                    for (_, e) in lock.iter().enumerate().skip(start).take(page_size) {
                        let age = e.tm.elapsed();
                        let event_system = std::time::SystemTime::now() - age;
                        let event_iso = chrono::DateTime::<chrono::Utc>::from(event_system)
                            .to_rfc3339_opts(chrono::SecondsFormat::Secs, true);
                        let _ =
                            writeln!(res, "{} {} -> {}@{}", event_iso, e.from_ip, e.to_id, e.to_ip);
                    }
                }
            }
            Some("always-use-relay" | "aur") => {
                if let Some(rs) = fds.next() {
                    if rs.to_uppercase() == "Y" {
                        ALWAYS_USE_RELAY.store(true, Ordering::SeqCst);
                    } else {
                        ALWAYS_USE_RELAY.store(false, Ordering::SeqCst);
                    }
                } else {
                    let _ = writeln!(
                        res,
                        "ALWAYS_USE_RELAY: {:?}",
                        ALWAYS_USE_RELAY.load(Ordering::SeqCst)
                    );
                }
            }
            Some("test-geo" | "tg") => {
                if let Some(rs) = fds.next() {
                    if let Ok(a) = rs.parse::<IpAddr>() {
                        if let Some(rs) = fds.next() {
                            if let Ok(b) = rs.parse::<IpAddr>() {
                                res = format!("{:?}", self.get_relay_server(a, b));
                            }
                        } else {
                            res = format!("{:?}", self.get_relay_server(a, a));
                        }
                    }
                }
            }
            _ => {}
        }
        res
    }

    async fn handle_listener2(&self, stream: TcpStream, addr: SocketAddr) {
        let mut rs = self.clone();
        let ip = try_into_v4(addr).ip();
        if ip.is_loopback() {
            tokio::spawn(async move {
                let mut stream = stream;
                let mut buffer = [0; 1024];
                if let Ok(Ok(n)) = timeout(1000, stream.read(&mut buffer[..])).await {
                    if let Ok(data) = std::str::from_utf8(&buffer[..n]) {
                        let res = rs.check_cmd(data).await;
                        stream.write(res.as_bytes()).await.ok();
                    }
                }
            });
            return;
        }
        let stream = FramedStream::from(stream, addr);
        tokio::spawn(async move {
            let mut stream = stream;
            if let Some(Ok(bytes)) = stream.next_timeout(30_000).await {
                if let Ok(msg_in) = RendezvousMessage::parse_from_bytes(&bytes) {
                    match msg_in.union {
                        Some(rendezvous_message::Union::TestNatRequest(_)) => {
                            let mut msg_out = RendezvousMessage::new();
                            msg_out.set_test_nat_response(TestNatResponse {
                                port: addr.port() as _,
                                ..Default::default()
                            });
                            stream.send(&msg_out).await.ok();
                        }
                        Some(rendezvous_message::Union::OnlineRequest(or)) => {
                            allow_err!(rs.handle_online_request(&mut stream, or.peers).await);
                        }
                        _ => {}
                    }
                }
            }
        });
    }

    async fn handle_listener(&self, stream: TcpStream, addr: SocketAddr, key: &str, ws: bool) {
        log::debug!("Tcp connection from {:?}, ws: {}", addr, ws);
        let mut rs = self.clone();
        let key = key.to_owned();
        tokio::spawn(async move {
            allow_err!(rs.handle_listener_inner(stream, addr, &key, ws).await);
        });
    }

    #[inline]
    async fn handle_listener_inner(
        &mut self,
        stream: TcpStream,
        mut addr: SocketAddr,
        key: &str,
        ws: bool,
    ) -> ResultType<()> {
        let mut sink;
        if ws {
            use tokio_tungstenite::tungstenite::handshake::server::{Request, Response};
            let callback = |req: &Request, response: Response| {
                let headers = req.headers();
                let real_ip = headers
                    .get("X-Real-IP")
                    .or_else(|| headers.get("X-Forwarded-For"))
                    .and_then(|header_value| header_value.to_str().ok());
                if let Some(ip) = real_ip.and_then(parse_forwarded_ip) {
                    addr = SocketAddr::new(ip, addr.port());
                }
                Ok(response)
            };
            let ws_stream = tokio_tungstenite::accept_hdr_async(stream, callback).await?;
            let (a, mut b) = ws_stream.split();
            sink = Some(Sink::Ws(a));
            while let Ok(Some(Ok(msg))) = timeout(30_000, b.next()).await {
                if let tungstenite::Message::Binary(bytes) = msg {
                    if !self.handle_tcp(&bytes, &mut sink, addr, key, ws).await {
                        break;
                    }
                }
            }
        } else {
            let (a, mut b) = Framed::new(stream, BytesCodec::new()).split();
            sink = Some(Sink::TcpStream(a));
            while let Ok(Some(Ok(bytes))) = timeout(30_000, b.next()).await {
                if !self.handle_tcp(&bytes, &mut sink, addr, key, ws).await {
                    break;
                }
            }
        }
        if sink.is_none() {
            self.tcp_punch.lock().await.remove(&try_into_v4(addr));
        }
        log::debug!("Tcp connection from {:?} closed", addr);
        Ok(())
    }

    #[inline]
    async fn get_pk(&mut self, version: &str, id: String) -> Bytes {
        if version.is_empty() || self.inner.sk.is_none() {
            Bytes::new()
        } else {
            match self.pm.get(&id).await {
                Some(peer) => {
                    let pk = peer.read().pk.clone();
                    sign::sign(
                        &hbb_common::rendezvous_proto::IdPk {
                            id,
                            pk,
                            ..Default::default()
                        }
                        .write_to_bytes()
                        .unwrap_or_default(),
                        self.inner.sk.as_ref().unwrap(),
                    )
                    .into()
                }
                _ => Bytes::new(),
            }
        }
    }

    #[inline]
    fn get_server_sk(key: &str) -> ResultType<(String, Option<sign::SecretKey>)> {
        resolve_server_key_in_dir(Path::new("."), key, 0, true)
    }

    #[inline]
    fn is_lan(&self, addr: SocketAddr) -> bool {
        if let Some(network) = &self.inner.mask {
            match addr {
                SocketAddr::V4(v4_socket_addr) => {
                    return network.contains(*v4_socket_addr.ip());
                }
                SocketAddr::V6(v6_socket_addr) => {
                    if let Some(v4_addr) = v6_socket_addr.ip().to_ipv4_mapped() {
                        return network.contains(v4_addr);
                    }
                }
            }
        }
        false
    }
}

async fn handle_register_pk(
    mut pm: PeerMap,
    socket: Arc<UdpSocket>,
    rk: RegisterPk,
    addr: SocketAddr,
) {
    let id = rk.id;
    let ip_addr = addr.ip();
    if id.len() < 6 {
        send_rk_res(&socket, addr, UUID_MISMATCH).await;
        return;
    }
    if !IP_BLOCKER.check_and_record(ip_addr, &id) {
        send_rk_res(&socket, addr, TOO_FREQUENT).await;
        return;
    }
    let ip = ip_addr.to_string();
    let peer = pm.get_or(&id).await;
    let decision: Result<(bool, bool), register_pk_response::Result> = {
        let mut w = peer.write();
        if w.uuid.is_empty() {
            if w.reg_pk.1.elapsed().as_secs() <= 6 && w.reg_pk.0 > 2 {
                Err(TOO_FREQUENT)
            } else {
                if w.reg_pk.1.elapsed().as_secs() > 6 {
                    w.reg_pk.0 = 0;
                }
                w.reg_pk.0 += 1;
                w.reg_pk.1 = Instant::now();
                Ok((true, false))
            }
        } else if w.uuid != rk.uuid {
            log::warn!("Peer {} uuid mismatch: {:?} vs {:?}", id, rk.uuid, w.uuid);
            Err(UUID_MISMATCH)
        } else if w.info.ip != ip && w.pk != rk.pk {
            log::warn!(
                "Peer {} ip/pk mismatch: {}/{:?} vs {}/{:?}",
                id,
                ip,
                rk.pk,
                w.info.ip,
                w.pk,
            );
            Err(UUID_MISMATCH)
        } else if w.reg_pk.1.elapsed().as_secs() <= 6 && w.reg_pk.0 > 2 {
            Err(TOO_FREQUENT)
        } else {
            if w.reg_pk.1.elapsed().as_secs() > 6 {
                w.reg_pk.0 = 0;
            }
            w.reg_pk.0 += 1;
            w.reg_pk.1 = Instant::now();
            let ip_changed = w.info.ip != ip;
            Ok((w.uuid != rk.uuid || w.pk != rk.pk || ip_changed, ip_changed))
        }
    };
    let (changed, ip_changed) = match decision {
        Ok(pair) => pair,
        Err(err_res) => {
            send_rk_res(&socket, addr, err_res).await;
            return;
        }
    };
    if ip_changed {
        IP_CHANGES.record(&id, &ip);
    }
    let res = if changed {
        pm.update_pk(id, peer, addr, rk.uuid, rk.pk, ip).await
    } else {
        register_pk_response::Result::OK
    };
    send_rk_res(&socket, addr, res).await;
}

async fn prune_stale_state(pm: &PeerMap, max_peer_idle: Duration) -> usize {
    let removed = pm.prune_stale(max_peer_idle).await;
    IP_BLOCKER.retain_fresh();
    IP_CHANGES.retain_fresh();
    {
        let mut lock = PUNCH_REQS.lock().await;
        while let Some(front) = lock.front() {
            if front.tm.elapsed().as_secs() >= DAY_SECONDS {
                lock.pop_front();
            } else {
                break;
            }
        }
    }
    removed
}

async fn check_relay_servers(rs0: Arc<RelayServers>, tx: Sender) {
    let mut futs = Vec::new();
    let rs = Arc::new(Mutex::new(Vec::new()));
    for x in rs0.iter() {
        let host = format_host_with_default_port(x, config::RELAY_PORT as u16);
        if host.is_empty() {
            continue;
        }
        let rs = rs.clone();
        let x = x.clone();
        futs.push(tokio::spawn(async move {
            if FramedStream::new(&host, None, CHECK_RELAY_TIMEOUT)
                .await
                .is_ok()
            {
                rs.lock().await.push(x);
            }
        }));
    }
    join_all(futs).await;
    log::debug!("check_relay_servers");
    let rs = std::mem::take(&mut *rs.lock().await);
    if !rs.is_empty() {
        tx.send(Data::RelayServers(rs)).ok();
    }
}

async fn test_hbbs(addr: SocketAddr) -> ResultType<()> {
    let mut addr = addr;
    if addr.ip().is_unspecified() {
        addr.set_ip(if addr.is_ipv4() {
            IpAddr::V4(Ipv4Addr::LOCALHOST)
        } else {
            IpAddr::V6(Ipv6Addr::LOCALHOST)
        });
    }

    let mut socket = FramedSocket::new(config::Config::get_any_listen_addr(addr.is_ipv4())).await?;
    let mut msg_out = RendezvousMessage::new();
    msg_out.set_register_peer(RegisterPeer {
        id: "(:test_hbbs:)".to_owned(),
        ..Default::default()
    });
    let mut last_time_recv = Instant::now();

    let mut timer = interval(Duration::from_secs(1));
    loop {
        tokio::select! {
          _ = timer.tick() => {
              if last_time_recv.elapsed().as_secs() > 12 {
                  bail!("Timeout of test_hbbs");
              }
              socket.send(&msg_out, addr).await?;
          }
          Some(Ok((bytes, _))) = socket.next() => {
              if let Ok(msg_in) = RendezvousMessage::parse_from_bytes(&bytes) {
                 log::trace!("Recv {:?} of test_hbbs", msg_in);
                 last_time_recv = Instant::now();
              }
          }
        }
    }
}

async fn create_udp_listener(port: i32, rmem: usize) -> ResultType<Arc<UdpSocket>> {
    let addr = SocketAddr::new(IpAddr::V6(Ipv6Addr::UNSPECIFIED), port as _);
    if let Ok(FramedSocket::Direct(framed)) = FramedSocket::new_reuse(&addr, true, rmem).await {
        let sock = framed.into_inner();
        log::debug!("listen on udp {:?}", sock.local_addr());
        return Ok(Arc::new(sock));
    }
    let addr = SocketAddr::new(IpAddr::V4(Ipv4Addr::UNSPECIFIED), port as _);
    match FramedSocket::new_reuse(&addr, true, rmem).await? {
        FramedSocket::Direct(framed) => {
            let sock = framed.into_inner();
            log::debug!("listen on udp {:?}", sock.local_addr());
            Ok(Arc::new(sock))
        }
        FramedSocket::ProxySocks(_) => bail!("unexpected proxy socket for server listener"),
    }
}

#[inline]
async fn create_tcp_listener(port: i32) -> ResultType<TcpListener> {
    let s = listen_any(port as _).await?;
    log::debug!("listen on tcp {:?}", s.local_addr());
    Ok(s)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::database::Database;

    async fn make_test_server(relay_arg: &str) -> (RendezvousServer, Receiver) {
        let db = Database::new_with_options(":memory:", 1, 1_000)
            .await
            .unwrap();
        let pm = PeerMap::from_db(db);
        let (tx, rx) = mpsc::unbounded_channel();
        let mut rs = RendezvousServer {
            tcp_punch: Arc::new(Mutex::new(HashMap::new())),
            pm,
            tx,
            relay_servers: Default::default(),
            relay_servers0: Default::default(),
            rendezvous_servers: Default::default(),
            inner: Arc::new(Inner {
                serial: 0,
                version: String::new(),
                software_url: String::new(),
                mask: None,
                local_ip: String::new(),
                sk: None,
                key_required: true,
            }),
        };
        rs.parse_relay_servers(relay_arg);
        (rs, rx)
    }

    #[tokio::test]
    async fn test_always_use_relay_cmd_preserves_relay_servers() {
        let (rs, mut rx) = make_test_server("127.0.0.1:21117, [2001:db8::1]:21117").await;
        let _ = rs.check_cmd("aur Y").await;
        assert!(ALWAYS_USE_RELAY.load(Ordering::SeqCst));
        assert!(rx.try_recv().is_err());

        let status = rs.check_cmd("status").await;
        assert!(status.contains("relay_servers: 127.0.0.1:21117,[2001:db8::1]:21117"));
        assert!(status.contains("always_use_relay: Y"));
        assert!(status.contains("key_required: true"));

        let _ = rs.check_cmd("aur N").await;
        assert!(!ALWAYS_USE_RELAY.load(Ordering::SeqCst));
    }

    #[tokio::test]
    async fn test_punch_hole_and_request_relay_key_enforcement() {
        let (mut rs, mut rx) = make_test_server("[2001:db8::1]:21117").await;
        let peer_addr: SocketAddr = "198.51.100.10:21116".parse().unwrap();
        let caller_addr: SocketAddr = "203.0.113.20:54321".parse().unwrap();

        let peer = rs.pm.get_or("123456789").await;
        let res = rs
            .pm
            .update_pk(
                "123456789".to_owned(),
                peer,
                peer_addr,
                Bytes::from_static(b"peer-uuid"),
                Bytes::from_static(b"peer-pk"),
                "198.51.100.10".to_owned(),
            )
            .await;
        assert_eq!(res, register_pk_response::Result::OK);

        // Wrong key on PunchHoleRequest must be rejected with LICENSE_MISMATCH
        let bad_req = PunchHoleRequest {
            id: "123456789".to_owned(),
            licence_key: "wrong-key".to_owned(),
            ..Default::default()
        };
        let (msg, to_addr) = rs
            .handle_punch_hole_request(caller_addr, bad_req, "expected-key", false)
            .await
            .unwrap();
        assert!(to_addr.is_none());
        match msg.union {
            Some(rendezvous_message::Union::PunchHoleResponse(resp)) => {
                assert_eq!(
                    resp.failure.enum_value_or_default(),
                    punch_hole_response::Failure::LICENSE_MISMATCH
                );
            }
            other => panic!("expected LICENSE_MISMATCH response, got {:?}", other),
        }

        // Wrong key on TCP RequestRelay must NOT forward to victim peer (S-CE3 fix)
        let mut bad_relay_msg = RendezvousMessage::new();
        bad_relay_msg.set_request_relay(RequestRelay {
            id: "123456789".to_owned(),
            licence_key: "wrong-key".to_owned(),
            uuid: "u1".to_owned(),
            ..Default::default()
        });
        let raw = bad_relay_msg.write_to_bytes().unwrap();
        let mut sink = None;
        let keep_open = rs
            .handle_tcp(&raw, &mut sink, caller_addr, "expected-key", false)
            .await;
        assert!(!keep_open);
        assert!(rx.try_recv().is_err());

        // Valid key on TCP RequestRelay forwards to victim peer
        let mut ok_relay_msg = RendezvousMessage::new();
        ok_relay_msg.set_request_relay(RequestRelay {
            id: "123456789".to_owned(),
            licence_key: "expected-key".to_owned(),
            uuid: "u2".to_owned(),
            ..Default::default()
        });
        let raw_ok = ok_relay_msg.write_to_bytes().unwrap();
        let keep_open_ok = rs
            .handle_tcp(&raw_ok, &mut sink, caller_addr, "expected-key", false)
            .await;
        assert!(keep_open_ok);
        assert!(rx.try_recv().is_ok());

        // Valid key forwards PunchHole with configured IPv6 relay server
        let ok_req = PunchHoleRequest {
            id: "123456789".to_owned(),
            licence_key: "expected-key".to_owned(),
            ..Default::default()
        };
        let (msg, to_addr) = rs
            .handle_punch_hole_request(caller_addr, ok_req, "expected-key", false)
            .await
            .unwrap();
        assert_eq!(to_addr, Some(peer_addr));
        match msg.union {
            Some(rendezvous_message::Union::PunchHole(ph)) => {
                assert_eq!(ph.relay_server, "[2001:db8::1]:21117");
            }
            other => panic!("expected PunchHole message, got {:?}", other),
        }
    }

    #[tokio::test]
    async fn test_ws_forwarded_ip_preserves_port_and_isolates_concurrent_sessions() {
        use tokio_tungstenite::tungstenite::client::IntoClientRequest;

        let (mut rs, mut rx) = make_test_server("127.0.0.1:21117").await;
        let peer1_addr: SocketAddr = "198.51.100.11:21116".parse().unwrap();
        let peer2_addr: SocketAddr = "198.51.100.22:21116".parse().unwrap();
        for (id, paddr) in [("111111111", peer1_addr), ("222222222", peer2_addr)] {
            let peer = rs.pm.get_or(id).await;
            let res = rs
                .pm
                .update_pk(
                    id.to_owned(),
                    peer,
                    paddr,
                    Bytes::from(format!("uuid-{id}")),
                    Bytes::from(format!("pk-{id}")),
                    paddr.ip().to_string(),
                )
                .await;
            assert_eq!(res, register_pk_response::Result::OK);
        }

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let listen_addr = listener.local_addr().unwrap();
        let server_accept = rs.clone();
        let accept_task = tokio::spawn(async move {
            for _ in 0..2 {
                let (stream, addr) = listener.accept().await.unwrap();
                server_accept
                    .handle_listener(stream, addr, "expected-key", true)
                    .await;
            }
        });

        let connect_ws = |header_name: &'static str, header_val: &'static str| async move {
            let mut req = format!("ws://{listen_addr}/").into_client_request().unwrap();
            req.headers_mut()
                .insert(header_name, header_val.parse().unwrap());
            let (ws, _) = tokio_tungstenite::connect_async(req).await.unwrap();
            ws
        };

        let mut ws1 = connect_ws("X-Real-IP", "203.0.113.5").await;
        let mut ws2 = connect_ws("X-Forwarded-For", "203.0.113.5, 10.0.0.1").await;

        let make_phr = |id: &str| {
            let mut m = RendezvousMessage::new();
            m.set_punch_hole_request(PunchHoleRequest {
                id: id.to_owned(),
                licence_key: "expected-key".to_owned(),
                ..Default::default()
            });
            m.write_to_bytes().unwrap()
        };

        ws1.send(tungstenite::Message::Binary(make_phr("111111111").into()))
            .await
            .unwrap();
        let ph1_sa = match timeout(2_000, rx.recv()).await.unwrap().unwrap() {
            Data::Msg(m, to) => {
                assert_eq!(to, peer1_addr);
                match m.union {
                    Some(rendezvous_message::Union::PunchHole(ph)) => ph.socket_addr,
                    other => panic!("expected PunchHole for peer 1, got {:?}", other),
                }
            }
            other => panic!("unexpected channel data: {:?}", other),
        };

        ws2.send(tungstenite::Message::Binary(make_phr("222222222").into()))
            .await
            .unwrap();
        let ph2_sa = match timeout(2_000, rx.recv()).await.unwrap().unwrap() {
            Data::Msg(m, to) => {
                assert_eq!(to, peer2_addr);
                match m.union {
                    Some(rendezvous_message::Union::PunchHole(ph)) => ph.socket_addr,
                    other => panic!("expected PunchHole for peer 2, got {:?}", other),
                }
            }
            other => panic!("unexpected channel data: {:?}", other),
        };

        let decoded1 = AddrMangle::decode(&ph1_sa);
        let decoded2 = AddrMangle::decode(&ph2_sa);
        assert_eq!(decoded1.ip(), "203.0.113.5".parse::<IpAddr>().unwrap());
        assert_eq!(decoded2.ip(), "203.0.113.5".parse::<IpAddr>().unwrap());
        assert_ne!(
            decoded1.port(),
            0,
            "ws1 forwarded addr must preserve non-zero port"
        );
        assert_ne!(
            decoded2.port(),
            0,
            "ws2 forwarded addr must preserve non-zero port"
        );
        assert_ne!(decoded1, decoded2, "concurrent WS sessions must not collide");

        rs.handle_hole_sent(
            PunchHoleSent {
                socket_addr: ph1_sa,
                id: "111111111".to_owned(),
                relay_server: "relay-for-client-1".to_owned(),
                ..Default::default()
            },
            peer1_addr,
            None,
        )
        .await;
        rs.handle_hole_sent(
            PunchHoleSent {
                socket_addr: ph2_sa,
                id: "222222222".to_owned(),
                relay_server: "relay-for-client-2".to_owned(),
                ..Default::default()
            },
            peer2_addr,
            None,
        )
        .await;

        let recv_relay = |mut ws: tokio_tungstenite::WebSocketStream<
            tokio_tungstenite::MaybeTlsStream<TcpStream>,
        >| async move {
            let frame = timeout(2_000, ws.next())
                .await
                .expect("timed out waiting for PunchHoleResponse")
                .expect("ws stream ended")
                .expect("ws recv error");
            match frame {
                tungstenite::Message::Binary(b) => {
                    let msg = RendezvousMessage::parse_from_bytes(&b).unwrap();
                    match msg.union {
                        Some(rendezvous_message::Union::PunchHoleResponse(resp)) => {
                            resp.relay_server
                        }
                        other => panic!("expected PunchHoleResponse, got {:?}", other),
                    }
                }
                other => panic!("expected binary ws frame, got {:?}", other),
            }
        };

        assert_eq!(recv_relay(ws1).await, "relay-for-client-1");
        assert_eq!(recv_relay(ws2).await, "relay-for-client-2");
        accept_task.await.unwrap();
    }
}
