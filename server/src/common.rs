use base64::{engine::general_purpose::STANDARD as BASE64_STANDARD, Engine as _};
use clap::App;
use hbb_common::{
    anyhow::{bail, Context, Result},
    log, ResultType,
};
use ini::Ini;
use sodiumoxide::crypto::sign;
use std::{
    fs::OpenOptions,
    io::{ErrorKind, Read, Write},
    net::{IpAddr, Ipv6Addr, SocketAddr},
    path::Path,
    time::Instant,
};

#[allow(dead_code)]
pub(crate) fn get_expired_time() -> Instant {
    let now = Instant::now();
    now.checked_sub(std::time::Duration::from_secs(3600))
        .unwrap_or(now)
}

fn is_strict_port(port_str: &str) -> bool {
    !port_str.is_empty()
        && port_str.bytes().all(|b| b.is_ascii_digit())
        && matches!(port_str.parse::<u16>(), Ok(port) if port >= 1)
}

#[allow(dead_code)]
pub(crate) fn test_if_valid_server(host: &str, name: &str) -> ResultType<SocketAddr> {
    use std::net::ToSocketAddrs;
    let host = host.trim();
    if host.is_empty() {
        bail!("Empty {} address", name);
    }
    let res = if let Ok(ip) = host.parse::<IpAddr>() {
        Ok(SocketAddr::new(ip, 0))
    } else if let Some(rest) = host.strip_prefix('[') {
        let Some((inner, after)) = rest.split_once(']') else {
            bail!("Invalid {} {}", name, host);
        };
        let ip = inner
            .parse::<Ipv6Addr>()
            .with_context(|| format!("Invalid {} {}", name, host))?;
        if after.is_empty() {
            Ok(SocketAddr::new(IpAddr::V6(ip), 0))
        } else if let Some(port_str) = after.strip_prefix(':') {
            if !is_strict_port(port_str) {
                bail!("Invalid {} {}", name, host);
            }
            let port = port_str.parse::<u16>()?;
            Ok(SocketAddr::new(IpAddr::V6(ip), port))
        } else {
            bail!("Invalid {} {}", name, host);
        }
    } else if host.contains('[') || host.contains(']') {
        bail!("Invalid {} {}", name, host);
    } else if let Some((h, port_str)) = host.rsplit_once(':') {
        if h.is_empty() || h.contains(':') || !is_strict_port(port_str) {
            bail!("Invalid {} {}", name, host);
        }
        host.to_socket_addrs()?
            .next()
            .with_context(|| format!("Invalid {} {}", name, host))
    } else {
        format!("{host}:0")
            .to_socket_addrs()?
            .next()
            .with_context(|| format!("Invalid {} {}", name, host))
    };
    if res.is_err() {
        log::error!("Invalid {} {}: {:?}", name, host, res);
    }
    res
}

#[allow(dead_code)]
pub(crate) fn normalize_server_entry(host: &str) -> String {
    let host = host.trim();
    if let Some(inner) = host.strip_prefix('[').and_then(|s| s.strip_suffix(']')) {
        if inner.parse::<Ipv6Addr>().is_ok() {
            return inner.to_owned();
        }
    }
    host.to_owned()
}

#[allow(dead_code)]
pub(crate) fn format_host_with_default_port(host: &str, default_port: u16) -> String {
    let host = host.trim();
    if host.is_empty() {
        return String::new();
    }
    if host.parse::<Ipv6Addr>().is_ok() {
        return format!("[{host}]:{default_port}");
    }
    if let Some(rest) = host.strip_prefix('[') {
        if let Some((inner, after)) = rest.split_once(']') {
            if inner.parse::<Ipv6Addr>().is_ok() {
                if after.is_empty() {
                    return format!("[{inner}]:{default_port}");
                }
                if let Some(port_str) = after.strip_prefix(':') {
                    if is_strict_port(port_str) {
                        return format!("[{inner}]:{port_str}");
                    }
                }
            }
        }
        return String::new();
    }
    if host.contains('[') || host.contains(']') {
        return String::new();
    }
    if let Some((h, port_str)) = host.rsplit_once(':') {
        if !h.is_empty() && !h.contains(':') && is_strict_port(port_str) {
            return format!("{h}:{port_str}");
        }
        return String::new();
    }
    format!("{host}:{default_port}")
}

