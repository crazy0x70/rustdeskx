pub mod compress;
pub mod protos;
pub use bytes;
use config::Config;
pub use futures;
pub use protobuf;
pub use protos::rendezvous as rendezvous_proto;
use serde_derive::{Deserialize, Serialize};
use std::{
    fs::File,
    io::{self, BufRead},
    net::{IpAddr, Ipv4Addr, SocketAddr, SocketAddrV4},
    path::Path,
    time::{self, SystemTime, UNIX_EPOCH},
};
pub use tokio;
pub use tokio_util;
pub mod proxy;
pub mod socket_client;
pub mod tcp;
pub mod udp;
pub use env_logger;
pub use log;
pub mod bytes_codec;
pub use anyhow::{self, bail};
pub use futures_util;
pub mod config;
pub mod mem;
pub use lazy_static;
#[cfg(not(any(target_os = "android", target_os = "ios")))]
pub use mac_address;
pub use rand;
pub use regex;
pub use sodiumoxide;
pub use tokio_socks;
pub use tokio_socks::IntoTargetAddr;
pub use tokio_socks::TargetAddr;
pub mod password_security;
pub use chrono;
pub use directories_next;
pub use libc;
#[cfg(target_os = "linux")]
pub mod sh;
pub use base64;
#[cfg(not(any(target_os = "android", target_os = "ios")))]
pub use dlopen;
#[cfg(not(any(target_os = "android", target_os = "ios")))]
pub use machine_uid;
pub use serde_derive;
pub use serde_json;
pub use sha2;
pub use sysinfo;
pub use thiserror;
pub use toml;
pub use uuid;
pub mod fingerprint;
pub use flexi_logger;
pub mod log_throttle;
pub mod rx_probe;
pub mod stream;
pub mod websocket;
#[cfg(feature = "webrtc")]
pub mod webrtc;
#[cfg(any(target_os = "android", target_os = "ios"))]
pub use rustls_platform_verifier;
pub use stream::Stream;
pub use whoami;
pub mod tls;
pub mod verifier;
pub use async_recursion;
#[cfg(target_os = "linux")]
pub use users;
pub use libloading;
#[cfg(target_os = "linux")]
pub use x11;

pub type SessionID = uuid::Uuid;

#[inline]
pub async fn sleep(sec: f32) {
    tokio::time::sleep(time::Duration::from_secs_f32(sec)).await;
}

#[macro_export]
macro_rules! allow_err {
    ($e:expr) => {
        if let Err(err) = $e {
            log::debug!(
                "{:?}, {}:{}:{}:{}",
                err,
                module_path!(),
                file!(),
                line!(),
                column!()
            );
        } else {
        }
    };

    ($e:expr, $($arg:tt)*) => {
        if let Err(err) = $e {
            log::debug!(
                "{:?}, {}, {}:{}:{}:{}",
                err,
                format_args!($($arg)*),
                module_path!(),
                file!(),
                line!(),
                column!()
            );
        } else {
        }
    };
}

#[inline]
pub fn timeout<T: std::future::Future>(ms: u64, future: T) -> tokio::time::Timeout<T> {
    tokio::time::timeout(std::time::Duration::from_millis(ms), future)
}

pub type ResultType<F, E = anyhow::Error> = anyhow::Result<F, E>;

/// Certain router and firewalls scan the packet and if they
/// find an IP address belonging to their pool that they use to do the NAT mapping/translation, so here we mangle the ip address

pub struct AddrMangle();

#[inline]
pub fn try_into_v4(addr: SocketAddr) -> SocketAddr {
    match addr {
        SocketAddr::V6(v6) if !addr.ip().is_loopback() => {
            if let Some(v4) = v6.ip().to_ipv4_mapped() {
                SocketAddr::new(IpAddr::V4(v4), addr.port())
            } else {
                addr
            }
        }
        _ => addr,
    }
}

