#[cfg(feature = "webrtc")]
use crate::webrtc::{self, is_webrtc_endpoint};
use crate::{
    config::{Config, NetworkType},
    tcp::FramedStream,
    udp::FramedSocket,
    websocket::{self, check_ws, is_ws_endpoint},
    ResultType, Stream,
};
use anyhow::Context;
use std::{net::SocketAddr, sync::Arc};
use tokio::net::{ToSocketAddrs, UdpSocket};
use tokio_socks::{IntoTargetAddr, TargetAddr};

#[inline]
pub fn check_port<T: std::string::ToString>(host: T, port: i32) -> String {
    let host = host.to_string();
    if crate::is_ipv6_str(&host) {
        if host.starts_with('[') {
            if host.ends_with(']') {
                return format!("{host}:{port}");
            }
            return host;
        }
        return format!("[{host}]:{port}");
    }
    if !host.contains(':') {
        return format!("{host}:{port}");
    }
    host
}

#[inline]
pub fn increase_port<T: std::string::ToString>(host: T, offset: i32) -> String {
    let host = host.to_string();
    if crate::is_ipv6_str(&host) {
        if let Some((prefix, port_str)) = host.split_once("]:") {
            if host.starts_with('[') && crate::is_strict_port_u16(port_str) {
                if let Ok(port) = port_str.parse::<u16>() {
                    let new_port = i64::from(port) + i64::from(offset);
                    if (1..=65535).contains(&new_port) {
                        return format!("{prefix}]:{new_port}");
                    }
                }
            }
        }
    } else if let Some((h, port_str)) = host.split_once(':') {
        if !h.is_empty() && !port_str.contains(':') && crate::is_strict_port_u16(port_str) {
            if let Ok(port) = port_str.parse::<u16>() {
                let new_port = i64::from(port) + i64::from(offset);
                if (1..=65535).contains(&new_port) {
                    return format!("{h}:{new_port}");
                }
            }
        }
    }
    host
}

pub fn split_host_port<T: std::string::ToString>(host: T) -> Option<(String, i32)> {
    let host = host.to_string();
    if crate::is_ipv6_str(&host) {
        if let Some((prefix, port_str)) = host.split_once("]:") {
            if host.starts_with('[') && crate::is_strict_port_u16(port_str) {
                if let Ok(port) = port_str.parse::<u16>() {
                    return Some((format!("{prefix}]"), i32::from(port)));
                }
            }
        }
    } else if let Some((h, port_str)) = host.split_once(':') {
        if !h.is_empty() && !port_str.contains(':') && crate::is_strict_port_u16(port_str) {
            if let Ok(port) = port_str.parse::<u16>() {
                return Some((h.to_string(), i32::from(port)));
            }
        }
    }
    None
}

pub fn test_if_valid_server(host: &str, test_with_proxy: bool) -> String {
    let host = check_port(host, 0);
    use std::net::ToSocketAddrs;

    if test_with_proxy && NetworkType::ProxySocks == Config::get_network_type() {
        test_if_valid_server_for_proxy_(&host)
    } else {
        match host.to_socket_addrs() {
            Err(err) => err.to_string(),
            Ok(_) => "".to_owned(),
        }
    }
}

#[inline]
pub fn test_if_valid_server_for_proxy_(host: &str) -> String {
    // `&host.into_target_addr()` is defined in `tokio-socs`, but is a common pattern for testing,
    // it can be used for both `socks` and `http` proxy.
    match &host.into_target_addr() {
        Err(err) => err.to_string(),
        Ok(_) => "".to_owned(),
    }
}

pub trait IsResolvedSocketAddr {
    fn resolve(&self) -> Option<&SocketAddr>;
}

impl IsResolvedSocketAddr for SocketAddr {
    fn resolve(&self) -> Option<&SocketAddr> {
        Some(self)
    }
}

impl IsResolvedSocketAddr for String {
    fn resolve(&self) -> Option<&SocketAddr> {
        None
    }
}

impl IsResolvedSocketAddr for &str {
    fn resolve(&self) -> Option<&SocketAddr> {
        None
    }
}

// This function checks if the target is a websocket endpoint and connects accordingly.
#[inline]
pub async fn connect_tcp<
    't,
    T: IntoTargetAddr<'t> + ToSocketAddrs + IsResolvedSocketAddr + std::fmt::Display,
