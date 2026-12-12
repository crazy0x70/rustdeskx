use hbb_common::{
    allow_err, bail,
    bytes::{Bytes, BytesMut},
    bytes_codec::BytesCodec,
    futures_util::{sink::SinkExt, stream::StreamExt},
    log,
    protobuf::Message as _,
    rendezvous_proto::*,
    sleep,
    tcp::listen_any,
    timeout,
    tokio::{
        self,
        io::{AsyncReadExt, AsyncWriteExt},
        net::{
            tcp::{OwnedReadHalf, OwnedWriteHalf},
            TcpListener, TcpStream,
        },
        time::{interval_at, Duration, Instant as TokioInstant},
    },
    tokio_util::codec::Framed,
    ResultType,
};
use once_cell::sync::Lazy;
use std::{
    collections::{HashMap, HashSet},
    io::{Error, Read as _},
    net::SocketAddr,
    path::Path,
    sync::{
        atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering},
        Arc, Mutex as StdMutex, RwLock as StdRwLock,
    },
    time::Instant,
};

const NUM_SHARDS: usize = 64;
const RELAY_BUF_SIZE: usize = 128 * 1024;
const RELAY_SOCKET_BUF_BYTES: usize = 1024 * 1024;
const RELAY_BUF_POOL_MAX: usize = 32;

static RELAY_BUF_POOL: Lazy<StdMutex<Vec<Vec<u8>>>> = Lazy::new(|| {
    let mut pool = Vec::with_capacity(RELAY_BUF_POOL_MAX);
    for _ in 0..8 {
        let mut buf = vec![0u8; RELAY_BUF_SIZE];
        // Pre-touch pages once during pool init so hot relay loops incur zero soft page faults.
        for page in (0..RELAY_BUF_SIZE).step_by(4096) {
            buf[page] = 0;
        }
        pool.push(buf);
    }
    StdMutex::new(pool)
});

struct PooledRelayBuf(Option<Vec<u8>>);

impl PooledRelayBuf {
    #[inline]
    fn acquire() -> Self {
        let buf = RELAY_BUF_POOL
            .lock()
            .unwrap()
            .pop()
            .unwrap_or_else(|| vec![0u8; RELAY_BUF_SIZE]);
        Self(Some(buf))
    }

    #[inline]
    fn as_mut_slice(&mut self) -> &mut [u8] {
        self.0.as_mut().unwrap().as_mut_slice()
    }
}

impl Drop for PooledRelayBuf {
    fn drop(&mut self) {
        if let Some(buf) = self.0.take() {
            let mut pool = RELAY_BUF_POOL.lock().unwrap();
            if pool.len() < RELAY_BUF_POOL_MAX {
                pool.push(buf);
            }
        }
    }
}

#[inline]
fn tune_relay_socket(stream: &TcpStream) {
    let sock = socket2::SockRef::from(stream);
    let _ = sock.set_tcp_nodelay(true);
    let _ = sock.set_send_buffer_size(RELAY_SOCKET_BUF_BYTES);
    let _ = sock.set_recv_buffer_size(RELAY_SOCKET_BUF_BYTES);
}

type Usage = (usize, usize, usize, usize);

#[inline]
fn shard_index_str(s: &str) -> usize {
    let mut hash: u64 = 0xcbf29ce484222325;
    for &b in s.as_bytes() {
        hash ^= b as u64;
        hash = hash.wrapping_mul(0x100000001b3);
    }
    ((hash ^ (hash >> 32)) as usize) & (NUM_SHARDS - 1)
}

/// Lock-free token-pacer rate limiter in bits/sec.
/// `bits_per_sec == 0` disables pacing (zero syscalls / zero contention line-rate fast path).
#[derive(Clone)]
pub struct AtomicRateLimiter {
    bits_per_sec: Arc<AtomicU64>,
    next_available_ns: Arc<AtomicU64>,
    epoch: Instant,
}

impl AtomicRateLimiter {
    pub fn new(bits_per_sec: u64) -> Self {
        Self {
            bits_per_sec: Arc::new(AtomicU64::new(bits_per_sec)),
            next_available_ns: Arc::new(AtomicU64::new(0)),
            epoch: Instant::now(),
        }
    }

    #[inline]
    pub fn set_speed_limit(&self, bits_per_sec: u64) {
        self.bits_per_sec.store(bits_per_sec, Ordering::Relaxed);
    }

    #[inline]
    pub fn is_limited(&self) -> bool {
        self.bits_per_sec.load(Ordering::Relaxed) > 0
    }

    #[inline]
    pub async fn consume(&self, bits: usize) {
        let rate = self.bits_per_sec.load(Ordering::Relaxed);
        if rate == 0 || bits == 0 {
            return;
        }
        let cost_ns = ((bits as u128).saturating_mul(1_000_000_000) / rate as u128) as u64;
        if cost_ns == 0 {
            return;
        }
        let now_ns = self.epoch.elapsed().as_nanos() as u64;
        let mut prev = self.next_available_ns.load(Ordering::Relaxed);
        let slot_ns = loop {
            let start = prev.max(now_ns);
            let next = start.saturating_add(cost_ns);
            match self.next_available_ns.compare_exchange_weak(
                prev,
                next,
                Ordering::Relaxed,
                Ordering::Relaxed,
            ) {
                Ok(_) => break start,
                Err(actual) => prev = actual,
            }
        };
        if slot_ns > now_ns {
            tokio::time::sleep(Duration::from_nanos(slot_ns - now_ns)).await;
        }
    }
}

enum RelayTransport {
    Tcp(Framed<TcpStream, BytesCodec>),
    Ws(tokio_tungstenite::WebSocketStream<TcpStream>),
}

impl RelayTransport {
    async fn recv_handshake_frame(&mut self) -> Option<Result<BytesMut, Error>> {
        match self {
            Self::Tcp(framed) => framed.next().await,
            Self::Ws(ws) => match ws.next().await {
                Some(Ok(tungstenite::Message::Binary(bytes))) => Some(Ok(BytesMut::from(&bytes[..]))),
                Some(Ok(_)) => Some(Ok(BytesMut::new())),
                Some(Err(err)) => Some(Err(Error::new(std::io::ErrorKind::Other, err.to_string()))),
                None => None,
            },
        }
    }