impl AddrMangle {
    pub fn encode(addr: SocketAddr) -> Vec<u8> {
        // not work with [:1]:<port>
        let addr = try_into_v4(addr);
        match addr {
            SocketAddr::V4(addr_v4) => {
                let tm = (SystemTime::now()
                    .duration_since(UNIX_EPOCH)
                    .unwrap_or(std::time::Duration::ZERO)
                    .as_micros() as u32) as u128;
                let ip = u32::from_le_bytes(addr_v4.ip().octets()) as u128;
                let port = addr.port() as u128;
                let v = (ip.wrapping_add(tm) << 49) | (tm << 17) | port.wrapping_add(tm & 0xFFFF);
                let bytes = v.to_le_bytes();
                let mut n_padding = 0;
                for i in bytes.iter().rev() {
                    if i == &0u8 {
                        n_padding += 1;
                    } else {
                        break;
                    }
                }
                bytes[..(16 - n_padding)].to_vec()
            }
            SocketAddr::V6(addr_v6) => {
                let mut x = addr_v6.ip().octets().to_vec();
                let port: [u8; 2] = addr_v6.port().to_le_bytes();
                x.push(port[0]);
                x.push(port[1]);
                x
            }
        }
    }

    pub fn decode(bytes: &[u8]) -> SocketAddr {
        use std::convert::TryInto;

        if bytes.len() > 16 {
            if bytes.len() != 18 {
                return Config::get_any_listen_addr(false);
            }
            let tmp: [u8; 2] = bytes[16..].try_into().unwrap_or_default();
            let port = u16::from_le_bytes(tmp);
            let tmp: [u8; 16] = bytes[..16].try_into().unwrap_or_default();
            let ip = std::net::Ipv6Addr::from(tmp);
            return SocketAddr::new(IpAddr::V6(ip), port);
        }
        let mut padded = [0u8; 16];
        padded[..bytes.len()].copy_from_slice(bytes);
        let number = u128::from_le_bytes(padded);
        let tm = (number >> 17) & (u32::MAX as u128);
        let ip = ((number >> 49).wrapping_sub(tm) as u32).to_le_bytes();
        let port = ((number & 0x1FFFF).wrapping_sub(tm & 0xFFFF)) as u16;
        SocketAddr::V4(SocketAddrV4::new(
            Ipv4Addr::new(ip[0], ip[1], ip[2], ip[3]),
            port,
        ))
    }
}

pub fn get_version_from_url(url: &str) -> String {
    let n = url.chars().count();
    let a = url.chars().rev().position(|x| x == '-');
    if let Some(a) = a {
        let b = url.chars().rev().position(|x| x == '.');
        if let Some(b) = b {
            if a > b {
                if url
                    .chars()
                    .skip(n - b)
                    .collect::<String>()
                    .parse::<i32>()
                    .is_ok()
                {
                    return url.chars().skip(n - a).collect();
                } else {
                    return url.chars().skip(n - a).take(a - b - 1).collect();
                }
            } else {
                return url.chars().skip(n - a).collect();
            }
        }
    }
    "".to_owned()
}

pub fn gen_version() {
    println!("cargo:rerun-if-changed=Cargo.toml");
    use std::io::prelude::*;
    let mut file = File::create("./src/version.rs").unwrap();
    for line in read_lines("Cargo.toml").unwrap().flatten() {
        let ab: Vec<&str> = line.split('=').map(|x| x.trim()).collect();
        if ab.len() == 2 && ab[0] == "version" {
            file.write_all(format!("pub const VERSION: &str = {};\n", ab[1]).as_bytes())
                .ok();
            break;
        }
    }
    // generate build date
    let build_date = format!("{}", chrono::Local::now().format("%Y-%m-%d %H:%M"));
    file.write_all(
        format!("#[allow(dead_code)]\npub const BUILD_DATE: &str = \"{build_date}\";\n").as_bytes(),
    )
    .ok();
    file.sync_all().ok();
}

fn read_lines<P>(filename: P) -> io::Result<io::Lines<io::BufReader<File>>>
where
    P: AsRef<Path>,
{
    let file = File::open(filename)?;
    Ok(io::BufReader::new(file).lines())
}

pub fn is_valid_custom_id(id: &str) -> bool {
    static RE: std::sync::OnceLock<regex::Regex> = std::sync::OnceLock::new();
    RE.get_or_init(|| regex::Regex::new(r"^[a-zA-Z][\w-]{5,15}$").unwrap())
        .is_match(id)
}

