use hbb_common::{
    bytes::{Bytes, BytesMut},
    bytes_codec::BytesCodec,
    protobuf::Message as _,
    rendezvous_proto::*,
    tokio::{self, net::UdpSocket},
    tokio_util::codec::Encoder as _,
};
use hbbs::{
    database::Database,
    peer::PeerMap,
    relay_server::{accept_pair_for_bench, new_total_limiter_for_bench},
    RendezvousServer,
};
use std::{
    io::{Read as _, Write as _},
    net::{Shutdown, SocketAddr, TcpStream as StdTcpStream},
    path::PathBuf,
    sync::Arc,
    time::Instant,
};

/// Empirically measured Phase 2E apples-to-apples baselines on `checkpoint/pre-overhaul`
/// (release profile, `--test-threads=1`, identical warmup + 3-run median harness):
/// - `hbbs_reg_and_lookup`: 16,896 ops median 215.81 ms => 78,291.3 ops/sec
/// - `hbbr_relay_throughput`: 32.0 MiB (2 pairs) median 968.35 ms => 33.0 MiB/s
const BASELINE_HBBS_OPS_PER_SEC: f64 = 78_291.3;
const BASELINE_HBBR_MIB_PER_SEC: f64 = 33.0;

struct TempDbGuard(PathBuf);
impl Drop for TempDbGuard {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.0);
        let mut wal = self.0.as_os_str().to_os_string();
        wal.push("-wal");
        let _ = std::fs::remove_file(wal);
        let mut shm = self.0.as_os_str().to_os_string();
        shm.push("-shm");
        let _ = std::fs::remove_file(shm);
    }
}

fn median_f64(mut vals: Vec<f64>) -> f64 {
    vals.sort_by(|a, b| a.total_cmp(b));
    vals[vals.len() / 2]
}

fn tune_client_std_socket(stream: &StdTcpStream, buf_bytes: i32) {
    let _ = stream.set_nodelay(true);
    #[cfg(unix)]
    unsafe {
        use std::os::unix::io::AsRawFd;
        let fd = stream.as_raw_fd();
        let size = buf_bytes as hbb_common::libc::c_int;
        let len = std::mem::size_of::<hbb_common::libc::c_int>() as hbb_common::libc::socklen_t;
        hbb_common::libc::setsockopt(
            fd,
            hbb_common::libc::SOL_SOCKET,
            hbb_common::libc::SO_SNDBUF,
            &size as *const _ as *const hbb_common::libc::c_void,
            len,
        );
        hbb_common::libc::setsockopt(
            fd,
            hbb_common::libc::SOL_SOCKET,
            hbb_common::libc::SO_RCVBUF,
            &size as *const _ as *const hbb_common::libc::c_void,
            len,
        );
    }
}

async fn run_hbbs_reg_and_lookup_pass(
    num_registrations: usize,
    num_unknown_lookups: usize,
) -> (f64, f64) {
    let db_path = std::env::temp_dir().join(format!(
        "rustdeskx-bench-hbbs-{}.sqlite3",
        uuid::Uuid::new_v4()
    ));
    let _guard = TempDbGuard(db_path.clone());
    let db = Database::new(db_path.to_str().unwrap()).await.unwrap();
    let pm = PeerMap::from_db(db);

    let start = Instant::now();

    let mut reg_tasks = Vec::with_capacity(num_registrations);
    for i in 0..num_registrations {
        let mut pm = pm.clone();
        reg_tasks.push(tokio::spawn(async move {
            let id = format!("peer{:06}", i);
            let ip = format!("10.0.{}.{}", (i / 250) + 1, (i % 250) + 1);
            let addr: SocketAddr = format!("{ip}:21116").parse().unwrap();
            let peer = pm.get_or(&id).await;
            let res = pm
                .update_pk(
                    id,
                    peer,
                    addr,
                    Bytes::from(format!("uuid-{i:06}")),
                    Bytes::from(format!("pk-{i:06}")),
                    ip,
                )
                .await;
            assert_eq!(res, register_pk_response::Result::OK);
        }));
    }
    for t in reg_tasks {
        t.await.unwrap();
    }

    let mut miss_tasks = Vec::with_capacity(16);
    for worker in 0..16 {
        let pm = pm.clone();
        miss_tasks.push(tokio::spawn(async move {
            for j in 0..(num_unknown_lookups / 16) {
                let id = format!("ghost-{:03}", (worker * 4 + (j % 32)) % 64);
                assert!(pm.get(&id).await.is_none());
            }
        }));
    }
    for t in miss_tasks {
        t.await.unwrap();
    }

    let elapsed = start.elapsed();
    let total_ops = num_registrations + num_unknown_lookups;
    (
        elapsed.as_secs_f64() * 1000.0,
        total_ops as f64 / elapsed.as_secs_f64(),
    )
}