    async fn recv_relay_chunk(&mut self) -> Option<Result<BytesMut, Error>> {
        match self {
            Self::Tcp(framed) => framed.next().await,
            Self::Ws(ws) => match ws.next().await {
                Some(Ok(tungstenite::Message::Binary(bytes))) => Some(Ok(BytesMut::from(&bytes[..]))),
                Some(Ok(_)) => Some(Ok(BytesMut::new())),
                Some(Err(err)) => Some(Err(Error::new(std::io::ErrorKind::Other, err.to_string()))),
                None => None,
            },
        }
    }

    async fn send_relay_chunk(&mut self, bytes: Bytes) -> ResultType<()> {
        match self {
            Self::Tcp(framed) => {
                framed.send(bytes).await?;
                Ok(())
            }
            Self::Ws(ws) => {
                ws.send(tungstenite::Message::Binary(bytes)).await?;
                Ok(())
            }
        }
    }
}

struct PendingPeer {
    token: u64,
    stream: RelayTransport,
    created_at: Instant,
}

static PEERS: Lazy<[StdMutex<HashMap<String, PendingPeer>>; NUM_SHARDS]> =
    Lazy::new(|| std::array::from_fn(|_| StdMutex::new(HashMap::new())));
static USAGE: Lazy<[StdRwLock<HashMap<String, Usage>>; NUM_SHARDS]> =
    Lazy::new(|| std::array::from_fn(|_| StdRwLock::new(HashMap::new())));
static BLACKLIST: Lazy<StdRwLock<HashSet<String>>> = Lazy::new(|| StdRwLock::new(HashSet::new()));
static BLOCKLIST: Lazy<StdRwLock<HashSet<String>>> = Lazy::new(|| StdRwLock::new(HashSet::new()));
static BLACKLIST_LEN: AtomicUsize = AtomicUsize::new(0);
static BLOCKLIST_LEN: AtomicUsize = AtomicUsize::new(0);

static NEXT_PENDING_TOKEN: AtomicU64 = AtomicU64::new(1);
static KEY_REQUIRED: AtomicBool = AtomicBool::new(false);
const PENDING_PEER_TIMEOUT_SECS: u64 = 30;

static DOWNGRADE_THRESHOLD_100: AtomicUsize = AtomicUsize::new(66); // 0.66
static DOWNGRADE_START_CHECK: AtomicUsize = AtomicUsize::new(1_800_000); // in ms
static LIMIT_SPEED: AtomicUsize = AtomicUsize::new(32 * 1024 * 1024); // in bit/s
/// 0 = unlimited line-rate forwarding unless explicitly configured via env or admin command.
static TOTAL_BANDWIDTH: AtomicUsize = AtomicUsize::new(0);
static SINGLE_BANDWIDTH: AtomicUsize = AtomicUsize::new(0);
const BLACKLIST_FILE: &str = "blacklist.txt";
const BLOCKLIST_FILE: &str = "blocklist.txt";

#[inline]
fn is_blocklisted(ip: &str) -> bool {
    if BLOCKLIST_LEN.load(Ordering::Relaxed) == 0 {
        return false;
    }
    BLOCKLIST.read().unwrap().contains(ip)
}

#[inline]
fn is_blacklisted(ip: &str) -> bool {
    if BLACKLIST_LEN.load(Ordering::Relaxed) == 0 {
        return false;
    }
    BLACKLIST.read().unwrap().contains(ip)
}

#[inline]
fn usage_insert(id: &str, value: Usage) {
    USAGE[shard_index_str(id)]
        .write()
        .unwrap()
        .insert(id.to_owned(), value);
}

#[inline]
fn usage_remove(id: &str) {
    USAGE[shard_index_str(id)].write().unwrap().remove(id);
}

fn usage_len() -> usize {
    USAGE.iter().map(|s| s.read().unwrap().len()).sum()
}

fn usage_snapshot() -> Vec<(String, Usage)> {
    let mut out = Vec::new();
    for shard in USAGE.iter() {
        let r = shard.read().unwrap();
        out.extend(r.iter().map(|(k, v)| (k.clone(), *v)));
    }
    out
}

fn parse_ip_list(contents: &str) -> HashSet<String> {
    let mut set = HashSet::new();
    for line in contents.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        if let Some(ip) = trimmed.split_whitespace().next() {
            if !ip.is_empty() {
                set.insert(ip.to_owned());
            }
        }
    }
    set
}

pub fn parse_relay_port(port: &str) -> ResultType<u16> {
    let port: u16 = port.parse()?;
    if !(1..=65533).contains(&port) {
        bail!("Invalid port {port}: expected 1..=65533");
    }
    Ok(port)
}

#[tokio::main(flavor = "multi_thread")]
pub async fn start(port: &str, key: &str) -> ResultType<()> {
    let port = parse_relay_port(port)?;
    let key = get_server_sk(key)?;
    KEY_REQUIRED.store(!key.is_empty(), Ordering::SeqCst);
    if let Ok(mut file) = std::fs::File::open(BLACKLIST_FILE) {
        let mut contents = String::new();
        if file.read_to_string(&mut contents).is_ok() {
            let mut lock = BLACKLIST.write().unwrap();
            lock.extend(parse_ip_list(&contents));
            BLACKLIST_LEN.store(lock.len(), Ordering::Relaxed);
        }
    }
    log::info!(
        "#blacklist({}): {}",
        BLACKLIST_FILE,
        BLACKLIST_LEN.load(Ordering::Relaxed)
    );
    if let Ok(mut file) = std::fs::File::open(BLOCKLIST_FILE) {
        let mut contents = String::new();
        if file.read_to_string(&mut contents).is_ok() {
            let mut lock = BLOCKLIST.write().unwrap();
            lock.extend(parse_ip_list(&contents));
            BLOCKLIST_LEN.store(lock.len(), Ordering::Relaxed);
        }
    }
    log::info!(
        "#blocklist({}): {}",
        BLOCKLIST_FILE,
        BLOCKLIST_LEN.load(Ordering::Relaxed)
    );
    log::info!("Listening on tcp :{}", port);
    let port2 = port + 2;
    log::info!("Listening on websocket :{}", port2);
    let main_task = async move {
        loop {
            log::info!("Start");
            io_loop(listen_any(port).await?, listen_any(port2).await?, &key).await;
        }
    };
    let listen_signal = crate::common::listen_signal();
    tokio::select!(
        res = main_task => res,
        res = listen_signal => res,
    )
}

