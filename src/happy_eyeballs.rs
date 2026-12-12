use hbb_common::{
    bail,
    config::Config,
    futures::future::{select_ok, FutureExt},
    log,
    socket_client::{self, IsResolvedSocketAddr},
    timeout,
    tokio::{
        self,
        net::{lookup_host, TcpSocket, TcpStream, ToSocketAddrs},
        sync::Notify,
    },
    tokio_socks::IntoTargetAddr,
    webrtc::is_webrtc_endpoint,
    websocket::{check_ws, is_ws_endpoint},
    ResultType, Stream,
};
use std::{
    fmt::Display,
    future::Future,
    net::SocketAddr,
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc,
    },
    time::{Duration, Instant},
};

pub const RACE_CONCURRENCY: usize = 8;
pub const FAST_RTT_THRESHOLD: Duration = Duration::from_millis(15);
pub const MAX_ECMP_RETRY_RTT: Duration = Duration::from_millis(120);
pub const DUAL_STACK_DELAY: Duration = Duration::from_millis(250);

fn abort_stream(stream: TcpStream) {
    // RST frees the remote unauthorized slot immediately without lingering in TIME_WAIT.
    #[allow(deprecated)]
    let _ = stream.set_linger(Some(Duration::ZERO));
    drop(stream);
}

fn interleave_addrs(addrs: &[SocketAddr]) -> Vec<SocketAddr> {
    let Some(&first) = addrs.first() else {
        return Vec::new();
    };
    let primary_v4 = first.is_ipv4();
    let (primary, secondary): (Vec<SocketAddr>, Vec<SocketAddr>) =
        addrs.iter().copied().partition(|a| a.is_ipv4() == primary_v4);
    let mut out = Vec::with_capacity(addrs.len());
    let mut p = primary.into_iter();
    let mut s = secondary.into_iter();
    loop {
        match (p.next(), s.next()) {
            (Some(a), Some(b)) => {
                out.push(a);
                out.push(b);
            }
            (Some(a), None) => out.push(a),
            (None, Some(b)) => out.push(b),
            (None, None) => break,
        }
    }
    out
}

async fn connect_one(
    remote_addr: SocketAddr,
    ms_timeout: u64,
) -> ResultType<(TcpStream, Duration)> {
    let local = Config::get_any_listen_addr(remote_addr.is_ipv4());
    let socket = if remote_addr.is_ipv4() {
        TcpSocket::new_v4()?
    } else {
        TcpSocket::new_v6()?
    };
    // Omit SO_REUSEADDR/SO_REUSEPORT so the OS assigns distinct ephemeral source ports
    // for ECMP 5-tuple hashing across concurrent handshakes.
    socket.bind(local)?;
    let start = Instant::now();
    let stream = timeout(ms_timeout, socket.connect(remote_addr)).await??;
    // Default raced sockets to RST-on-drop so losing sockets never linger in TIME_WAIT;
    // the single final winner clears SO_LINGER back to default before returning.
    #[allow(deprecated)]
    let _ = stream.set_linger(Some(Duration::ZERO));
    Ok((stream, start.elapsed()))
}

async fn race_round_with<F, Fut>(
    addrs: &[SocketAddr],
    concurrency: usize,
    ms_timeout: u64,
    connect: &F,
) -> ResultType<(TcpStream, Duration)>
where
    F: Fn(SocketAddr, u64) -> Fut,
    Fut: Future<Output = ResultType<(TcpStream, Duration)>> + Send,
{
    let futs: Vec<_> = (0..concurrency)
        .map(|i| connect(addrs[i % addrs.len()], ms_timeout).boxed())
        .collect();
    let (winner, remaining) = select_ok(futs).await?;
    drop(remaining);
    Ok(winner)
}