#[allow(dead_code)]
pub(crate) fn parse_forwarded_ip(header_value: &str) -> Option<IpAddr> {
    let first = header_value.split(',').next()?.trim();
    if first.is_empty() {
        return None;
    }
    if let Ok(ip) = first.parse::<IpAddr>() {
        return Some(ip);
    }
    if let Ok(sock) = first.parse::<SocketAddr>() {
        return Some(sock.ip());
    }
    if let Some(inner) = first.strip_prefix('[').and_then(|s| s.strip_suffix(']')) {
        if let Ok(v6) = inner.parse::<Ipv6Addr>() {
            return Some(IpAddr::V6(v6));
        }
    }
    None
}

#[allow(dead_code)]
pub(crate) fn get_servers(s: &str, tag: &str) -> Vec<String> {
    let servers: Vec<String> = s
        .split(',')
        .map(str::trim)
        .filter(|x| !x.is_empty() && test_if_valid_server(x, tag).is_ok())
        .map(normalize_server_entry)
        .collect();
    log::info!("{}={:?}", tag, servers);
    servers
}

#[allow(dead_code)]
#[inline]
pub(crate) fn arg_name(name: &str) -> String {
    name.to_uppercase().replace('_', "-")
}

pub fn load_env_file(path: impl AsRef<Path>) {
    let Ok(v) = Ini::load_from_file(path) else {
        return;
    };
    let Some(section) = v.section(None::<String>) else {
        return;
    };
    for (k, v) in section.iter() {
        let normalized = arg_name(k);
        let underscored = normalized.replace('-', "_");
        if std::env::var_os(&normalized).is_some() || std::env::var_os(&underscored).is_some() {
            continue;
        }
        std::env::set_var(&normalized, v);
        if underscored != normalized {
            std::env::set_var(&underscored, v);
        }
    }
}

#[allow(dead_code)]
pub fn init_args(args: &str, name: &str, about: &str) {
    let matches = App::new(name)
        .version(crate::version::VERSION)
        .author("RustDeskX")
        .about(about)
        .args_from_usage(args)
        .get_matches();
    if let Some(config) = matches.value_of("config") {
        load_env_file(config);
    }
    load_env_file(".env");
    for (k, v) in matches.args {
        if let Some(v) = v.vals.first() {
            std::env::set_var(arg_name(k), v.to_string_lossy().to_string());
        }
    }
}

#[allow(dead_code)]
#[inline]
pub fn get_arg(name: &str) -> String {
    get_arg_or(name, "".to_owned())
}

#[allow(dead_code)]
#[inline]
pub fn get_arg_or(name: &str, default: String) -> String {
    let hyphenated = arg_name(name);
    if let Ok(v) = std::env::var(&hyphenated) {
        return v;
    }
    let underscored = hyphenated.replace('-', "_");
    std::env::var(&underscored).unwrap_or(default)
}

fn create_file_with_mode(path: &Path, create_new: bool, mode: u32) -> std::io::Result<std::fs::File> {
    let mut opts = OpenOptions::new();
    opts.write(true);
    if create_new {
        opts.create_new(true);
    } else {
        opts.create(true).truncate(true);
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(mode);
    }
    #[cfg(not(unix))]
    let _ = mode;
    opts.open(path)
}

fn write_file_atomic(dir: &Path, target: &Path, data: &[u8], mode: u32) -> ResultType<()> {
    let tmp_name = format!(
        ".{}.{}.{}.tmp",
        target
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("key"),
        std::process::id(),
        uuid::Uuid::new_v4()
    );
    let tmp_path = dir.join(tmp_name);
    let write_res = (|| -> ResultType<()> {
        let mut f = create_file_with_mode(&tmp_path, true, mode)?;
        f.write_all(data)?;
        f.sync_all()?;
        Ok(())
    })();
    if let Err(err) = write_res {
        let _ = std::fs::remove_file(&tmp_path);
        return Err(err);
    }
    if let Err(err) = std::fs::rename(&tmp_path, target) {
        let _ = std::fs::remove_file(&tmp_path);
        return Err(err.into());
    }
    Ok(())
}