fn check_params() {
    let tmp = std::env::var("DOWNGRADE_THRESHOLD")
        .map(|x| x.parse::<f64>().unwrap_or(0.))
        .unwrap_or(0.);
    if tmp > 0. {
        DOWNGRADE_THRESHOLD_100.store((tmp * 100.) as _, Ordering::SeqCst);
    }
    log::info!(
        "DOWNGRADE_THRESHOLD: {}",
        DOWNGRADE_THRESHOLD_100.load(Ordering::SeqCst) as f64 / 100.
    );
    let tmp = std::env::var("DOWNGRADE_START_CHECK")
        .map(|x| x.parse::<usize>().unwrap_or(0))
        .unwrap_or(0);
    if tmp > 0 {
        DOWNGRADE_START_CHECK.store(tmp * 1000, Ordering::SeqCst);
    }
    log::info!(
        "DOWNGRADE_START_CHECK: {}s",
        DOWNGRADE_START_CHECK.load(Ordering::SeqCst) / 1000
    );
    let tmp = std::env::var("LIMIT_SPEED")
        .map(|x| x.parse::<f64>().unwrap_or(0.))
        .unwrap_or(0.);
    if tmp > 0. {
        LIMIT_SPEED.store((tmp * 1024. * 1024.) as usize, Ordering::SeqCst);
    }
    log::info!(
        "LIMIT_SPEED: {}Mb/s",
        LIMIT_SPEED.load(Ordering::SeqCst) as f64 / 1024. / 1024.
    );
    let tmp = std::env::var("TOTAL_BANDWIDTH")
        .map(|x| x.parse::<f64>().unwrap_or(0.))
        .unwrap_or(0.);
    if tmp > 0. {
        TOTAL_BANDWIDTH.store((tmp * 1024. * 1024.) as usize, Ordering::SeqCst);
    }
    log::info!(
        "TOTAL_BANDWIDTH: {}Mb/s",
        TOTAL_BANDWIDTH.load(Ordering::SeqCst) as f64 / 1024. / 1024.
    );
    let tmp = std::env::var("SINGLE_BANDWIDTH")
        .map(|x| x.parse::<f64>().unwrap_or(0.))
        .unwrap_or(0.);
    if tmp > 0. {
        SINGLE_BANDWIDTH.store((tmp * 1024. * 1024.) as usize, Ordering::SeqCst);
    }
    log::info!(
        "SINGLE_BANDWIDTH: {}Mb/s",
        SINGLE_BANDWIDTH.load(Ordering::SeqCst) as f64 / 1024. / 1024.
    );
}