async fn race_tcp_with<F, Fut>(
    addrs: &[SocketAddr],
    concurrency: usize,
    fast_threshold: Duration,
    ms_timeout: u64,
    connect: F,
) -> ResultType<(TcpStream, Duration)>
where
    F: Fn(SocketAddr, u64) -> Fut,
    Fut: Future<Output = ResultType<(TcpStream, Duration)>> + Send,
{
    if addrs.is_empty() || concurrency == 0 {
        bail!("No target addresses or zero concurrency for TCP racing");
    }

    let total_start = Instant::now();
    let (mut best_stream, mut best_rtt) =
        race_round_with(addrs, concurrency, ms_timeout, &connect).await?;

    if best_rtt > fast_threshold && best_rtt <= MAX_ECMP_RETRY_RTT {
        let remaining_ms = ms_timeout.saturating_sub(total_start.elapsed().as_millis() as u64);
        let retry_ms = (best_rtt.as_millis() as u64).min(remaining_ms);
        if retry_ms > 0 {
            if let Ok((r2_stream, r2_rtt)) =
                race_round_with(addrs, concurrency, retry_ms, &connect).await
            {
                if r2_rtt < best_rtt {
                    abort_stream(best_stream);
                    best_stream = r2_stream;
                    best_rtt = r2_rtt;
                } else {
                    abort_stream(r2_stream);
                }
            }
        }
    }

    #[allow(deprecated)]
    let _ = best_stream.set_linger(None);
    best_stream.set_nodelay(true).ok();
    if let (Ok(peer), Ok(local)) = (best_stream.peer_addr(), best_stream.local_addr()) {
        log::trace!(
            "Happy eyeballs TCP connected: peer={} local={} rtt={:?}",
            peer,
            local,
            best_rtt,
        );
    }
    Ok((best_stream, best_rtt))
}

pub(crate) async fn race_tcp_addrs(
    addrs: &[SocketAddr],
    concurrency: usize,
    fast_threshold: Duration,
    ms_timeout: u64,
) -> ResultType<(TcpStream, Duration)> {
    race_tcp_with(addrs, concurrency, fast_threshold, ms_timeout, connect_one).await
}

pub async fn connect_tcp_local_raced<'t, T>(target: T, ms_timeout: u64) -> ResultType<Stream>
where
    T: IntoTargetAddr<'t> + ToSocketAddrs + IsResolvedSocketAddr + Display,
{
    if Config::get_socks().is_some() {
        return socket_client::connect_tcp_local(target, None, ms_timeout).await;
    }
    let start = Instant::now();
    let target_str = target.to_string();
    let addrs: Vec<SocketAddr> = timeout(ms_timeout, lookup_host(&target_str))
        .await??
        .collect();
    if addrs.is_empty() {
        bail!("Failed to connect to {}", target_str);
    }
    let remaining_ms = ms_timeout
        .saturating_sub(start.elapsed().as_millis() as u64)
        .max(1);
    if addrs.iter().all(|a| a.ip().is_loopback()) {
        return socket_client::connect_tcp_local(target, None, remaining_ms).await;
    }
    let interleaved = interleave_addrs(&addrs);
    let stream = match race_tcp_addrs(
        &interleaved,
        RACE_CONCURRENCY,
        FAST_RTT_THRESHOLD,
        remaining_ms,
    )
    .await
    {
        Ok((stream, _)) => stream,
        Err(err) if interleaved.len() > RACE_CONCURRENCY => {
            let stream = try_addrs_sequential(
                &interleaved[RACE_CONCURRENCY..],
                start,
                ms_timeout,
                &|addr, timeout_ms| async move { connect_one(addr, timeout_ms).await.map(|(s, _)| s) },
            )
            .await
            .map_err(|_| err)?;
            #[allow(deprecated)]
            let _ = stream.set_linger(None);
            stream.set_nodelay(true).ok();
            stream
        }
        Err(err) => return Err(err),
    };
    let local_addr = stream.local_addr()?;
    Ok(Stream::from(stream, local_addr))
}

pub async fn connect_tcp_raced<'t, T>(target: T, ms_timeout: u64) -> ResultType<Stream>
where
    T: IntoTargetAddr<'t> + ToSocketAddrs + IsResolvedSocketAddr + Display,
{
    let target_str = target.to_string();
    if is_webrtc_endpoint(&target_str)
        || is_ws_endpoint(&check_ws(&target_str))
        || Config::get_socks().is_some()
    {
        return socket_client::connect_tcp(target, ms_timeout).await;
    }
    connect_tcp_local_raced(target, ms_timeout).await
}