/// Workload 1A: Concurrent persistent `RegisterPk` registrations + signaling unknown-peer lookup
/// storm against a real file-backed SQLite WAL database (`PeerMap` + `Database`).
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn bench_hbbs_registration_and_lookup_throughput() {
    const NUM_REGISTRATIONS: usize = 512;
    const NUM_UNKNOWN_LOOKUPS: usize = 16_384;

    let (median_ms, median_ops) = if cfg!(debug_assertions) {
        // In debug profile (`cargo test` without `--release`), run a single functional pass
        // rather than asserting release-mode `>= 100.0x` speedup on unoptimized binaries.
        run_hbbs_reg_and_lookup_pass(NUM_REGISTRATIONS, NUM_UNKNOWN_LOOKUPS).await
    } else {
        // 1 untimed warmup pass so Tokio workers, allocator slabs, and P-cores are warm.
        let _ = run_hbbs_reg_and_lookup_pass(NUM_REGISTRATIONS, NUM_UNKNOWN_LOOKUPS).await;

        let mut ms_samples = Vec::with_capacity(3);
        let mut ops_samples = Vec::with_capacity(3);
        for _ in 0..3 {
            let (ms, ops) =
                run_hbbs_reg_and_lookup_pass(NUM_REGISTRATIONS, NUM_UNKNOWN_LOOKUPS).await;
            ms_samples.push(ms);
            ops_samples.push(ops);
        }
        (median_f64(ms_samples), median_f64(ops_samples))
    };
    let speedup = median_ops / BASELINE_HBBS_OPS_PER_SEC;
    println!(
        "[BENCH] hbbs_reg_and_lookup: {} ops ({} persistent upserts + {} miss lookups) median {:.2} ms => {:.1} ops/sec ({:.1}x vs baseline {:.1})",
        NUM_REGISTRATIONS + NUM_UNKNOWN_LOOKUPS,
        NUM_REGISTRATIONS,
        NUM_UNKNOWN_LOOKUPS,
        median_ms,
        median_ops,
        speedup,
        BASELINE_HBBS_OPS_PER_SEC
    );
    if cfg!(not(debug_assertions)) {
        assert!(
            speedup >= 100.0,
            "hbbs speedup {speedup:.1}x is below 100.0x target ({median_ops:.1} vs baseline {BASELINE_HBBS_OPS_PER_SEC:.1})"
        );
    } else {
        assert!(median_ops > 0.0);
    }
}