fn ensure_public_key_file(dir: &Path, pub_path: &Path, pk: &str) {
    let needs_write = match std::fs::read_to_string(pub_path) {
        Ok(existing) => existing.trim() != pk,
        Err(_) => true,
    };
    if needs_write {
        if let Err(err) = write_file_atomic(dir, pub_path, pk.as_bytes(), 0o644) {
            log::warn!("Failed to write public key {}: {}", pub_path.display(), err);
        }
    }
}

fn read_existing_sk_in_dir(dir: &Path) -> ResultType<Option<(String, sign::SecretKey)>> {
    let sk_path = dir.join("id_ed25519");
    let pub_path = dir.join("id_ed25519.pub");
    let mut file = match std::fs::File::open(&sk_path) {
        Ok(f) => f,
        Err(err) if err.kind() == ErrorKind::NotFound => return Ok(None),
        Err(err) => {
            return Err(err).with_context(|| format!("Failed to open {}", sk_path.display()));
        }
    };
    let mut contents = String::new();
    file.read_to_string(&mut contents)
        .with_context(|| format!("Failed to read {}", sk_path.display()))?;
    let contents = contents.trim();
    let sk = BASE64_STANDARD.decode(contents).unwrap_or_default();
    if sk.len() != sign::SECRETKEYBYTES {
        bail!("Malformed private key in {}.", sk_path.display());
    }
    let mut tmp = [0u8; sign::SECRETKEYBYTES];
    tmp[..].copy_from_slice(&sk);
    let pk = BASE64_STANDARD.encode(&tmp[sign::SECRETKEYBYTES / 2..]);
    ensure_public_key_file(dir, &pub_path, &pk);
    log::info!("Private key comes from {}", sk_path.display());
    Ok(Some((pk, sign::SecretKey(tmp))))
}

pub fn load_or_gen_sk_in_dir(dir: &Path, wait_ms: u64) -> ResultType<(String, sign::SecretKey)> {
    let sk_path = dir.join("id_ed25519");
    let pub_path = dir.join("id_ed25519.pub");
    if wait_ms > 0 && !sk_path.exists() {
        std::thread::sleep(std::time::Duration::from_millis(wait_ms));
    }
    if let Some(existing) = read_existing_sk_in_dir(dir)? {
        return Ok(existing);
    }

    let gen_func = || {
        let (tmp, sk) = sign::gen_keypair();
        (BASE64_STANDARD.encode(tmp), sk)
    };
    let (mut pk, mut sk) = gen_func();
    for _ in 0..300 {
        if !pk.contains('/') && !pk.contains(':') {
            break;
        }
        (pk, sk) = gen_func();
    }
    let sk_b64 = BASE64_STANDARD.encode(&sk);

    // Atomically publish the private key so concurrent hbbs/hbbr startups cannot
    // observe a truncated file or overwrite each other's keypair.
    let tmp_sk_path = dir.join(format!(
        ".id_ed25519.{}.{}.tmp",
        std::process::id(),
        uuid::Uuid::new_v4()
    ));
    let tmp_res = (|| -> ResultType<()> {
        let mut f = create_file_with_mode(&tmp_sk_path, true, 0o600)?;
        f.write_all(sk_b64.as_bytes())?;
        f.sync_all()?;
        Ok(())
    })();
    if let Err(err) = tmp_res {
        let _ = std::fs::remove_file(&tmp_sk_path);
        return Err(err);
    }

    let link_res = std::fs::hard_link(&tmp_sk_path, &sk_path);
    let _ = std::fs::remove_file(&tmp_sk_path);
    match link_res {
        Ok(()) => {
            ensure_public_key_file(dir, &pub_path, &pk);
            log::info!(
                "Private/public key written to {}/{}",
                sk_path.display(),
                pub_path.display()
            );
            log::debug!("Public key: {}", pk);
            Ok((pk, sk))
        }
        Err(err) if err.kind() == ErrorKind::AlreadyExists => read_existing_sk_in_dir(dir)?
            .with_context(|| format!("Key file {} disappeared during concurrent creation", sk_path.display())),
        Err(_) => {
            // Fallback for filesystems that do not support hard links.
            match create_file_with_mode(&sk_path, true, 0o600) {
                Ok(mut f) => {
                    f.write_all(sk_b64.as_bytes())?;
                    f.sync_all()?;
                    ensure_public_key_file(dir, &pub_path, &pk);
                    log::info!(
                        "Private/public key written to {}/{}",
                        sk_path.display(),
                        pub_path.display()
                    );
                    Ok((pk, sk))
                }
                Err(err) if err.kind() == ErrorKind::AlreadyExists => {
                    read_existing_sk_in_dir(dir)?.with_context(|| {
                        format!(
                            "Key file {} disappeared during concurrent creation",
                            sk_path.display()
                        )
                    })
                }
                Err(err) => Err(err).with_context(|| {
                    format!("Failed to create private key {}", sk_path.display())
                }),
            }
        }
    }
}