>(
    target: T,
    ms_timeout: u64,
) -> ResultType<crate::Stream> {
    #[cfg(feature = "webrtc")]
    if is_webrtc_endpoint(&target.to_string()) {
        return Ok(Stream::WebRTC(
            webrtc::WebRTCStream::new(&target.to_string(), false, ms_timeout).await?,
        ));
    }
    let target_str = check_ws(&target.to_string());
    if is_ws_endpoint(&target_str) {
        return Ok(Stream::WebSocket(
            websocket::WsFramedStream::new(target_str, None, ms_timeout).await?,
        ));
    }
    connect_tcp_local(target, None, ms_timeout).await
}

// This function connects directly to the target without checking for websocket endpoints.
pub async fn connect_tcp_local<
    't,
    T: IntoTargetAddr<'t> + ToSocketAddrs + IsResolvedSocketAddr + std::fmt::Display,
>(
    target: T,
    local: Option<SocketAddr>,
    ms_timeout: u64,
) -> ResultType<Stream> {
    if let Some(conf) = Config::get_socks() {
        return Ok(Stream::Tcp(
            FramedStream::connect(target, local, &conf, ms_timeout).await?,
        ));
    }

    if let Some(target_addr) = target.resolve() {
        if let Some(local_addr) = local {
            if local_addr.is_ipv6() && target_addr.is_ipv4() {
                let resolved_target = query_nip_io(target_addr).await?;
                return Ok(Stream::Tcp(
                    FramedStream::new(resolved_target, Some(local_addr), ms_timeout).await?,
                ));
            }
        }
    }

    Ok(Stream::Tcp(
        FramedStream::new(target, local, ms_timeout).await?,
    ))
}

#[inline]
pub fn is_ipv4(target: &TargetAddr<'_>) -> bool {
    match target {
        TargetAddr::Ip(addr) => addr.is_ipv4(),
        _ => true,
    }
}

#[inline]
pub async fn query_nip_io(addr: &SocketAddr) -> ResultType<SocketAddr> {
    tokio::net::lookup_host(format!("{}.nip.io:{}", addr.ip(), addr.port()))
        .await?
        .find(|x| x.is_ipv6())
        .context("Failed to get ipv6 from nip.io")
}

#[inline]
pub fn ipv4_to_ipv6(addr: String, ipv4: bool) -> String {
    if !ipv4 && crate::is_ipv4_str(&addr) {
        if let Some(ip) = addr.split(':').next() {
            return addr.replace(ip, &format!("{ip}.nip.io"));
        }
    }
    addr
}

/// The resolver's preferred address for `target`: first in getaddrinfo's RFC 6724 order, so NAT64's
/// synthesized IPv6 leads on a v6-only host. Preferred, not proven reachable: what `test_target`
/// falls back to, and what the controller's NAT test takes as is to spare itself the proof.
async fn resolve_target(target: &str) -> ResultType<SocketAddr> {
    tokio::net::lookup_host(target)
        .await?
        .next()
        .context(format!("Failed to look up host for {target}"))
}

/// The address of `target` a TCP connection reaches, the resolver's candidates tried in order until
/// one answers: an AAAA the server refuses is passed over for its A record, which the order alone
/// would not do. For the rendezvous registration and the punch reply, which live on what it picks.
async fn test_target(target: &str) -> ResultType<SocketAddr> {
    if let Ok(Ok(s)) = super::timeout(1000, tokio::net::TcpStream::connect(target)).await {
        if let Ok(addr) = s.peer_addr() {
            return Ok(addr);
        }
    }
    resolve_target(target).await
}

#[inline]
pub async fn new_direct_udp_for(target: &str) -> ResultType<(Arc<UdpSocket>, SocketAddr)> {
    let peer_addr = test_target(target).await?;
    let local_addr = Config::get_any_listen_addr(peer_addr.is_ipv4());
    let socket = UdpSocket::bind(local_addr).await?;
    Ok((Arc::new(socket), peer_addr))
}

/// `new_direct_udp_for` on the resolver's preferred address, with no handshake to prove it and a
/// second at most for the lookup: for the controller's NAT test, once per connection, where the
/// proof cost a round trip right before the connection it then opens to the same host.
#[inline]
pub async fn new_direct_udp_for_unverified(
    target: &str,
) -> ResultType<(Arc<UdpSocket>, SocketAddr)> {
    let peer_addr = super::timeout(1000, resolve_target(target)).await??;
    let local_addr = Config::get_any_listen_addr(peer_addr.is_ipv4());
    let socket = UdpSocket::bind(local_addr).await?;
    Ok((Arc::new(socket), peer_addr))
}