/// Workload 1B: Real loopback UDP `RegisterPeer` heartbeat burst against `RendezvousServer`.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn bench_hbbs_udp_heartbeat_throughput() {
    let db_path = std::env::temp_dir().join(format!(
        "rustdeskx-bench-udp-{}.sqlite3",
        uuid::Uuid::new_v4()
    ));
    let _guard = TempDbGuard(db_path.clone());
    let (udp_addr, _tcp_addr, server_handle) = RendezvousServer::run_ephemeral_for_bench(
        db_path.to_str().unwrap(),
        "bench-key",
        "127.0.0.1:21117",
    )
    .await
    .unwrap();

    const CLIENTS: usize = 16;
    const HEARTBEATS_PER_CLIENT: usize = 500;
    let mut sockets = Vec::with_capacity(CLIENTS);
    for i in 0..CLIENTS {
        let sock = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let mut msg = RendezvousMessage::new();
        msg.set_register_pk(RegisterPk {
            id: format!("hbpeer{:04}", i),
            uuid: Bytes::from(format!("hbuuid-{i:04}")),
            pk: Bytes::from(format!("hbpk-{i:04}")),
            ..Default::default()
        });
        let raw = msg.write_to_bytes().unwrap();
        sock.send_to(&raw, udp_addr).await.unwrap();
        let mut buf = [0u8; 256];
        let (n, _) = sock.recv_from(&mut buf).await.unwrap();
        let resp = RendezvousMessage::parse_from_bytes(&buf[..n]).unwrap();
        match resp.union {
            Some(rendezvous_message::Union::RegisterPkResponse(r)) => {
                assert_eq!(
                    r.result.enum_value_or_default(),
                    register_pk_response::Result::OK
                );
            }
            other => panic!("unexpected RegisterPkResponse: {:?}", other),
        }
        sockets.push(Arc::new(sock));
    }

    let start = Instant::now();
    let mut tasks = Vec::with_capacity(CLIENTS);
    for (i, sock) in sockets.into_iter().enumerate() {
        tasks.push(tokio::spawn(async move {
            let mut msg = RendezvousMessage::new();
            msg.set_register_peer(RegisterPeer {
                id: format!("hbpeer{:04}", i),
                serial: 0,
                ..Default::default()
            });
            let raw = msg.write_to_bytes().unwrap();
            let mut buf = [0u8; 256];
            for _ in 0..HEARTBEATS_PER_CLIENT {
                sock.send_to(&raw, udp_addr).await.unwrap();
                let (n, _) = sock.recv_from(&mut buf).await.unwrap();
                let resp = RendezvousMessage::parse_from_bytes(&buf[..n]).unwrap();
                match resp.union {
                    Some(rendezvous_message::Union::RegisterPeerResponse(r)) => {
                        assert!(!r.request_pk);
                    }
                    other => panic!("unexpected RegisterPeerResponse: {:?}", other),
                }
            }
        }));
    }
    for t in tasks {
        t.await.unwrap();
    }
    let elapsed = start.elapsed();
    let total = CLIENTS * HEARTBEATS_PER_CLIENT;
    println!(
        "[BENCH] hbbs_udp_heartbeat: {} req/resp in {:.2} ms => {:.1} ops/sec",
        total,
        elapsed.as_secs_f64() * 1000.0,
        total as f64 / elapsed.as_secs_f64()
    );
    server_handle.abort();
}