async fn check_cmd(cmd: &str, limiter: AtomicRateLimiter) -> String {
    use std::fmt::Write;

    let mut res = "".to_owned();
    let mut fds = cmd.trim().split(' ');
    match fds.next() {
        Some("h") => {
            res = format!(
                "{}\n{}\n{}\n{}\n{}\n{}\n{}\n{}\n{}\n{}\n{}\n{}\n{}\n",
                "status(st)",
                "blacklist-add(ba) <ip>",
                "blacklist-remove(br) <ip>",
                "blacklist(b) <ip>",
                "blocklist-add(Ba) <ip>",
                "blocklist-remove(Br) <ip>",
                "blocklist(B) <ip>",
                "downgrade-threshold(dt) [value]",
                "downgrade-start-check(t) [value(second)]",
                "limit-speed(ls) [value(Mb/s)]",
                "total-bandwidth(tb) [value(Mb/s)]",
                "single-bandwidth(sb) [value(Mb/s)]",
                "usage(u)"
            )
        }
        Some("status" | "st") => {
            let active_sessions = usage_len();
            let mut pending_pairs = 0usize;
            for shard in PEERS.iter() {
                let mut peers = shard.lock().unwrap();
                peers.retain(|_, p| p.created_at.elapsed().as_secs() < PENDING_PEER_TIMEOUT_SECS);
                pending_pairs += peers.len();
            }
            let _ = writeln!(res, "active_sessions: {}", active_sessions);
            let _ = writeln!(res, "pending_pairs: {}", pending_pairs);
            let _ = writeln!(res, "key_required: {}", KEY_REQUIRED.load(Ordering::SeqCst));
        }
        Some("blacklist-add" | "ba") => {
            if let Some(ip) = fds.next() {
                let mut lock = BLACKLIST.write().unwrap();
                for ip in ip.split('|') {
                    lock.insert(ip.to_owned());
                }
                BLACKLIST_LEN.store(lock.len(), Ordering::Relaxed);
            }
        }
        Some("blacklist-remove" | "br") => {
            if let Some(ip) = fds.next() {
                let mut lock = BLACKLIST.write().unwrap();
                if ip == "all" {
                    lock.clear();
                } else {
                    for ip in ip.split('|') {
                        lock.remove(ip);
                    }
                }
                BLACKLIST_LEN.store(lock.len(), Ordering::Relaxed);
            }
        }
        Some("blacklist" | "b") => {
            if let Some(ip) = fds.next() {
                res = format!("{}\n", BLACKLIST.read().unwrap().contains(ip));
            } else {
                for ip in BLACKLIST.read().unwrap().iter() {
                    let _ = writeln!(res, "{ip}");
                }
            }
        }
        Some("blocklist-add" | "Ba") => {
            if let Some(ip) = fds.next() {
                let mut lock = BLOCKLIST.write().unwrap();
                for ip in ip.split('|') {
                    lock.insert(ip.to_owned());
                }
                BLOCKLIST_LEN.store(lock.len(), Ordering::Relaxed);
            }
        }
        Some("blocklist-remove" | "Br") => {
            if let Some(ip) = fds.next() {
                let mut lock = BLOCKLIST.write().unwrap();
                if ip == "all" {
                    lock.clear();
                } else {
                    for ip in ip.split('|') {
                        lock.remove(ip);
                    }
                }
                BLOCKLIST_LEN.store(lock.len(), Ordering::Relaxed);
            }
        }
        Some("blocklist" | "B") => {
            if let Some(ip) = fds.next() {
                res = format!("{}\n", BLOCKLIST.read().unwrap().contains(ip));
            } else {
                for ip in BLOCKLIST.read().unwrap().iter() {
                    let _ = writeln!(res, "{ip}");
                }
            }
        }
        Some("downgrade-threshold" | "dt") => {
            if let Some(v) = fds.next() {
                if let Ok(v) = v.parse::<f64>() {
                    if v > 0. {
                        DOWNGRADE_THRESHOLD_100.store((v * 100.) as _, Ordering::SeqCst);
                    }
                }
            } else {
                res = format!(
                    "{}\n",
                    DOWNGRADE_THRESHOLD_100.load(Ordering::SeqCst) as f64 / 100.
                );
            }
        }
        Some("downgrade-start-check" | "t") => {
            if let Some(v) = fds.next() {
                if let Ok(v) = v.parse::<usize>() {
                    if v > 0 {
                        DOWNGRADE_START_CHECK.store(v * 1000, Ordering::SeqCst);
                    }
                }
            } else {
                res = format!("{}s\n", DOWNGRADE_START_CHECK.load(Ordering::SeqCst) / 1000);
            }
        }
        Some("limit-speed" | "ls") => {
            if let Some(v) = fds.next() {
                if let Ok(v) = v.parse::<f64>() {
                    if v > 0. {
                        LIMIT_SPEED.store((v * 1024. * 1024.) as _, Ordering::SeqCst);
                    }
                }
            } else {
                res = format!(
                    "{}Mb/s\n",
                    LIMIT_SPEED.load(Ordering::SeqCst) as f64 / 1024. / 1024.
                );
            }
        }
        Some("total-bandwidth" | "tb") => {
            if let Some(v) = fds.next() {
                if let Ok(v) = v.parse::<f64>() {
                    if v >= 0. {
                        let bps = (v * 1024. * 1024.) as usize;
                        TOTAL_BANDWIDTH.store(bps, Ordering::SeqCst);
                        limiter.set_speed_limit(bps as u64);
                    }
                }
            } else {
                res = format!(
                    "{}Mb/s\n",
                    TOTAL_BANDWIDTH.load(Ordering::SeqCst) as f64 / 1024. / 1024.
                );
            }
        }
        Some("single-bandwidth" | "sb") => {
            if let Some(v) = fds.next() {
                if let Ok(v) = v.parse::<f64>() {
                    if v >= 0. {
                        SINGLE_BANDWIDTH.store((v * 1024. * 1024.) as _, Ordering::SeqCst);
                    }
                }
            } else {
                res = format!(
                    "{}Mb/s\n",
                    SINGLE_BANDWIDTH.load(Ordering::SeqCst) as f64 / 1024. / 1024.
                );
            }
        }
        Some("usage" | "u") => {
            let mut tmp = usage_snapshot();
            tmp.sort_by(|a, b| ((b.1).1).cmp(&(a.1).1));
            for (ip, (elapsed, total, highest, speed)) in tmp {
                if elapsed == 0 {
                    continue;
                }
                let _ = writeln!(
                    res,
                    "{}: {}s {:.2}MB {}kb/s {}kb/s {}kb/s",
                    ip,
                    elapsed / 1000,
                    total as f64 / 1024. / 1024. / 8.,
                    highest,
                    total / elapsed,
                    speed
                );
            }
        }
        _ => {}
    }
    res
}

async fn io_loop(listener: TcpListener, listener2: TcpListener, key: &str) {
    check_params();
    Lazy::force(&RELAY_BUF_POOL);
    let limiter = AtomicRateLimiter::new(TOTAL_BANDWIDTH.load(Ordering::SeqCst) as u64);
    loop {
        tokio::select! {
            res = listener.accept() => {
                match res {
                    Ok((stream, addr)) => {
                        stream.set_nodelay(true).ok();
                        handle_connection(stream, addr, &limiter, key, false).await;
                    }
                    Err(err) => {
                        log::error!("listener.accept failed: {}", err);
                        break;
                    }
                }
            }
            res = listener2.accept() => {
                match res {
                    Ok((stream, addr)) => {
                        stream.set_nodelay(true).ok();
                        handle_connection(stream, addr, &limiter, key, true).await;
                    }
                    Err(err) => {
                        log::error!("listener2.accept failed: {}", err);
                        break;
                    }
                }
            }
        }
    }
}

async fn handle_connection(
    stream: TcpStream,
    addr: SocketAddr,
    limiter: &AtomicRateLimiter,
    key: &str,
    ws: bool,
) {
    let ip = hbb_common::try_into_v4(addr).ip();
    if !ws && ip.is_loopback() {
        let limiter = limiter.clone();
        tokio::spawn(async move {
            let mut stream = stream;
            let mut buffer = [0; 1024];
            if let Ok(Ok(n)) = timeout(1000, stream.read(&mut buffer[..])).await {
                if let Ok(data) = std::str::from_utf8(&buffer[..n]) {
                    let res = check_cmd(data, limiter).await;
                    stream.write(res.as_bytes()).await.ok();
                }
            }
        });
        return;
    }
    if BLOCKLIST_LEN.load(Ordering::Relaxed) > 0 {
        let ip_s = ip.to_string();
        if is_blocklisted(&ip_s) {
            log::info!("{} blocked", ip_s);
            return;
        }
    }
    let key = key.to_owned();
    let limiter = limiter.clone();
    tokio::spawn(async move {
        allow_err!(make_pair(stream, addr, &key, limiter, ws).await);
    });
}

pub async fn accept_pair_for_bench(
    stream: TcpStream,
    addr: SocketAddr,
    key: &str,
    limiter: AtomicRateLimiter,
    ws: bool,
) -> ResultType<()> {
    make_pair(stream, addr, key, limiter, ws).await
}

pub fn new_total_limiter_for_bench() -> AtomicRateLimiter {
    Lazy::force(&RELAY_BUF_POOL);
    AtomicRateLimiter::new(TOTAL_BANDWIDTH.load(Ordering::SeqCst) as u64)
}