// Support 1.1.10-1, the number after - is a patch version.
pub fn get_version_number(v: &str) -> i64 {
    let mut versions = v.split('-');

    let mut n: i64 = 0;

    // The first part is the version number.
    // 1.1.10 -> 1001100, 1.2.3 -> 1001030, multiple the last number by 10
    // to leave space for patch version.
    if let Some(v) = versions.next() {
        let mut last: i64 = 0;
        for x in v.split('.') {
            last = x.parse::<i64>().unwrap_or(0);
            n = n.saturating_mul(1000).saturating_add(last);
        }
        n = n.saturating_sub(last);
        n = n.saturating_add(last.saturating_mul(10));
    }

    if let Some(v) = versions.next() {
        n = n.saturating_add(v.parse::<i64>().unwrap_or(0));
    }

    // Ignore the rest

    n
}

pub fn get_modified_time(path: &std::path::Path) -> SystemTime {
    std::fs::metadata(path)
        .map(|m| m.modified().unwrap_or(UNIX_EPOCH))
        .unwrap_or(UNIX_EPOCH)
}

pub fn get_created_time(path: &std::path::Path) -> SystemTime {
    std::fs::metadata(path)
        .map(|m| m.created().unwrap_or(UNIX_EPOCH))
        .unwrap_or(UNIX_EPOCH)
}

pub fn get_exe_time() -> SystemTime {
    std::env::current_exe().map_or(UNIX_EPOCH, |path| {
        let m = get_modified_time(&path);
        let c = get_created_time(&path);
        if m > c {
            m
        } else {
            c
        }
    })
}

/// Known cases where machine_uid::get() may fail:
/// - Windows shutdown: "The media is write protected. (os error 19)"
/// - macOS (hard to reproduce, reproduced at login screen): "No matching IOPlatformUUID in `ioreg -rd1 -c IOPlatformExpertDevice` command"
pub fn get_uuid() -> Vec<u8> {
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    {
        use std::sync::atomic::{AtomicUsize, Ordering};

        static CACHED_MACHINE_UID: std::sync::OnceLock<Vec<u8>> = std::sync::OnceLock::new();
        // Throttle only applies to the fallback machine_uid::get() log below, not the Once::call_once retry logs.
        static LOG_COUNT: AtomicUsize = AtomicUsize::new(0);

        // Only macOS needs retry logic here because:
        // - macOS: in testing, only one failure occurred when reading at 50ms intervals, so retry helps
        // - Windows: failures during shutdown are persistent, retrying is pointless
        #[cfg(target_os = "macos")]
        {
            static INIT: std::sync::Once = std::sync::Once::new();
            INIT.call_once(|| {
                // Keep in sync with upstream handling:
                // https://github.com/rustdesk/rustdesk/blob/85db6779828349b23ca3eba91cc7cd36c5337797/src/common.rs#L822
                let username = whoami::username().trim_end_matches('\0').to_owned();
                let max_retries = if username == "root" { 16 } else { 8 };
                for i in 0..max_retries {
                    match machine_uid::get() {
                        Ok(id) => {
                            let _ = CACHED_MACHINE_UID.set(id.into());
                            return;
                        }
                        Err(e) => {
                            log::error!("Failed to get machine uid in macOS retry #{i}: {e}");
                        }
                    }
                    std::thread::sleep(std::time::Duration::from_millis(50));
                }
            });
        }

        if let Some(uid) = CACHED_MACHINE_UID.get() {
            return uid.clone();
        }

        match machine_uid::get() {
            Ok(id) => {
                let uid: Vec<u8> = id.into();
                let _ = CACHED_MACHINE_UID.set(uid.clone());
                return uid;
            }
            Err(e) => {
                if LOG_COUNT
                    .fetch_update(Ordering::SeqCst, Ordering::SeqCst, |count| {
                        (count < 30).then_some(count + 1)
                    })
                    .is_ok()
                {
                    log::error!("Failed to get machine uid: {e}");
                }
            }
        }
    }
    Config::get_key_pair().1
}

#[inline]
pub fn get_time() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis())
        .unwrap_or(0) as _
}