async fn connect_one_reusable(remote_addr: SocketAddr, ms_timeout: u64) -> ResultType<TcpStream> {
    let local = Config::get_any_listen_addr(remote_addr.is_ipv4());
    let socket = if remote_addr.is_ipv4() {
        TcpSocket::new_v4()?
    } else {
        TcpSocket::new_v6()?
    };
    // Keep SO_REUSEADDR/SO_REUSEPORT so callers can re-bind local_addr for NAT TCP punching.
    #[cfg(all(unix, not(target_os = "illumos")))]
    socket.set_reuseport(true).ok();
    socket.set_reuseaddr(true).ok();
    socket.bind(local)?;
    let stream = timeout(ms_timeout, socket.connect(remote_addr)).await??;
    Ok(stream)
}

async fn try_addrs_sequential<F, Fut>(
    addrs: &[SocketAddr],
    total_start: Instant,
    ms_timeout: u64,
    connect: &F,
) -> ResultType<TcpStream>
where
    F: Fn(SocketAddr, u64) -> Fut,
    Fut: Future<Output = ResultType<TcpStream>> + Send,
{
    let mut last_err = None;
    for (idx, &addr) in addrs.iter().enumerate() {
        let remaining_ms = ms_timeout.saturating_sub(total_start.elapsed().as_millis() as u64);
        if remaining_ms == 0 {
            break;
        }
        let rem_addrs = (addrs.len() - idx) as u64;
        let attempt_ms = if rem_addrs > 1 {
            (remaining_ms / rem_addrs).max(1_000).min(remaining_ms)
        } else {
            remaining_ms
        };
        match connect(addr, attempt_ms).await {
            Ok(stream) => return Ok(stream),
            Err(err) => last_err = Some(err),
        }
    }
    match last_err {
        Some(err) => Err(err),
        None => bail!("Timed out connecting to target addresses"),
    }
}

async fn race_dual_stack_with<F, Fut>(
    primary: &[SocketAddr],
    secondary: &[SocketAddr],
    delay: Duration,
    ms_timeout: u64,
    connect: F,
) -> ResultType<TcpStream>
where
    F: Fn(SocketAddr, u64) -> Fut + Sync,
    Fut: Future<Output = ResultType<TcpStream>> + Send,
{
    if primary.is_empty() && secondary.is_empty() {
        bail!("No target addresses for dual-stack TCP connect");
    }

    let total_start = Instant::now();
    let primary_failed = Arc::new(AtomicBool::new(false));
    let notify = Arc::new(Notify::new());

    let primary_failed_tx = Arc::clone(&primary_failed);
    let notify_tx = Arc::clone(&notify);
    let primary_fut = async {
        let res = try_addrs_sequential(primary, total_start, ms_timeout, &connect).await;
        if res.is_err() {
            primary_failed_tx.store(true, Ordering::Release);
            notify_tx.notify_one();
        }
        res
    }
    .boxed();

    let primary_failed_rx = Arc::clone(&primary_failed);
    let notify_rx = Arc::clone(&notify);
    let secondary_fut = async {
        if !primary_failed_rx.load(Ordering::Acquire) {
            let remaining_ms = ms_timeout.saturating_sub(total_start.elapsed().as_millis() as u64);
            let wait = delay.min(Duration::from_millis(remaining_ms));
            if !wait.is_zero() {
                let _ = tokio::time::timeout(wait, notify_rx.notified()).await;
            }
        }
        try_addrs_sequential(secondary, total_start, ms_timeout, &connect).await
    }
    .boxed();

    let (stream, remaining) = select_ok([primary_fut, secondary_fut]).await?;
    drop(remaining);
    stream.set_nodelay(true).ok();
    if let (Ok(peer), Ok(local)) = (stream.peer_addr(), stream.local_addr()) {
        log::trace!(
            "Dual-stack TCP connected: peer={} local={} elapsed={:?}",
            peer,
            local,
            total_start.elapsed(),
        );
    }
    Ok(stream)
}