async fn make_pair(
    stream: TcpStream,
    mut addr: SocketAddr,
    key: &str,
    limiter: AtomicRateLimiter,
    ws: bool,
) -> ResultType<()> {
    tune_relay_socket(&stream);
    let transport = if ws {
        use tokio_tungstenite::tungstenite::handshake::server::{Request, Response};
        let callback = |req: &Request, response: Response| {
            let headers = req.headers();
            let real_ip = headers
                .get("X-Real-IP")
                .or_else(|| headers.get("X-Forwarded-For"))
                .and_then(|header_value| header_value.to_str().ok());
            if let Some(ip) = real_ip.and_then(crate::common::parse_forwarded_ip) {
                addr = SocketAddr::new(ip, addr.port());
            }
            Ok(response)
        };
        let ws_stream = tokio_tungstenite::accept_hdr_async(stream, callback).await?;
        RelayTransport::Ws(ws_stream)
    } else {
        RelayTransport::Tcp(Framed::new(stream, BytesCodec::new()))
    };
    make_pair_transport(transport, addr, key, limiter).await;
    Ok(())
}

async fn make_pair_transport(
    mut stream: RelayTransport,
    addr: SocketAddr,
    key: &str,
    limiter: AtomicRateLimiter,
) {
    if let Ok(Some(Ok(bytes))) = timeout(30_000, stream.recv_handshake_frame()).await {
        if let Ok(msg_in) = RendezvousMessage::parse_from_bytes(&bytes) {
            if let Some(rendezvous_message::Union::RequestRelay(rf)) = msg_in.union {
                if !key.is_empty() && rf.licence_key != key {
                    log::warn!("Relay authentication failed from {} - invalid key", addr);
                    return;
                }
                if !rf.uuid.is_empty() {
                    let shard_idx = shard_index_str(&rf.uuid);
                    let paired_or_token = {
                        let mut peers = PEERS[shard_idx].lock().unwrap();
                        if let Some(pending) = peers.remove(&rf.uuid) {
                            if pending.created_at.elapsed().as_secs() < PENDING_PEER_TIMEOUT_SECS {
                                Ok((stream, pending.stream))
                            } else {
                                let token = NEXT_PENDING_TOKEN.fetch_add(1, Ordering::Relaxed);
                                peers.insert(
                                    rf.uuid.clone(),
                                    PendingPeer {
                                        token,
                                        stream,
                                        created_at: Instant::now(),
                                    },
                                );
                                Err(token)
                            }
                        } else {
                            let token = NEXT_PENDING_TOKEN.fetch_add(1, Ordering::Relaxed);
                            peers.insert(
                                rf.uuid.clone(),
                                PendingPeer {
                                    token,
                                    stream,
                                    created_at: Instant::now(),
                                },
                            );
                            Err(token)
                        }
                    };
                    match paired_or_token {
                        Ok((stream_a, stream_b)) => {
                            log::debug!("Relayrequest {} from {} got paired", rf.uuid, addr);
                            let id = addr.to_string();
                            usage_insert(&id, Default::default());
                            let res = match (stream_a, stream_b) {
                                (RelayTransport::Tcp(fa), RelayTransport::Tcp(fb)) => {
                                    relay_raw_tcp(addr, fa, fb, limiter, &id).await
                                }
                                (mut a, mut b) => {
                                    if let RelayTransport::Tcp(ref mut f) = a {
                                        f.codec_mut().set_raw();
                                    }
                                    if let RelayTransport::Tcp(ref mut f) = b {
                                        f.codec_mut().set_raw();
                                    }
                                    relay_framed(addr, &mut a, &mut b, limiter, &id).await
                                }
                            };
                            if let Err(err) = res {
                                log::debug!("Relay of {} closed: {}", addr, err);
                            } else {
                                log::debug!("Relay of {} closed", addr);
                            }
                            usage_remove(&id);
                        }
                        Err(token) => {
                            log::debug!("New relay request {} from {}", rf.uuid, addr);
                            sleep(PENDING_PEER_TIMEOUT_SECS as f32).await;
                            let mut peers = PEERS[shard_idx].lock().unwrap();
                            if peers.get(&rf.uuid).map(|p| p.token) == Some(token) {
                                peers.remove(&rf.uuid);
                            }
                        }
                    }
                }
            }
        }
    }
}

async fn pump_tcp_direction(
    mut reader: OwnedReadHalf,
    mut writer: OwnedWriteHalf,
    initial_tail: BytesMut,
    total_limiter: AtomicRateLimiter,
    single_limiter: AtomicRateLimiter,
    blacklist_limiter: AtomicRateLimiter,
    throttled: Arc<AtomicBool>,
    bytes_window: Arc<AtomicUsize>,
    activity_gen: Arc<AtomicU64>,
) -> std::io::Result<()> {
    // Flush any bytes already read into Framed::read_buf during RequestRelay handshake.
    if !initial_tail.is_empty() {
        let nb = initial_tail.len() * 8;
        if throttled.load(Ordering::Relaxed) {
            blacklist_limiter.consume(nb).await;
        } else if single_limiter.is_limited() {
            single_limiter.consume(nb).await;
        }
        if total_limiter.is_limited() {
            total_limiter.consume(nb).await;
        }
        writer.write_all(&initial_tail).await?;
        bytes_window.fetch_add(initial_tail.len(), Ordering::Relaxed);
        activity_gen.fetch_add(1, Ordering::Relaxed);
    }

    // Wait for first readable byte before acquiring a pooled 256 KiB buffer so idle reverse
    // directions allocate and touch zero memory.
    reader.readable().await?;
    let mut pooled = PooledRelayBuf::acquire();
    let buf = pooled.as_mut_slice();
    let has_static_limit = single_limiter.is_limited() || total_limiter.is_limited();
    loop {
        let n = reader.read(buf).await?;
        if n == 0 {
            let _ = writer.shutdown().await;
            return Ok(());
        }
        if has_static_limit || throttled.load(Ordering::Relaxed) {
            if throttled.load(Ordering::Relaxed) {
                blacklist_limiter.consume(n * 8).await;
            } else if single_limiter.is_limited() {
                single_limiter.consume(n * 8).await;
            }
            if total_limiter.is_limited() {
                total_limiter.consume(n * 8).await;
            }
        }
        writer.write_all(&buf[..n]).await?;
        bytes_window.fetch_add(n, Ordering::Relaxed);
        activity_gen.fetch_add(1, Ordering::Relaxed);
    }
}