#[inline]
pub fn is_strict_port_u16(s: &str) -> bool {
    !s.is_empty()
        && s.bytes().all(|b| b.is_ascii_digit())
        && matches!(s.parse::<u16>(), Ok(p) if p >= 1)
}

#[inline]
fn is_valid_ipv6_with_opt_zone(s: &str) -> bool {
    let addr = match s.split_once('%') {
        Some((addr_part, zone)) => {
            if zone.is_empty()
                || !zone
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b'-'))
            {
                return false;
            }
            addr_part
        }
        None => s,
    };
    addr.parse::<std::net::Ipv6Addr>().is_ok()
}

#[inline]
pub fn is_ipv4_str(id: &str) -> bool {
    if id.parse::<Ipv4Addr>().is_ok() {
        return true;
    }
    if let Some((host, port)) = id.split_once(':') {
        return host.parse::<Ipv4Addr>().is_ok() && is_strict_port_u16(port);
    }
    false
}

#[inline]
pub fn is_ipv6_str(id: &str) -> bool {
    if is_valid_ipv6_with_opt_zone(id) {
        return true;
    }
    if let Some(rest) = id.strip_prefix('[') {
        if let Some((inner, after)) = rest.split_once(']') {
            if !is_valid_ipv6_with_opt_zone(inner) {
                return false;
            }
            if after.is_empty() {
                return true;
            }
            if let Some(port) = after.strip_prefix(':') {
                return is_strict_port_u16(port);
            }
        }
    }
    false
}

#[inline]
pub fn is_ip_str(id: &str) -> bool {
    is_ipv4_str(id) || is_ipv6_str(id)
}

#[inline]
pub fn is_domain_port_str(id: &str) -> bool {
    // modified regex for RFC1123 hostname. check https://stackoverflow.com/a/106223 for original version for hostname.
    // according to [TLD List](https://data.iana.org/TLD/tlds-alpha-by-domain.txt) version 2023011700,
    // there is no digits in TLD, and length is 2~63.
    static DOMAIN_RE: std::sync::OnceLock<regex::Regex> = std::sync::OnceLock::new();
    let Some((host, port)) = id.rsplit_once(':') else {
        return false;
    };
    if !is_strict_port_u16(port) {
        return false;
    }
    DOMAIN_RE
        .get_or_init(|| {
            regex::Regex::new(
                r"(?i)^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z-]{0,61}[a-z]$",
            )
            .unwrap()
        })
        .is_match(host)
}

pub fn init_log(_is_async: bool, _name: &str) -> Option<flexi_logger::LoggerHandle> {
    static INIT: std::sync::Once = std::sync::Once::new();
    #[allow(unused_mut)]
    let mut logger_holder: Option<flexi_logger::LoggerHandle> = None;
    INIT.call_once(|| {
        // webrtc-rs reports the racing design's normal outcome at warn: cancelling the transport
        // that lost closes every gathered candidate one line at a time, and trickle means the
        // agent always checks before it holds a pair. Both read as faults beside a connection
        // that succeeded. agent_gather keeps its warn level - a STUN server it could not reach
        // is the one upstream signal that explains a session which never connected.
        #[cfg(debug_assertions)]
        {
            use env_logger::*;
            init_from_env(Env::default().filter_or(DEFAULT_FILTER_ENV, "info,reqwest=warn,hyper_util=warn,rustls=warn,webrtc-sctp=warn,webrtc=warn,webrtc_ice::agent::agent_internal=error,webrtc::peer_connection=error,smithay_client_toolkit=warn"));
        }
        #[cfg(not(debug_assertions))]
        {
            // https://docs.rs/flexi_logger/latest/flexi_logger/error_info/index.html#write
            // though async logger more efficient, but it also causes more problems, disable it for now
            let mut path = config::Config::log_path();
            #[cfg(target_os = "android")]
            if !config::Config::get_home().exists() {
                return;
            }
            if !_name.is_empty() {
                path.push(_name);
            }
            use flexi_logger::*;
            if let Ok(x) = Logger::try_with_env_or_str("debug,reqwest=warn,hyper_util=warn,rustls=warn,webrtc-sctp=warn,webrtc=warn,webrtc_ice::agent::agent_internal=error,webrtc::peer_connection=error,smithay_client_toolkit=warn") {
                logger_holder = x
                    .log_to_file(FileSpec::default().directory(path))
                    .write_mode(if _is_async {
                        WriteMode::Async
                    } else {
                        WriteMode::Direct
                    })
                    .format(opt_format)
                    .rotate(
                        // Size as well as age: rotating only daily lets one day's file grow
                        // without limit, so whoever can drive a hot log site — a peer sending
                        // malformed packets, a socket erroring in a retry loop — decides how
                        // much disk this uses. Bounding it here covers every call site at once.
                        Criterion::AgeOrSize(Age::Day, 16 * 1024 * 1024),
                        Naming::Timestamps,
                        // 90 files is ~90 days for any machine that stays under the
                        // size criterion — i.e. every ordinary install, on every platform this
                        // ships to. Raising it to protect the flood case would have bought little
                        // (a count cannot outrun a flood; only the rate limits at the log sites
                        // can) at the price of multiplying steady-state retention and disk for
                        // everyone.
                        Cleanup::KeepLogFiles(90),
                    )
                    .start()
                    .ok();
            }
        }
    });
    logger_holder
}