pub fn resolve_server_key_in_dir(
    dir: &Path,
    raw_key: &str,
    wait_ms: u64,
    load_signing_key_when_empty: bool,
) -> ResultType<(String, Option<sign::SecretKey>)> {
    let mut out_sk = None;
    let mut key = raw_key.trim().to_owned();
    if let Ok(sk) = BASE64_STANDARD.decode(&key) {
        if sk.len() == sign::SECRETKEYBYTES {
            log::info!("The key is a crypto private key");
            key = BASE64_STANDARD.encode(&sk[(sign::SECRETKEYBYTES / 2)..]);
            let mut tmp = [0u8; sign::SECRETKEYBYTES];
            tmp[..].copy_from_slice(&sk);
            out_sk = Some(sign::SecretKey(tmp));
        }
    }

    if key == "-" || key == "_" {
        let (pk, sk) = load_or_gen_sk_in_dir(dir, wait_ms)
            .context("Mandatory key enforcement (-k _ / -k -) failed: unable to load or generate id_ed25519")?;
        if pk.is_empty() {
            bail!("Mandatory key enforcement (-k _ / -k -) produced an empty public key");
        }
        key = pk;
        out_sk = Some(sk);
    } else if key.is_empty() {
        if load_signing_key_when_empty {
            match load_or_gen_sk_in_dir(dir, wait_ms) {
                Ok((_, sk)) => out_sk = Some(sk),
                Err(err) => log::warn!("Unable to load optional signing key: {}", err),
            }
        }
    } else if out_sk.is_none() {
        if let Ok(Some((existing_pk, existing_sk))) = read_existing_sk_in_dir(dir) {
            if existing_pk == key {
                out_sk = Some(existing_sk);
            }
        }
    }

    if !key.is_empty() {
        log::info!("Key: {}", key);
    }
    Ok((key, out_sk))
}

#[cfg(unix)]
pub async fn listen_signal() -> Result<()> {
    use hbb_common::tokio;
    use hbb_common::tokio::signal::unix::{signal, SignalKind};

    tokio::spawn(async {
        let mut s = signal(SignalKind::terminate())?;
        let terminate = s.recv();
        let mut s = signal(SignalKind::interrupt())?;
        let interrupt = s.recv();
        let mut s = signal(SignalKind::quit())?;
        let quit = s.recv();

        tokio::select! {
            _ = terminate => {
                log::info!("signal terminate");
            }
            _ = interrupt => {
                log::info!("signal interrupt");
            }
            _ = quit => {
                log::info!("signal quit");
            }
        }
        Ok(())
    })
    .await?
}

#[cfg(not(unix))]
pub async fn listen_signal() -> Result<()> {
    let () = std::future::pending().await;
    unreachable!();
}