async fn relay_raw_tcp(
    addr: SocketAddr,
    framed_a: Framed<TcpStream, BytesCodec>,
    framed_b: Framed<TcpStream, BytesCodec>,
    total_limiter: AtomicRateLimiter,
    id: &str,
) -> ResultType<()> {
    let parts_a = framed_a.into_parts();
    let parts_b = framed_b.into_parts();
    let (read_a, write_a) = parts_a.io.into_split();
    let (read_b, write_b) = parts_b.io.into_split();

    let sb = SINGLE_BANDWIDTH.load(Ordering::Relaxed) as u64;
    let single_limiter = AtomicRateLimiter::new(sb);
    let blacklist_limiter = AtomicRateLimiter::new(LIMIT_SPEED.load(Ordering::Relaxed) as u64);
    let throttled = Arc::new(AtomicBool::new(false));
    let bytes_window = Arc::new(AtomicUsize::new(0));
    let activity_gen = Arc::new(AtomicU64::new(0));

    let mut pump_ab = tokio::spawn(pump_tcp_direction(
        read_a,
        write_b,
        parts_a.read_buf,
        total_limiter.clone(),
        single_limiter.clone(),
        blacklist_limiter.clone(),
        throttled.clone(),
        bytes_window.clone(),
        activity_gen.clone(),
    ));
    let mut pump_ba = tokio::spawn(pump_tcp_direction(
        read_b,
        write_a,
        parts_b.read_buf,
        total_limiter,
        single_limiter,
        blacklist_limiter,
        throttled.clone(),
        bytes_window.clone(),
        activity_gen.clone(),
    ));

    let ip_str = if BLOCKLIST_LEN.load(Ordering::Relaxed) > 0
        || BLACKLIST_LEN.load(Ordering::Relaxed) > 0
    {
        Some(addr.ip().to_string())
    } else {
        None
    };
    let mut ip_cached = ip_str;
    let downgrade_threshold = if sb > 0 {
        (sb as f64 * DOWNGRADE_THRESHOLD_100.load(Ordering::Relaxed) as f64 / 100. / 1000.) as usize
    } else {
        0
    };
    let mut elapsed_ms = 0usize;
    let mut total_bits = 0usize;
    let mut highest_s = 0usize;
    let mut downgrade = false;
    let mut last_gen = 0u64;
    let mut idle_secs = 0u64;
    let mut ab_done = false;
    let mut ba_done = false;
    let mut last_tick = Instant::now();
    let mut monitor = interval_at(
        TokioInstant::now() + Duration::from_secs(1),
        Duration::from_secs(1),
    );

    loop {
        if ab_done && ba_done {
            return Ok(());
        }
        tokio::select! {
            res = &mut pump_ab, if !ab_done => {
                ab_done = true;
                match res {
                    Ok(Ok(())) => {}
                    Ok(Err(e)) => {
                        pump_ba.abort();
                        return Err(e.into());
                    }
                    Err(e) => {
                        pump_ba.abort();
                        return Err(e.into());
                    }
                }
            }
            res = &mut pump_ba, if !ba_done => {
                ba_done = true;
                match res {
                    Ok(Ok(())) => {}
                    Ok(Err(e)) => {
                        pump_ab.abort();
                        return Err(e.into());
                    }
                    Err(e) => {
                        pump_ab.abort();
                        return Err(e.into());
                    }
                }
            }
            _ = monitor.tick() => {
                let gen = activity_gen.load(Ordering::Relaxed);
                if gen == last_gen {
                    idle_secs += 1;
                    if idle_secs > 30 {
                        pump_ab.abort();
                        pump_ba.abort();
                        bail!("Timeout");
                    }
                } else {
                    last_gen = gen;
                    idle_secs = 0;
                }
                if BLOCKLIST_LEN.load(Ordering::Relaxed) > 0 {
                    let ip = ip_cached.get_or_insert_with(|| addr.ip().to_string());
                    if is_blocklisted(ip) {
                        log::info!("{} blocked", ip);
                        pump_ab.abort();
                        pump_ba.abort();
                        return Ok(());
                    }
                }
                let blacked = if BLACKLIST_LEN.load(Ordering::Relaxed) > 0 {
                    let ip = ip_cached.get_or_insert_with(|| addr.ip().to_string());
                    is_blacklisted(ip)
                } else {
                    false
                };
                let n = last_tick.elapsed().as_millis().max(1) as usize;
                last_tick = Instant::now();
                let window_bits = bytes_window.swap(0, Ordering::Relaxed) * 8;
                total_bits += window_bits;
                let speed = window_bits / n;
                if speed > highest_s {
                    highest_s = speed;
                }
                elapsed_ms += n;
                usage_insert(id, (elapsed_ms, total_bits, highest_s, speed));
                if downgrade_threshold > 0
                    && elapsed_ms > DOWNGRADE_START_CHECK.load(Ordering::Relaxed)
                    && !downgrade
                    && total_bits > elapsed_ms * downgrade_threshold
                {
                    downgrade = true;
                    log::info!(
                        "Downgrade {}, exceed downgrade threshold {}bit/ms in {}ms",
                        id,
                        downgrade_threshold,
                        elapsed_ms
                    );
                }
                throttled.store(blacked || downgrade, Ordering::Relaxed);
            }
        }
    }
}