async fn run_hbbr_relay_pass(pairs: usize, bytes_per_pair: usize) -> (f64, f64) {
    const CLIENT_SOCK_BUF: i32 = 1024 * 1024;
    const CHUNK_SIZE: usize = 128 * 1024;

    let listener = hbb_common::tcp::new_listener("127.0.0.1:0", true)
        .await
        .unwrap();
    let listen_addr = listener.local_addr().unwrap();
    let limiter = new_total_limiter_for_bench();

    let server_task = tokio::spawn(async move {
        for _ in 0..(pairs * 2) {
            let (stream, addr) = listener.accept().await.unwrap();
            let _ = stream.set_nodelay(true);
            let lim = limiter.clone();
            tokio::spawn(async move {
                let _ = accept_pair_for_bench(stream, addr, "bench-relay-key", lim, false).await;
            });
        }
    });

    let encode_req = |uuid: String| -> Vec<u8> {
        let mut m = RendezvousMessage::new();
        m.set_request_relay(RequestRelay {
            licence_key: "bench-relay-key".to_owned(),
            uuid,
            ..Default::default()
        });
        let raw = Bytes::from(m.write_to_bytes().unwrap());
        let mut framed = BytesMut::with_capacity(raw.len() + 8);
        BytesCodec::new().encode(raw, &mut framed).unwrap();
        framed.to_vec()
    };

    let payload_chunk = Arc::new(vec![0x5Au8; CHUNK_SIZE]);
    let start = Instant::now();
    // Run benchmark load-generator clients on dedicated client OS threads (simulating external
    // client hosts) so load generation does not starve the 4-worker Tokio server runtime.
    let mut pair_threads = Vec::with_capacity(pairs);
    for p in 0..pairs {
        let uuid = format!("bench-pair-{}-{}", p, uuid::Uuid::new_v4());
        let req_a = encode_req(uuid.clone());
        let req_b = encode_req(uuid);
        let chunk = payload_chunk.clone();
        pair_threads.push(std::thread::spawn(move || {
            let mut s_a = StdTcpStream::connect(listen_addr).unwrap();
            tune_client_std_socket(&s_a, CLIENT_SOCK_BUF);
            s_a.write_all(&req_a).unwrap();

            let mut s_b = StdTcpStream::connect(listen_addr).unwrap();
            tune_client_std_socket(&s_b, CLIENT_SOCK_BUF);
            s_b.write_all(&req_b).unwrap();

            let writer = std::thread::spawn(move || {
                let mut sent = 0usize;
                while sent < bytes_per_pair {
                    let n = (bytes_per_pair - sent).min(chunk.len());
                    s_a.write_all(&chunk[..n]).unwrap();
                    sent += n;
                }
                let _ = s_a.shutdown(Shutdown::Write);
            });

            let mut buf = vec![0u8; CHUNK_SIZE];
            let mut received = 0usize;
            while received < bytes_per_pair {
                let n = s_b.read(&mut buf).unwrap();
                assert!(n > 0, "relay stream closed early at {received}/{bytes_per_pair}");
                assert_eq!(buf[0], 0x5A);
                assert_eq!(buf[n - 1], 0x5A);
                received += n;
            }
            writer.join().unwrap();
        }));
    }
    for t in pair_threads {
        t.join().unwrap();
    }
    let elapsed = start.elapsed();
    server_task.await.unwrap();
    let total_mib = (pairs * bytes_per_pair) as f64 / (1024.0 * 1024.0);
    (elapsed.as_secs_f64() * 1000.0, total_mib / elapsed.as_secs_f64())
}

/// Workload 2: Real loopback TCP `hbbr` relay forwarding throughput (paired RequestRelay + raw stream).
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn bench_hbbr_relay_throughput() {
    const PAIRS: usize = 2;
    const BYTES_PER_PAIR: usize = 16 * 1024 * 1024; // 16 MiB per pair (32 MiB total)

    let (median_ms, median_mib_s) = if cfg!(debug_assertions) {
        // In debug profile (`cargo test` without `--release`), run a single functional pass
        // rather than asserting release-mode `>= 100.0x` speedup on unoptimized binaries.
        run_hbbr_relay_pass(PAIRS, BYTES_PER_PAIR).await
    } else {
        // 1 untimed warmup pass eliminates one-time process/P-core ramp-up latency.
        let _ = run_hbbr_relay_pass(PAIRS, BYTES_PER_PAIR).await;

        let mut ms_samples = Vec::with_capacity(3);
        let mut mib_samples = Vec::with_capacity(3);
        for _ in 0..3 {
            let (ms, mib_s) = run_hbbr_relay_pass(PAIRS, BYTES_PER_PAIR).await;
            ms_samples.push(ms);
            mib_samples.push(mib_s);
        }
        (median_f64(ms_samples), median_f64(mib_samples))
    };
    let speedup = median_mib_s / BASELINE_HBBR_MIB_PER_SEC;
    println!(
        "[BENCH] hbbr_relay_throughput: {:.1} MiB ({} pairs) median {:.2} ms => {:.1} MiB/s ({:.1}x vs baseline {:.1})",
        (PAIRS * BYTES_PER_PAIR) as f64 / (1024.0 * 1024.0),
        PAIRS,
        median_ms,
        median_mib_s,
        speedup,
        BASELINE_HBBR_MIB_PER_SEC
    );
    if cfg!(not(debug_assertions)) {
        assert!(
            speedup >= 100.0,
            "hbbr speedup {speedup:.1}x is below 100.0x target ({median_mib_s:.1} MiB/s vs baseline {BASELINE_HBBR_MIB_PER_SEC:.1} MiB/s)"
        );
    } else {
        assert!(median_mib_s > 0.0);
    }
}
