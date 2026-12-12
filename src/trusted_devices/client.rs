use super::TOKEN_BYTES;
use base::message_proto::{login_response, message, LoginResponse, Message};
use hbb_common::{
    anyhow::anyhow,
    bail,
    config::{Config, PeerConfig, PeerInfoSerde, RELAY_PORT, RENDEZVOUS_PORT},
    password_security::symmetric_crypt,
    socket_client::{check_port, split_host_port},
    tokio, ResultType,
};
use serde_derive::{Deserialize, Serialize};
use std::convert::TryInto;

#[derive(Default)]
pub struct Session {
    credentials: Option<Credentials>,
    supported: bool,
    requested: bool,
    legacy: bool,
}

impl Session {
    pub async fn respond(
        &mut self,
        response: LoginResponse,
        interface: &impl crate::client::Interface,
    ) -> LoginResponse {
        match self.response(&response).await {
            Ok(supported) => {
                interface.get_lch().write().unwrap().enable_trusted_devices = supported
            }
            Err(error) => {
                interface.get_lch().write().unwrap().enable_trusted_devices = false;
                const ERROR_LOG_INTERVAL: std::time::Duration = std::time::Duration::from_secs(30);
                hbb_common::throttled_log!(
                    ERROR_LOG_INTERVAL,
                    error,
                    "Trusted-device storage: {error}"
                );
                interface.msgbox(
                    "custom-error-trusted-device",
                    "Error",
                    &format!("Trusted-device storage: {error}"),
                    "",
                );
            }
        }
        response
    }

    pub fn new(
        login: &crate::client::LoginConfigHandler,
        secured: bool,
        key: Option<&[u8]>,
    ) -> ResultType<Self> {
        let peer_id = login.get_id();
        if crate::common::is_direct_ip_access(peer_id.trim()) {
            return Ok(Self {
                credentials: Some(Credentials::direct_ip(peer_id)),
                ..Default::default()
            });
        }
        let Some(key) = key.filter(|_| secured) else {
            return Ok(Self::default());
        };
        let servers = login
            .other_server
            .as_ref()
            .map(|(_, server, _)| vec![server.clone()])
            .unwrap_or_else(Config::get_rendezvous_servers);
        let Some(namespace) = normalize_rendezvous_namespace(servers)? else {
            return Ok(Self::default());
        };
        let credentials = Credentials::new(peer_id.to_owned(), namespace, key)?;
        Ok(Self {
            credentials: Some(credentials),
            ..Default::default()
        })
    }

    pub async fn login(&mut self, mut message: Message) -> ResultType<Message> {
        self.supported = false;
        self.requested = false;
        self.legacy = false;
        if let (Some(credentials), Some(message::Union::LoginRequest(request))) =
            (self.credentials.clone(), message.union.as_mut())
        {
            request.trusted_device_v2_supported = true;
            self.legacy = !request.hwid.is_empty();
            if !request.password.is_empty() {
                request.trusted_device_v2_token.clear();
                let token = match tokio::task::spawn_blocking(move || credentials.load()).await? {
                    Ok(token) => token.unwrap_or_default(),
                    Err(error) => {
                        self.credentials = None;
                        self.legacy = false;
                        request.trusted_device_v2_supported = false;
                        const LOG_INTERVAL: std::time::Duration =
                            std::time::Duration::from_secs(30);
                        hbb_common::throttled_log!(LOG_INTERVAL, warn,
                            "Trusted-device credential unavailable; using normal authentication for this connection: {error}");
                        return Ok(message);
                    }
                };
                request.trusted_device_v2_token = token.into();
            }
        }
        Ok(message)
    }

    pub fn outgoing(&mut self, mut message: Message) -> Message {
        if let Some(message::Union::Auth2fa(auth)) = message.union.as_mut() {
            self.legacy = false;
            auth.trust_this_device &= self.supported && self.credentials.is_some();
            self.requested = auth.trust_this_device;
        }
        message
    }