async fn relay_framed(
    addr: SocketAddr,
    stream: &mut RelayTransport,
    peer: &mut RelayTransport,
    total_limiter: AtomicRateLimiter,
    id: &str,
) -> ResultType<()> {
    let ip = addr.ip().to_string();
    let mut tm = Instant::now();
    let mut elapsed = 0usize;
    let mut total = 0usize;
    let mut total_s = 0usize;
    let mut highest_s = 0usize;
    let mut downgrade = false;
    let mut blacked = false;
    let sb = SINGLE_BANDWIDTH.load(Ordering::Relaxed) as u64;
    let limiter = AtomicRateLimiter::new(sb);
    let blacklist_limiter = AtomicRateLimiter::new(LIMIT_SPEED.load(Ordering::Relaxed) as u64);
    let downgrade_threshold = if sb > 0 {
        (sb as f64 * DOWNGRADE_THRESHOLD_100.load(Ordering::Relaxed) as f64 / 100. / 1000.) as usize
    } else {
        0
    };
    let mut timer = interval_at(
        TokioInstant::now() + Duration::from_secs(3),
        Duration::from_secs(3),
    );
    let mut last_recv_time = Instant::now();
    loop {
        tokio::select! {
            res = peer.recv_relay_chunk() => {
                if let Some(Ok(bytes)) = res {
                    last_recv_time = Instant::now();
                    let nb = bytes.len() * 8;
                    if blacked || downgrade {
                        blacklist_limiter.consume(nb).await;
                    } else if limiter.is_limited() {
                        limiter.consume(nb).await;
                    }
                    if total_limiter.is_limited() {
                        total_limiter.consume(nb).await;
                    }
                    total += nb;
                    total_s += nb;
                    if !bytes.is_empty() {
                        stream.send_relay_chunk(bytes.into()).await?;
                    }
                } else {
                    break;
                }
            },
            res = stream.recv_relay_chunk() => {
                if let Some(Ok(bytes)) = res {
                    last_recv_time = Instant::now();
                    let nb = bytes.len() * 8;
                    if blacked || downgrade {
                        blacklist_limiter.consume(nb).await;
                    } else if limiter.is_limited() {
                        limiter.consume(nb).await;
                    }
                    if total_limiter.is_limited() {
                        total_limiter.consume(nb).await;
                    }
                    total += nb;
                    total_s += nb;
                    if !bytes.is_empty() {
                        peer.send_relay_chunk(bytes.into()).await?;
                    }
                } else {
                    break;
                }
            },
            _ = timer.tick() => {
                if last_recv_time.elapsed().as_secs() > 30 {
                    bail!("Timeout");
                }
            }
        }

        let n = tm.elapsed().as_millis() as usize;
        if n >= 1_000 {
            if is_blocklisted(&ip) {
                log::info!("{} blocked", ip);
                break;
            }
            blacked = is_blacklisted(&ip);
            tm = Instant::now();
            let speed = total_s / n;
            if speed > highest_s {
                highest_s = speed;
            }
            elapsed += n;
            usage_insert(id, (elapsed, total, highest_s, speed));
            total_s = 0;
            if downgrade_threshold > 0
                && elapsed > DOWNGRADE_START_CHECK.load(Ordering::Relaxed)
                && !downgrade
                && total > elapsed * downgrade_threshold
            {
                downgrade = true;
                log::info!(
                    "Downgrade {}, exceed downgrade threshold {}bit/ms in {}ms",
                    id,
                    downgrade_threshold,
                    elapsed
                );
            }
        }
    }
    Ok(())
}

fn get_server_sk(key: &str) -> ResultType<String> {
    let (resolved, _) = crate::common::resolve_server_key_in_dir(Path::new("."), key, 300, false)?;
    Ok(resolved)
}