pub async fn connect_tcp_dual_stack<'t, T>(target: T, ms_timeout: u64) -> ResultType<Stream>
where
    T: IntoTargetAddr<'t> + ToSocketAddrs + IsResolvedSocketAddr + Display,
{
    let target_str = target.to_string();
    if is_webrtc_endpoint(&target_str)
        || is_ws_endpoint(&check_ws(&target_str))
        || Config::get_socks().is_some()
    {
        return socket_client::connect_tcp(target, ms_timeout).await;
    }
    let start = Instant::now();
    let addrs: Vec<SocketAddr> = timeout(ms_timeout, lookup_host(&target_str))
        .await??
        .collect();
    if addrs.is_empty() {
        bail!("Failed to connect to {}", target_str);
    }
    let remaining_ms = ms_timeout
        .saturating_sub(start.elapsed().as_millis() as u64)
        .max(1);
    if addrs.iter().all(|a| a.ip().is_loopback()) {
        return socket_client::connect_tcp(target, remaining_ms).await;
    }
    let primary_v4 = addrs[0].is_ipv4();
    let (primary, secondary): (Vec<SocketAddr>, Vec<SocketAddr>) = addrs
        .iter()
        .copied()
        .partition(|a| a.is_ipv4() == primary_v4);
    let stream = if secondary.is_empty() {
        let stream =
            try_addrs_sequential(&primary, start, ms_timeout, &connect_one_reusable).await?;
        stream.set_nodelay(true).ok();
        stream
    } else {
        race_dual_stack_with(
            &primary,
            &secondary,
            DUAL_STACK_DELAY,
            remaining_ms,
            connect_one_reusable,
        )
        .await?
    };
    let local_addr = stream.local_addr()?;
    Ok(Stream::from(stream, local_addr))
}

#[cfg(test)]
mod tests {
    use super::*;
    use hbb_common::{
        anyhow::anyhow,
        futures::future::try_join_all,
        tokio::{
            io::{AsyncReadExt, AsyncWriteExt},
            net::TcpListener,
            sync::oneshot,
            time::sleep,
        },
    };
    use std::{collections::HashSet, sync::atomic::AtomicUsize};

    #[tokio::test]
    async fn race_picks_fast_listener_enables_nodelay_and_uses_distinct_ports() {
        let fast_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let fast_addr = fast_listener.local_addr().unwrap();
        let accept_task = tokio::spawn(async move {
            let mut accepted = Vec::new();
            while let Ok((stream, _)) = fast_listener.accept().await {
                accepted.push(stream);
            }
        });

        let dead_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let dead_addr = dead_listener.local_addr().unwrap();
        drop(dead_listener);

        let (stream, _) = race_tcp_addrs(
            &[dead_addr, fast_addr],
            RACE_CONCURRENCY,
            FAST_RTT_THRESHOLD,
            2_000,
        )
        .await
        .unwrap();
        assert_eq!(stream.peer_addr().unwrap(), fast_addr);
        assert!(stream.nodelay().unwrap());

        let concurrent = try_join_all((0..RACE_CONCURRENCY).map(|_| connect_one(fast_addr, 2_000)))
            .await
            .unwrap();
        let local_ports: HashSet<u16> = concurrent
            .iter()
            .map(|(s, _)| s.local_addr().unwrap().port())
            .collect();
        assert_eq!(local_ports.len(), RACE_CONCURRENCY);

        accept_task.abort();
    }

    #[tokio::test]
    async fn race_retries_and_swaps_to_faster_round2_closing_round1() {
        let r1_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let r1_addr = r1_listener.local_addr().unwrap();
        let r2_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let r2_addr = r2_listener.local_addr().unwrap();

        let (r1_tx, r1_rx) = oneshot::channel();
        let r1_ready = Arc::new(Notify::new());
        let r1_ready_srv = Arc::clone(&r1_ready);
        tokio::spawn(async move {
            if let Ok((stream, _)) = r1_listener.accept().await {
                r1_ready_srv.notify_one();
                let _ = r1_tx.send(stream);
            }
        });

        let attempts = Arc::new(AtomicUsize::new(0));
        let attempts_cb = Arc::clone(&attempts);
        let r1_ready_cb = Arc::clone(&r1_ready);
        let (mut winner, winner_rtt) = race_tcp_with(
            &[r1_addr],
            2,
            FAST_RTT_THRESHOLD,
            2_000,
            move |_addr, ms_timeout| {
                let idx = attempts_cb.fetch_add(1, Ordering::SeqCst);
                let r1_ready_fut = Arc::clone(&r1_ready_cb);
                async move {
                    let start = Instant::now();
                    let stream = match idx {
                        0 => {
                            timeout(ms_timeout, async {
                                sleep(Duration::from_millis(80)).await;
                                connect_one(r1_addr, ms_timeout).await.map(|(s, _)| s)
                            })
                            .await??
                        }
                        2 => {
                            timeout(ms_timeout, async {
                                r1_ready_fut.notified().await;
                                connect_one(r2_addr, ms_timeout).await.map(|(s, _)| s)
                            })
                            .await??
                        }
                        _ => {
                            timeout(ms_timeout, async {
                                sleep(Duration::from_millis(500)).await;
                                connect_one(r1_addr, ms_timeout).await.map(|(s, _)| s)
                            })
                            .await??
                        }
                    };
                    Ok((stream, start.elapsed()))
                }
            },
        )
        .await
        .unwrap();

        assert_eq!(winner.peer_addr().unwrap(), r2_addr);
        assert!(winner.nodelay().unwrap());
        assert!(winner_rtt < Duration::from_millis(80));
        assert_eq!(attempts.load(Ordering::SeqCst), 4);

        let mut r1_server = timeout(1_000, r1_rx).await.unwrap().unwrap();
        let mut buf = [0u8; 1];
        let r1_read = timeout(1_000, r1_server.read(&mut buf)).await.unwrap();
        assert!(matches!(r1_read, Ok(0) | Err(_)));

        let (mut r2_server, _) = timeout(1_000, r2_listener.accept()).await.unwrap().unwrap();
        winner.write_all(b"ok").await.unwrap();
        let mut r2_buf = [0u8; 2];
        timeout(1_000, r2_server.read_exact(&mut r2_buf))
            .await
            .unwrap()
            .unwrap();
        assert_eq!(&r2_buf, b"ok");
    }