#[inline]
pub async fn new_udp_for(
    target: &str,
    ms_timeout: u64,
) -> ResultType<(FramedSocket, TargetAddr<'static>)> {
    let (ipv4, target) = if NetworkType::Direct == Config::get_network_type() {
        let addr = test_target(target).await?;
        (addr.is_ipv4(), addr.into_target_addr()?)
    } else {
        (true, target.into_target_addr()?)
    };
    Ok((
        new_udp(Config::get_any_listen_addr(ipv4), ms_timeout).await?,
        target.to_owned(),
    ))
}

async fn new_udp<T: ToSocketAddrs>(local: T, ms_timeout: u64) -> ResultType<FramedSocket> {
    match Config::get_socks() {
        None => Ok(FramedSocket::new(local).await?),
        Some(conf) => {
            let socket = FramedSocket::new_proxy(
                conf.proxy.as_str(),
                local,
                conf.username.as_str(),
                conf.password.as_str(),
                ms_timeout,
            )
            .await?;
            Ok(socket)
        }
    }
}

pub async fn rebind_udp_for(
    target: &str,
) -> ResultType<Option<(FramedSocket, TargetAddr<'static>)>> {
    if Config::get_network_type() != NetworkType::Direct {
        return Ok(None);
    }
    let addr = test_target(target).await?;
    let v4 = addr.is_ipv4();
    Ok(Some((
        FramedSocket::new(Config::get_any_listen_addr(v4)).await?,
        addr.into_target_addr()?.to_owned(),
    )))
}

#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;
    use std::net::{Ipv4Addr, Ipv6Addr};

    proptest! {
        #[test]
        fn prop_check_split_and_increase_port_algebraic_roundtrip(
            v4 in any::<[u8; 4]>(),
            v6 in any::<[u16; 8]>(),
            port in 1u16..=65535u16,
            offset in -100_000i32..=100_000i32,
        ) {
            let ip4 = Ipv4Addr::from(v4);
            let with4 = check_port(ip4.to_string(), i32::from(port));
            prop_assert_eq!(split_host_port(&with4), Some((ip4.to_string(), i32::from(port))));
            prop_assert_eq!(check_port(&with4, 9999), with4.clone());

            let inc4 = increase_port(&with4, offset);
            let expected_p = i64::from(port) + i64::from(offset);
            if (1..=65535).contains(&expected_p) {
                prop_assert_eq!(split_host_port(&inc4), Some((ip4.to_string(), expected_p as i32)));
            } else {
                prop_assert_eq!(inc4, with4);
            }

            let ip6 = Ipv6Addr::from(v6);
            let bare6 = check_port(ip6.to_string(), i32::from(port));
            let brk6 = check_port(format!("[{ip6}]"), i32::from(port));
            prop_assert_eq!(&bare6, &brk6);
            prop_assert_eq!(split_host_port(&bare6), Some((format!("[{ip6}]"), i32::from(port))));

            let inc6 = increase_port(&bare6, offset);
            if (1..=65535).contains(&expected_p) {
                prop_assert_eq!(split_host_port(&inc6), Some((format!("[{ip6}]"), expected_p as i32)));
            } else {
                prop_assert_eq!(inc6, bare6);
            }
        }

        #[test]
        fn prop_ipv4_to_ipv6_deterministic_and_proxy_target_valid(
            v4 in any::<[u8; 4]>(),
            port in 1u16..=65535u16,
        ) {
            let ip4 = Ipv4Addr::from(v4).to_string();
            prop_assert_eq!(ipv4_to_ipv6(ip4.clone(), true), ip4.clone());
            let nip = ipv4_to_ipv6(ip4.clone(), false);
            prop_assert_eq!(nip, format!("{ip4}.nip.io"));
            let host_port = format!("{ip4}:{port}");
            prop_assert_eq!(ipv4_to_ipv6(host_port.clone(), false), format!("{ip4}.nip.io:{port}"));
            prop_assert!(test_if_valid_server_for_proxy_(&host_port).is_empty());
        }
    }
}