#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;

    proptest! {
        #[test]
        fn prop_parse_ip_list_ignores_comments_and_blanks(
            ips in proptest::collection::vec(
                prop_oneof![
                    any::<[u8; 4]>().prop_map(|o| std::net::Ipv4Addr::from(o).to_string()),
                    any::<[u16; 8]>().prop_map(|o| std::net::Ipv6Addr::from(o).to_string()),
                ],
                0..16,
            ),
            comments in proptest::collection::vec("#[a-zA-Z0-9 .:-]{0,24}", 0..8),
        ) {
            let mut lines = Vec::new();
            for c in &comments {
                lines.push(format!("  {c}  "));
                lines.push("   ".to_string());
            }
            for ip in &ips {
                lines.push(format!("  {ip} extra-comment"));
            }
            let parsed = parse_ip_list(&lines.join("\n"));
            for ip in &ips {
                prop_assert!(parsed.contains(ip));
            }
            prop_assert!(!parsed.contains(""));
            prop_assert!(parsed.iter().all(|e| !e.starts_with('#')));
        }

        #[test]
        fn prop_parse_relay_port_exact_bounds(port in any::<i32>()) {
            let raw = port.to_string();
            let res = parse_relay_port(&raw);
            if (1..=65533).contains(&port) {
                let p = res.unwrap();
                prop_assert_eq!(p, port as u16);
                prop_assert!(p.checked_add(2).is_some());
            } else {
                prop_assert!(res.is_err());
            }
        }
    }

    #[tokio::test]
    async fn test_relay_status_command() {
        KEY_REQUIRED.store(true, Ordering::SeqCst);
        let limiter = AtomicRateLimiter::new(TOTAL_BANDWIDTH.load(Ordering::SeqCst) as u64);
        let status = check_cmd("st", limiter).await;
        assert!(status.contains("active_sessions:"));
        assert!(status.contains("pending_pairs:"));
        assert!(status.contains("key_required: true"));
    }

    #[tokio::test]
    async fn test_ws_forwarded_ip_preserves_port_and_isolates_usage_sessions() {
        use tokio_tungstenite::tungstenite::client::IntoClientRequest;

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let listen_addr = listener.local_addr().unwrap();
        let limiter = AtomicRateLimiter::new(TOTAL_BANDWIDTH.load(Ordering::SeqCst) as u64);
        let accept_task = tokio::spawn(async move {
            for _ in 0..4 {
                let (stream, addr) = listener.accept().await.unwrap();
                let lim = limiter.clone();
                tokio::spawn(async move {
                    let _ = make_pair(stream, addr, "relay-key", lim, true).await;
                });
            }
        });

        let connect_ws = || async move {
            let mut req = format!("ws://{listen_addr}/").into_client_request().unwrap();
            req.headers_mut()
                .insert("X-Real-IP", "203.0.113.9".parse().unwrap());
            let (ws, _) = tokio_tungstenite::connect_async(req).await.unwrap();
            ws
        };

        let make_req_relay = |uuid: &str| {
            let mut m = RendezvousMessage::new();
            m.set_request_relay(RequestRelay {
                licence_key: "relay-key".to_owned(),
                uuid: uuid.to_owned(),
                ..Default::default()
            });
            m.write_to_bytes().unwrap()
        };

        let mut ws_a1 = connect_ws().await;
        let mut ws_a2 = connect_ws().await;
        ws_a1
            .send(tungstenite::Message::Binary(
                make_req_relay("ws-pair-a").into(),
            ))
            .await
            .unwrap();
        ws_a2
            .send(tungstenite::Message::Binary(
                make_req_relay("ws-pair-a").into(),
            ))
            .await
            .unwrap();

        let mut ws_b1 = connect_ws().await;
        let mut ws_b2 = connect_ws().await;
        ws_b1
            .send(tungstenite::Message::Binary(
                make_req_relay("ws-pair-b").into(),
            ))
            .await
            .unwrap();
        ws_b2
            .send(tungstenite::Message::Binary(
                make_req_relay("ws-pair-b").into(),
            ))
            .await
            .unwrap();

        ws_a1
            .send(tungstenite::Message::Binary(Bytes::from_static(b"ping-a")))
            .await
            .unwrap();
        let got_a = timeout(2_000, ws_a2.next())
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        assert_eq!(
            got_a,
            tungstenite::Message::Binary(Bytes::from_static(b"ping-a"))
        );

        ws_b1
            .send(tungstenite::Message::Binary(Bytes::from_static(b"ping-b")))
            .await
            .unwrap();
        let got_b = timeout(2_000, ws_b2.next())
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        assert_eq!(
            got_b,
            tungstenite::Message::Binary(Bytes::from_static(b"ping-b"))
        );

        let keys_both: Vec<String> = usage_snapshot()
            .into_iter()
            .map(|(k, _)| k)
            .filter(|k| k.starts_with("203.0.113.9:"))
            .collect();
        assert_eq!(
            keys_both.len(),
            2,
            "concurrent WS relay sessions with identical X-Real-IP must have distinct USAGE keys, got {:?}",
            keys_both
        );
        assert!(
            keys_both.iter().all(|k| !k.ends_with(":0")),
            "WS USAGE keys must preserve non-zero port, got {:?}",
            keys_both
        );

        drop(ws_a1);
        drop(ws_a2);
        let mut remaining = keys_both.len();
        for _ in 0..40 {
            remaining = usage_snapshot()
                .into_iter()
                .filter(|(k, _)| k.starts_with("203.0.113.9:"))
                .count();
            if remaining == 1 {
                break;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        assert_eq!(
            remaining, 1,
            "closing one WS session must not remove another active WS session's USAGE entry"
        );

        ws_b1
            .send(tungstenite::Message::Binary(Bytes::from_static(b"still-up")))
            .await
            .unwrap();
        let got_b2 = timeout(2_000, ws_b2.next())
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        assert_eq!(
            got_b2,
            tungstenite::Message::Binary(Bytes::from_static(b"still-up"))
        );

        drop(ws_b1);
        drop(ws_b2);
        for _ in 0..40 {
            if usage_snapshot()
                .into_iter()
                .all(|(k, _)| !k.starts_with("203.0.113.9:"))
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        assert!(usage_snapshot()
            .into_iter()
            .all(|(k, _)| !k.starts_with("203.0.113.9:")));
        accept_task.await.unwrap();
    }

    #[tokio::test]
    async fn behavioral_raw_tcp_relay_preserves_pipelined_tail_and_exact_bytes() {
        use hbb_common::tokio_util::codec::Encoder as _;

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let listen_addr = listener.local_addr().unwrap();
        let limiter = AtomicRateLimiter::new(0);
        let accept_task = tokio::spawn(async move {
            for _ in 0..2 {
                let (stream, addr) = listener.accept().await.unwrap();
                let lim = limiter.clone();
                tokio::spawn(async move {
                    let _ = make_pair(stream, addr, "tcp-relay-key", lim, false).await;
                });
            }
        });

        let make_framed_req = |uuid: &str| {
            let mut m = RendezvousMessage::new();
            m.set_request_relay(RequestRelay {
                licence_key: "tcp-relay-key".to_owned(),
                uuid: uuid.to_owned(),
                ..Default::default()
            });
            let mut buf = BytesMut::new();
            BytesCodec::new()
                .encode(Bytes::from(m.write_to_bytes().unwrap()), &mut buf)
                .unwrap();
            buf
        };

        let mut c1 = TcpStream::connect(listen_addr).await.unwrap();
        let mut c2 = TcpStream::connect(listen_addr).await.unwrap();

        // Pipeline payload immediately after RequestRelay in the SAME TCP write to verify tail flushing!
        let mut req1 = make_framed_req("tcp-tail-pair");
        let payload_ab: Vec<u8> = (0..(96 * 1024)).map(|i| ((i * 31) & 0xFF) as u8).collect();
        req1.extend_from_slice(&payload_ab[..4096]);
        c1.write_all(&req1).await.unwrap();

        let mut req2 = make_framed_req("tcp-tail-pair");
        let payload_ba: Vec<u8> = (0..(64 * 1024)).map(|i| ((i * 17 + 5) & 0xFF) as u8).collect();
        req2.extend_from_slice(&payload_ba[..2048]);
        c2.write_all(&req2).await.unwrap();

        let t1 = tokio::spawn(async move {
            c1.write_all(&payload_ab[4096..]).await.unwrap();
            c1.shutdown().await.unwrap();
            let mut got = Vec::new();
            c1.read_to_end(&mut got).await.unwrap();
            got
        });
        let t2 = tokio::spawn(async move {
            c2.write_all(&payload_ba[2048..]).await.unwrap();
            c2.shutdown().await.unwrap();
            let mut got = Vec::new();
            c2.read_to_end(&mut got).await.unwrap();
            got
        });

        let got_at_c1 = t1.await.unwrap();
        let got_at_c2 = t2.await.unwrap();
        let exp_ab: Vec<u8> = (0..(96 * 1024)).map(|i| ((i * 31) & 0xFF) as u8).collect();
        let exp_ba: Vec<u8> = (0..(64 * 1024)).map(|i| ((i * 17 + 5) & 0xFF) as u8).collect();
        assert_eq!(got_at_c2, exp_ab);
        assert_eq!(got_at_c1, exp_ba);
        accept_task.await.unwrap();
    }
}