    #[tokio::test]
    async fn race_retains_round1_when_round2_is_slower() {
        let r1_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let r1_addr = r1_listener.local_addr().unwrap();
        let r2_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let r2_addr = r2_listener.local_addr().unwrap();

        let attempts = Arc::new(AtomicUsize::new(0));
        let attempts_cb = Arc::clone(&attempts);
        let (mut winner, winner_rtt) = race_tcp_with(
            &[r1_addr],
            2,
            FAST_RTT_THRESHOLD,
            2_000,
            move |_addr, ms_timeout| {
                let idx = attempts_cb.fetch_add(1, Ordering::SeqCst);
                async move {
                    let start = Instant::now();
                    let (target, delay_ms) = match idx {
                        0 => (r1_addr, 50),
                        1 => (r1_addr, 500),
                        _ => (r2_addr, 500),
                    };
                    let stream = timeout(ms_timeout, async {
                        sleep(Duration::from_millis(delay_ms)).await;
                        connect_one(target, ms_timeout).await.map(|(s, _)| s)
                    })
                    .await??;
                    Ok((stream, start.elapsed()))
                }
            },
        )
        .await
        .unwrap();

        assert_eq!(winner.peer_addr().unwrap(), r1_addr);
        assert!(winner.nodelay().unwrap());
        assert!(winner_rtt >= Duration::from_millis(50));
        assert_eq!(attempts.load(Ordering::SeqCst), 4);

        let (mut r1_server, _) = timeout(1_000, r1_listener.accept()).await.unwrap().unwrap();
        winner.write_all(b"ok").await.unwrap();
        let mut buf = [0u8; 2];
        timeout(1_000, r1_server.read_exact(&mut buf))
            .await
            .unwrap()
            .unwrap();
        assert_eq!(&buf, b"ok");
    }

    #[tokio::test]
    async fn dual_stack_stalled_primary_falls_over_to_secondary_with_nodelay() {
        let secondary_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let secondary_addr = secondary_listener.local_addr().unwrap();
        let primary_addr: SocketAddr = "[2001:db8::1]:21116".parse().unwrap();

        let start = Instant::now();
        let stream = race_dual_stack_with(
            &[primary_addr],
            &[secondary_addr],
            DUAL_STACK_DELAY,
            2_000,
            move |addr, ms_timeout| async move {
                if addr == primary_addr {
                    sleep(Duration::from_millis(ms_timeout)).await;
                    bail!("primary stalled");
                }
                connect_one_reusable(addr, ms_timeout).await
            },
        )
        .await
        .unwrap();
        let elapsed = start.elapsed();

        assert_eq!(stream.peer_addr().unwrap(), secondary_addr);
        assert!(stream.nodelay().unwrap());
        assert!(
            elapsed >= DUAL_STACK_DELAY.saturating_sub(Duration::from_millis(20)),
            "secondary should wait for DUAL_STACK_DELAY while primary is stalled: {elapsed:?}"
        );
        assert!(
            elapsed < Duration::from_millis(1_500),
            "secondary should win well before primary timeout: {elapsed:?}"
        );
    }