#[derive(Debug, Default, Deserialize, Serialize)]
pub struct VersionCheckRequest {
    #[serde(default)]
    pub os: String,
    #[serde(default)]
    pub os_version: String,
    #[serde(default)]
    pub arch: String,
    #[serde(default)]
    pub device_id: Vec<u8>,
    #[serde(default)]
    pub typ: String,
}

#[derive(Debug, Default, Deserialize, Serialize)]
pub struct VersionCheckResponse {
    #[serde(default)]
    pub url: String,
}

pub const VER_TYPE_RUSTDESK_CLIENT: &str = "rustdesk-client";
pub const VER_TYPE_RUSTDESK_SERVER: &str = "rustdesk-server";

pub fn version_check_request(typ: String) -> (VersionCheckRequest, String) {
    const URL: &str = "";

    use sysinfo::System;
    let system = System::new();
    let os = system.distribution_id();
    let os_version = system.os_version().unwrap_or_default();
    let arch = std::env::consts::ARCH.to_string();
    #[allow(deprecated)]
    let device_id = fingerprint::get_fingerprint(None, None);
    (
        VersionCheckRequest {
            os,
            os_version,
            arch,
            device_id,
            typ,
        },
        URL.to_string(),
    )
}

pub fn time_based_rand() -> u32 {
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_nanos();

    let mut x = nanos as u64;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;

    (x % 32768) as u32
}

#[cfg(test)]
mod test {
    use super::*;
    use proptest::prelude::*;
    use std::net::Ipv6Addr;