    pub async fn response(&mut self, response: &LoginResponse) -> ResultType<bool> {
        self.supported = response.trusted_device_v2_supported && self.credentials.is_some();
        let Some(credentials) = self.credentials.clone() else {
            return Ok(false);
        };
        if let Some(login_response::Union::PeerInfo(info)) = response.union.as_ref() {
            let token = response.trusted_device_v2_token.to_vec();
            if self.requested && token.is_empty() {
                bail!("Login succeeded, but the host did not remember this device");
            }
            if !token.is_empty() {
                if !self.requested && !(self.legacy && response.trusted_device_v2_supported) {
                    bail!("Host returned an unsolicited trusted-device credential");
                }
                let info = PeerInfoSerde {
                    username: info.username.clone(),
                    hostname: info.hostname.clone(),
                    platform: info.platform.clone(),
                };
                tokio::task::spawn_blocking(move || credentials.save(&token, info)).await??;
            }
        }
        Ok(self.supported)
    }
}

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
struct Issuer {
    namespace: String,
    public_key: Option<[u8; TOKEN_BYTES]>,
}

#[derive(Serialize, Deserialize)]
struct SavedToken {
    issuer: Issuer,
    ciphertext: Vec<u8>,
}

#[derive(Clone)]
pub(super) struct Credentials {
    peer_id: String,
    legacy_peer_id: Option<String>,
    issuer: Issuer,
}

fn canonical_direct_ip_key(peer_id: &str) -> String {
    use std::net::{IpAddr, Ipv6Addr, SocketAddr};

    let trimmed = peer_id.trim().to_ascii_lowercase();
    let default_port = (RELAY_PORT + 1) as u16;
    if let Ok(sock) = trimmed.parse::<SocketAddr>() {
        return match sock {
            SocketAddr::V4(v4) => format!("{}:{}", v4.ip(), v4.port()),
            SocketAddr::V6(v6) => format!("[{}]:{}", v6.ip(), v6.port()),
        };
    }
    if let Ok(ip) = trimmed.parse::<IpAddr>() {
        return match ip {
            IpAddr::V4(v4) => format!("{v4}:{default_port}"),
            IpAddr::V6(v6) => format!("[{v6}]:{default_port}"),
        };
    }
    if let Some(inner) = trimmed
        .strip_prefix('[')
        .and_then(|s| s.strip_suffix(']'))
    {
        if let Ok(v6) = inner.parse::<Ipv6Addr>() {
            return format!("[{v6}]:{default_port}");
        }
    }
    if hbb_common::is_ip_str(&trimmed) {
        check_port(trimmed, RELAY_PORT + 1)
    } else {
        trimmed
    }
}

pub(super) fn normalize_direct_ip_namespace(peer_id: &str) -> String {
    format!("direct-ip:{}", canonical_direct_ip_key(peer_id))
}

fn normalize_rendezvous_server_entry(raw: &str) -> Option<String> {
    use std::net::{IpAddr, Ipv6Addr, SocketAddr};

    let trimmed = raw.trim().to_ascii_lowercase();
    if trimmed.is_empty() {
        return None;
    }
    if let Ok(sock) = trimmed.parse::<SocketAddr>() {
        return Some(match sock {
            SocketAddr::V4(v4) if i32::from(v4.port()) == RENDEZVOUS_PORT => v4.ip().to_string(),
            SocketAddr::V4(v4) => format!("{}:{}", v4.ip(), v4.port()),
            SocketAddr::V6(v6) if i32::from(v6.port()) == RENDEZVOUS_PORT => {
                format!("[{}]", v6.ip())
            }
            SocketAddr::V6(v6) => format!("[{}]:{}", v6.ip(), v6.port()),
        });
    }
    if let Ok(ip) = trimmed.parse::<IpAddr>() {
        return Some(match ip {
            IpAddr::V4(v4) => v4.to_string(),
            IpAddr::V6(v6) => format!("[{v6}]"),
        });
    }
    if let Some(inner) = trimmed
        .strip_prefix('[')
        .and_then(|s| s.strip_suffix(']'))
    {
        if let Ok(v6) = inner.parse::<Ipv6Addr>() {
            return Some(format!("[{v6}]"));
        }
    }
    let with_port = check_port(&trimmed, RENDEZVOUS_PORT);
    if let Some((host, port)) = split_host_port(&with_port) {
        if port == RENDEZVOUS_PORT {
            return Some(host);
        }
        return Some(format!("{host}:{port}"));
    }
    Some(trimmed)
}