#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;
    use std::net::Ipv4Addr;

    proptest! {
        #[test]
        fn prop_arg_name_uppercase_and_no_underscores(raw in "[a-zA-Z0-9_\\-]{1,32}") {
            let norm = arg_name(&raw);
            prop_assert!(!norm.contains('_'));
            prop_assert_eq!(norm.as_str(), norm.to_ascii_uppercase());
            prop_assert_eq!(arg_name(&norm), norm);
        }

        #[test]
        fn prop_format_host_with_default_port_ipv4_ipv6_idempotent(
            v4 in any::<[u8; 4]>(),
            v6 in any::<[u16; 8]>(),
            default_port in 1u16..=65535u16,
            explicit_port in 1u16..=65535u16,
        ) {
            let ip4 = Ipv4Addr::from(v4);
            let formatted4 = format_host_with_default_port(&ip4.to_string(), default_port);
            prop_assert_eq!(&formatted4, &format!("{ip4}:{default_port}"));
            prop_assert_eq!(format_host_with_default_port(&formatted4, explicit_port), formatted4);

            let ip6 = Ipv6Addr::from(v6);
            let bare6 = format_host_with_default_port(&ip6.to_string(), default_port);
            let bracketed6 = format_host_with_default_port(&format!("[{ip6}]"), default_port);
            prop_assert_eq!(&bare6, &format!("[{ip6}]:{default_port}"));
            prop_assert_eq!(&bracketed6, &bare6);
            prop_assert_eq!(format_host_with_default_port(&bare6, explicit_port), bare6);
            prop_assert_eq!(
                normalize_server_entry(&format!("[{ip6}]")),
                ip6.to_string()
            );
            let explicit_v6 = format!("[{ip6}]:{explicit_port}");
            prop_assert!(test_if_valid_server(&explicit_v6, "relay").is_ok());
        }

        #[test]
        fn prop_format_host_rejects_malformed_brackets_and_invalid_ports(
            bad_port in prop_oneof![Just("0".to_string()), Just("65536".to_string()), Just("99999".to_string()), Just("abc".to_string()), Just("+80".to_string())],
            bad_host in prop_oneof![Just("[not-ipv6]".to_string()), Just("[::1".to_string()), Just("::1]".to_string()), Just("bad:host:notaport".to_string())],
        ) {
            prop_assert!(format_host_with_default_port(&bad_host, 21117).is_empty());
            prop_assert!(test_if_valid_server(&bad_host, "relay").is_err());
            let bad_v6 = format!("[::1]:{bad_port}");
            let bad_v4 = format!("1.2.3.4:{bad_port}");
            prop_assert!(format_host_with_default_port(&bad_v6, 21117).is_empty());
            prop_assert!(test_if_valid_server(&bad_v6, "relay").is_err());
            prop_assert!(format_host_with_default_port(&bad_v4, 21117).is_empty());
            prop_assert!(test_if_valid_server(&bad_v4, "relay").is_err());
        }

        #[test]
        fn prop_parse_forwarded_ip_extracts_first_valid_ip(
            v4 in any::<[u8; 4]>(),
            v6 in any::<[u16; 8]>(),
            port in 1u16..=65535u16,
            hop2 in "[a-z0-9.:]{1,16}",
        ) {
            let ip4 = Ipv4Addr::from(v4);
            prop_assert_eq!(parse_forwarded_ip(&format!(" {ip4} , {hop2}")), Some(IpAddr::V4(ip4)));
            prop_assert_eq!(parse_forwarded_ip(&format!("{ip4}:{port}, {hop2}")), Some(IpAddr::V4(ip4)));

            let ip6 = Ipv6Addr::from(v6);
            prop_assert_eq!(parse_forwarded_ip(&format!("{ip6}, {hop2}")), Some(IpAddr::V6(ip6)));
            prop_assert_eq!(parse_forwarded_ip(&format!("[{ip6}]:{port}")), Some(IpAddr::V6(ip6)));
            prop_assert_eq!(parse_forwarded_ip(&format!("[{ip6}]")), Some(IpAddr::V6(ip6)));
        }
    }

    #[test]
    fn safety_version_and_time_invariants() {
        assert!(!crate::version::VERSION.is_empty());
        assert_eq!(crate::version::VERSION.split('.').count(), 3);
        assert!(get_expired_time() <= Instant::now());
    }

    #[test]
    fn test_key_generation_atomic_permissions_and_reload() {
        let dir = std::env::temp_dir().join(format!(
            "rustdeskx-key-atomic-{}",
            uuid::Uuid::new_v4()
        ));
        std::fs::create_dir_all(&dir).unwrap();

        let mut handles = Vec::new();
        for _ in 0..8 {
            let d = dir.clone();
            handles.push(std::thread::spawn(move || load_or_gen_sk_in_dir(&d, 0).unwrap()));
        }
        let results: Vec<_> = handles.into_iter().map(|h| h.join().unwrap()).collect();
        let first_pk = &results[0].0;
        let first_sk = &results[0].1;
        assert!(!first_pk.is_empty());
        assert!(!first_pk.contains('/') && !first_pk.contains(':'));
        for (pk, sk) in &results {
            assert_eq!(pk, first_pk);
            assert_eq!(sk.0, first_sk.0);
        }

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(dir.join("id_ed25519"))
                .unwrap()
                .permissions()
                .mode()
                & 0o777;
            assert_eq!(mode, 0o600);
        }

        // Deleting .pub should regenerate it cleanly from id_ed25519
        std::fs::remove_file(dir.join("id_ed25519.pub")).unwrap();
        let (reloaded_pk, _) = load_or_gen_sk_in_dir(&dir, 0).unwrap();
        assert_eq!(&reloaded_pk, first_pk);
        assert_eq!(
            std::fs::read_to_string(dir.join("id_ed25519.pub")).unwrap(),
            reloaded_pk
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn test_resolve_server_key_mandatory_enforcement_and_fail_closed() {
        let dir = std::env::temp_dir().join(format!(
            "rustdeskx-key-resolve-{}",
            uuid::Uuid::new_v4()
        ));
        std::fs::create_dir_all(&dir).unwrap();

        // Mandatory -k _ generates keypair and returns non-empty pubkey + sk
        let (pk, sk) = resolve_server_key_in_dir(&dir, "_", 0, true).unwrap();
        assert!(!pk.is_empty());
        assert!(sk.is_some());

        // Passing the matching public key explicitly still attaches local signing key
        let (pk_explicit, sk_explicit) = resolve_server_key_in_dir(&dir, &pk, 0, true).unwrap();
        assert_eq!(pk_explicit, pk);
        assert!(sk_explicit.is_some());

        // Passing base64 secret key derives the public key
        let sk_b64 = BASE64_STANDARD.encode(&sk.unwrap());
        let (pk_from_sk, sk_from_sk) = resolve_server_key_in_dir(&dir, &sk_b64, 0, false).unwrap();
        assert_eq!(pk_from_sk, pk);
        assert!(sk_from_sk.is_some());

        // Non-existent directory MUST fail closed on -k _ (never silently return empty key)
        let missing_dir = dir.join("does-not-exist");
        assert!(resolve_server_key_in_dir(&missing_dir, "_", 0, true).is_err());
        assert!(resolve_server_key_in_dir(&missing_dir, "-", 0, false).is_err());

        // Malformed id_ed25519 MUST fail closed on -k _
        let bad_dir = dir.join("malformed");
        std::fs::create_dir_all(&bad_dir).unwrap();
        std::fs::write(bad_dir.join("id_ed25519"), "not-a-valid-key").unwrap();
        assert!(resolve_server_key_in_dir(&bad_dir, "_", 0, false).is_err());

        // Empty key on hbbr (load_signing_key_when_empty = false) stays empty without creating files
        let empty_dir = dir.join("empty-hbbr");
        std::fs::create_dir_all(&empty_dir).unwrap();
        let (k, s) = resolve_server_key_in_dir(&empty_dir, "", 0, false).unwrap();
        assert!(k.is_empty());
        assert!(s.is_none());
        assert!(!empty_dir.join("id_ed25519").exists());

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn test_load_env_file_sets_underscored_and_preserves_existing_env() {
        struct EnvGuard {
            keys: Vec<&'static str>,
            dir: std::path::PathBuf,
        }
        impl Drop for EnvGuard {
            fn drop(&mut self) {
                for key in &self.keys {
                    std::env::remove_var(key);
                }
                let _ = std::fs::remove_dir_all(&self.dir);
            }
        }

        let dir = std::env::temp_dir().join(format!("rustdeskx-env-test-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let _guard = EnvGuard {
            keys: vec![
                "RDX-ENV-TEST-ALWAYS-USE-RELAY",
                "RDX_ENV_TEST_ALWAYS_USE_RELAY",
                "RDX-ENV-TEST-DB-URL",
                "RDX_ENV_TEST_DB_URL",
                "RDX-ENV-TEST-EXISTING-UNDER",
                "RDX_ENV_TEST_EXISTING_UNDER",
                "RDX-ENV-TEST-EXISTING-HYPHEN",
                "RDX_ENV_TEST_EXISTING_HYPHEN",
                "RDX-ENV-TEST-OVERRIDE",
                "RDX_ENV_TEST_OVERRIDE",
                "RDX-ENV-TEST-CFG-ONLY",
                "RDX_ENV_TEST_CFG_ONLY",
            ],
            dir: dir.clone(),
        };
        let env_path = dir.join(".env");
        let cfg_path = dir.join("custom.ini");
        std::fs::write(
            &cfg_path,
            "RDX_ENV_TEST_OVERRIDE=from_cfg\nRDX_ENV_TEST_CFG_ONLY=cfg_val\n",
        )
        .unwrap();
        std::fs::write(
            &env_path,
            "RDX_ENV_TEST_ALWAYS_USE_RELAY=Y\n\
             RDX_ENV_TEST_DB_URL=./custom.sqlite3\n\
             RDX_ENV_TEST_EXISTING_UNDER=from_env_file\n\
             RDX_ENV_TEST_EXISTING_HYPHEN=from_env_file\n\
             RDX_ENV_TEST_OVERRIDE=from_dotenv\n",
        )
        .unwrap();

        // Pre-populate process env vars (underscored & hyphenated) that must NOT be overwritten
        std::env::set_var("RDX_ENV_TEST_EXISTING_UNDER", "from_process");
        std::env::set_var("RDX-ENV-TEST-EXISTING-HYPHEN", "from_process_hyphen");

        // Load -c config before .env, matching init_args precedence: process env > -c > .env
        load_env_file(&cfg_path);
        load_env_file(&env_path);

        // Both underscored (std::env::var) and hyphenated (get_arg) lookups must work
        assert_eq!(
            std::env::var("RDX_ENV_TEST_ALWAYS_USE_RELAY").ok().as_deref(),
            Some("Y")
        );
        assert_eq!(get_arg("rdx-env-test-always-use-relay"), "Y");
        assert_eq!(
            std::env::var("RDX_ENV_TEST_DB_URL").ok().as_deref(),
            Some("./custom.sqlite3")
        );
        assert_eq!(get_arg("rdx-env-test-db-url"), "./custom.sqlite3");

        // Existing process env vars must NOT be clobbered (including via the hyphenated alias!)
        assert_eq!(
            std::env::var("RDX_ENV_TEST_EXISTING_UNDER").ok().as_deref(),
            Some("from_process")
        );
        assert_eq!(get_arg("rdx-env-test-existing-under"), "from_process");
        assert_eq!(
            std::env::var("RDX-ENV-TEST-EXISTING-HYPHEN").ok().as_deref(),
            Some("from_process_hyphen")
        );
        assert_eq!(
            std::env::var("RDX_ENV_TEST_EXISTING_HYPHEN").ok(),
            None
        );

        // -c config loaded before .env takes precedence over .env
        assert_eq!(
            std::env::var("RDX_ENV_TEST_OVERRIDE").ok().as_deref(),
            Some("from_cfg")
        );
        assert_eq!(get_arg("rdx-env-test-cfg-only"), "cfg_val");
    }
}