    #[tokio::test]
    async fn dual_stack_early_primary_error_and_fast_primary_winner() {
        let secondary_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let secondary_addr = secondary_listener.local_addr().unwrap();
        let dead_primary: SocketAddr = "[2001:db8::1]:21116".parse().unwrap();

        let start = Instant::now();
        let stream = race_dual_stack_with(
            &[dead_primary],
            &[secondary_addr],
            DUAL_STACK_DELAY,
            2_000,
            move |addr, ms_timeout| async move {
                if addr == dead_primary {
                    return Err(anyhow!("network unreachable"));
                }
                connect_one_reusable(addr, ms_timeout).await
            },
        )
        .await
        .unwrap();

        assert_eq!(stream.peer_addr().unwrap(), secondary_addr);
        assert!(stream.nodelay().unwrap());
        assert!(
            start.elapsed() < DUAL_STACK_DELAY,
            "immediate primary failure should wake secondary without waiting DUAL_STACK_DELAY: {:?}",
            start.elapsed()
        );

        let primary_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let primary_addr = primary_listener.local_addr().unwrap();
        let secondary_attempts = Arc::new(AtomicUsize::new(0));
        let secondary_attempts_cb = Arc::clone(&secondary_attempts);

        let stream = race_dual_stack_with(
            &[primary_addr],
            &[secondary_addr],
            DUAL_STACK_DELAY,
            2_000,
            move |addr, ms_timeout| {
                let secondary_attempts = Arc::clone(&secondary_attempts_cb);
                async move {
                    if addr == secondary_addr {
                        secondary_attempts.fetch_add(1, Ordering::SeqCst);
                    }
                    connect_one_reusable(addr, ms_timeout).await
                }
            },
        )
        .await
        .unwrap();

        assert_eq!(stream.peer_addr().unwrap(), primary_addr);
        assert!(stream.nodelay().unwrap());
        assert_eq!(secondary_attempts.load(Ordering::SeqCst), 0);
    }

    #[tokio::test]
    async fn reusable_connect_allows_rebinding_local_addr_for_nat_punch() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();

        let stream = connect_one_reusable(addr, 2_000).await.unwrap();
        let local_addr = stream.local_addr().unwrap();

        let punch_socket = TcpSocket::new_v4().unwrap();
        #[cfg(all(unix, not(target_os = "illumos")))]
        punch_socket.set_reuseport(true).unwrap();
        punch_socket.set_reuseaddr(true).unwrap();
        punch_socket.bind(local_addr).unwrap();
        assert_eq!(punch_socket.local_addr().unwrap(), local_addr);
        drop(stream);
    }

    #[test]
    fn interleave_addrs_surfaces_secondary_family_within_concurrency() {
        let mut addrs: Vec<SocketAddr> = (1..=10)
            .map(|i| format!("[2001:db8::{i}]:21117").parse().unwrap())
            .collect();
        let v4: SocketAddr = "198.51.100.1:21117".parse().unwrap();
        addrs.push(v4);

        let interleaved = interleave_addrs(&addrs);
        assert_eq!(interleaved.len(), addrs.len());
        assert_eq!(interleaved[0], addrs[0]);
        assert_eq!(interleaved[1], v4);
    }

    #[tokio::test]
    async fn race_skips_round2_when_round1_exceeds_ecmp_retry_cap() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let attempts = Arc::new(AtomicUsize::new(0));
        let attempts_cb = Arc::clone(&attempts);

        let (stream, rtt) = race_tcp_with(
            &[addr],
            2,
            FAST_RTT_THRESHOLD,
            2_000,
            move |target, ms_timeout| {
                let idx = attempts_cb.fetch_add(1, Ordering::SeqCst);
                async move {
                    let delay_ms = if idx == 0 { 140 } else { 500 };
                    sleep(Duration::from_millis(delay_ms)).await;
                    let (s, _) = connect_one(target, ms_timeout).await?;
                    Ok((s, Duration::from_millis(delay_ms)))
                }
            },
        )
        .await
        .unwrap();

        assert_eq!(rtt, Duration::from_millis(140));
        assert_eq!(attempts.load(Ordering::SeqCst), 2);
        #[allow(deprecated)]
        assert_eq!(stream.linger().unwrap(), None);
    }
}