pub(super) fn normalize_rendezvous_namespace(servers: Vec<String>) -> ResultType<Option<String>> {
    let mut normalized: Vec<String> = servers
        .into_iter()
        .filter_map(|s| normalize_rendezvous_server_entry(&s))
        .collect();
    if normalized.is_empty() {
        return Ok(None);
    }
    normalized.sort();
    normalized.dedup();
    Ok(Some(serde_json::to_string(&normalized)?))
}

impl Credentials {
    pub(super) fn direct_ip(peer_id: &str) -> Self {
        let canonical = canonical_direct_ip_key(peer_id);
        let legacy_peer_id = (peer_id != canonical).then(|| peer_id.to_owned());
        Self {
            peer_id: canonical.clone(),
            legacy_peer_id,
            issuer: Issuer {
                namespace: format!("direct-ip:{canonical}"),
                public_key: None,
            },
        }
    }

    pub fn new(peer_id: String, namespace: String, public_key: &[u8]) -> ResultType<Self> {
        Ok(Self {
            peer_id,
            legacy_peer_id: None,
            issuer: Issuer {
                namespace,
                public_key: Some(
                    public_key
                        .try_into()
                        .map_err(|_| anyhow!("Invalid trusted host public key"))?,
                ),
            },
        })
    }

    pub fn load(&self) -> ResultType<Option<Vec<u8>>> {
        let mut value = PeerConfig::get_trusted_device_v2(&self.peer_id)?;
        if value.is_empty() {
            if let Some(legacy) = self.legacy_peer_id.as_deref() {
                value = PeerConfig::get_trusted_device_v2(legacy)?;
            }
        }
        match self.decode(&value) {
            Ok(token) => Ok(token),
            Err(error) => {
                const LOG_INTERVAL: std::time::Duration = std::time::Duration::from_secs(30);
                hbb_common::throttled_log!(LOG_INTERVAL, warn,
                    "Ignoring invalid trusted-device credential; re-enrollment is available: {error}");
                Ok(None)
            }
        }
    }

    fn decode(&self, value: &str) -> ResultType<Option<Vec<u8>>> {
        if value.is_empty() {
            return Ok(None);
        }
        let saved: SavedToken = serde_json::from_str(value)
            .map_err(|_| anyhow!("Invalid stored trusted-device credential"))?;
        if saved.issuer != self.issuer {
            return Ok(None);
        }
        let token = symmetric_crypt(&saved.ciphertext, false)
            .map_err(|_| anyhow!("Could not decrypt trusted-device credential"))?;
        if token.len() != TOKEN_BYTES {
            bail!("Invalid stored trusted-device credential");
        }
        Ok(Some(token))
    }

    pub fn save(&self, token: &[u8], info: PeerInfoSerde) -> ResultType<()> {
        if token.len() != TOKEN_BYTES {
            bail!("Invalid issued trusted-device credential");
        }
        let ciphertext = symmetric_crypt(token, true)
            .map_err(|_| anyhow!("Could not encrypt trusted-device credential"))?;
        let saved = SavedToken {
            issuer: self.issuer.clone(),
            ciphertext,
        };
        PeerConfig::set_trusted_device_v2(&self.peer_id, serde_json::to_string(&saved)?, info)
    }
}