    proptest! {
        #[test]
        fn prop_addr_mangle_v4_and_v6_roundtrip_and_try_into_v4(
            v4 in any::<[u8; 4]>(),
            v6 in any::<[u16; 8]>(),
            port in any::<u16>(),
        ) {
            let a4 = SocketAddr::V4(SocketAddrV4::new(Ipv4Addr::from(v4), port));
            prop_assert_eq!(AddrMangle::decode(&AddrMangle::encode(a4)), a4);

            // IPv4-mapped IPv6 maps to IPv4; non-mapped (including IPv4-compatible ::2) stays IPv6!
            let mapped = Ipv4Addr::from(v4).to_ipv6_mapped();
            let a_mapped = SocketAddr::new(IpAddr::V6(mapped), port);
            prop_assert_eq!(AddrMangle::decode(&AddrMangle::encode(a_mapped)), a4);

            let ip6 = Ipv6Addr::from(v6);
            let a6 = SocketAddr::new(IpAddr::V6(ip6), port);
            let expected = match ip6.to_ipv4_mapped() {
                Some(inner4) if !ip6.is_loopback() => SocketAddr::new(IpAddr::V4(inner4), port),
                _ => a6,
            };
            prop_assert_eq!(AddrMangle::decode(&AddrMangle::encode(a6)), expected);
        }

        #[test]
        fn prop_addr_mangle_decode_total_no_panic(bytes in proptest::collection::vec(any::<u8>(), 0..=32)) {
            let _ = AddrMangle::decode(&bytes);
        }

        #[test]
        fn prop_ip_and_domain_validators_strict_ports_and_no_hex_false_positives(
            v4 in any::<[u8; 4]>(),
            v6 in any::<[u16; 8]>(),
            port in 1u16..=65535u16,
            bad_port in prop_oneof![Just("0".to_string()), Just("65536".to_string()), Just("99999".to_string()), Just("+80".to_string()), Just("abc".to_string())],
        ) {
            let ip4 = Ipv4Addr::from(v4);
            let s4 = ip4.to_string();
            let s4p = format!("{ip4}:{port}");
            let s4_bad = format!("{ip4}:{bad_port}");
            prop_assert!(is_ipv4_str(&s4));
            prop_assert!(is_ipv4_str(&s4p));
            prop_assert!(is_ip_str(&s4p));
            prop_assert!(!is_ipv4_str(&s4_bad));
            prop_assert!(!is_ipv6_str(&s4));

            let ip6 = Ipv6Addr::from(v6);
            let s6 = ip6.to_string();
            let s6b = format!("[{ip6}]");
            let s6p = format!("[{ip6}]:{port}");
            let s6_bad = format!("[{ip6}]:{bad_port}");
            prop_assert!(is_ipv6_str(&s6));
            prop_assert!(is_ipv6_str(&s6b));
            prop_assert!(is_ipv6_str(&s6p));
            prop_assert!(is_ip_str(&s6p));
            prop_assert!(!is_ipv6_str(&s6_bad));

            // Hex-looking hostname:port MUST NOT be misclassified as IPv6 (CE-03a).
            let hex_host = format!("dc01:{port}");
            prop_assert!(!is_ipv6_str(&hex_host));

            // Domain:port accepts only valid ports 1..=65535 (CE-03b).
            let ok_dom = format!("desk.example.com:{port}");
            let bad_dom = format!("desk.example.com:{bad_port}");
            prop_assert!(is_domain_port_str(&ok_dom));
            prop_assert!(!is_domain_port_str(&bad_dom));
        }

        #[test]
        fn prop_get_version_number_saturating_no_panic(raw in "[0-9.\\-]{0,64}") {
            let _ = get_version_number(&raw);
        }
    }

    #[test]
    fn safety_ipv4_compatible_v6_preserved_and_version_check_url_empty() {
        let compat: SocketAddr = "[::2]:21116".parse().unwrap();
        assert_eq!(try_into_v4(compat), compat);
        assert_eq!(AddrMangle::decode(&AddrMangle::encode(compat)), compat);
        assert!(is_ipv6_str("fe80::1%en0"));
        assert!(is_ipv6_str("[fe80::1%en0]:21118"));
        assert!(!is_ipv6_str("fe80::1%bad zone"));
        assert_eq!(get_version_number("1.1.10-1"), 1001101);
        let (_req, url) = version_check_request(VER_TYPE_RUSTDESK_CLIENT.to_string());
        assert!(url.is_empty());
    }
}

#[allow(unknown_lints, unexpected_cfgs)]
#[cfg(kani)]
mod kani_proofs {
    use super::*;

    #[kani::proof]
    fn prove_addr_mangle_decode_total_no_panic() {
        let bytes: [u8; 18] = kani::any();
        let len: usize = kani::any();
        kani::assume(len <= 18);
        let _ = AddrMangle::decode(&bytes[..len]);
    }

    #[kani::proof]
    fn prove_try_into_v4_only_maps_ipv4_mapped() {
        let octets: [u8; 16] = kani::any();
        let port: u16 = kani::any();
        let v6 = std::net::Ipv6Addr::from(octets);
        let mapped = try_into_v4(SocketAddr::new(IpAddr::V6(v6), port));
        let is_v4_mapped = octets[..10] == [0; 10] && octets[10] == 0xFF && octets[11] == 0xFF;
        assert_eq!(mapped.is_ipv4(), is_v4_mapped);
        assert_eq!(mapped.port(), port);
    }
}
