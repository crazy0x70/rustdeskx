use base64::{engine::general_purpose::STANDARD as BASE64_STANDARD, Engine as _};
use dns_lookup::{lookup_addr, lookup_host};
use hbb_common::{bail, ResultType};
use sodiumoxide::crypto::sign;
use std::{
    env,
    net::{IpAddr, Ipv6Addr, SocketAddr, TcpStream},
    process,
    time::Duration,
};

const DOCTOR_TCP_TIMEOUT: Duration = Duration::from_secs(3);

fn print_help_text() {
    println!(
        "RustDeskX Utils {}
RustDeskX Server Utilities

Usage:
    rustdesk-utils [command]

Available Commands:
    genkeypair                                   Generate a new keypair
    validatekey [public key]                     Validate an Ed25519 server public key
    validatekeypair [public key] [secret key]    Validate an existing keypair
    doctor [rustdeskx-server]                    Check for server connection problems

Options:
    -h, --help                                   Print help information
    -V, --version                                Print version information",
        hbbs::version::VERSION
    );
}

fn print_help() {
    print_help_text();
    process::exit(0x0001);
}

fn error_then_help(msg: &str) {
    println!("ERROR: {msg}\n");
    print_help();
}

fn generate_clean_keypair() -> (String, String) {
    let gen_func = || {
        let (pk, sk) = sign::gen_keypair();
        (BASE64_STANDARD.encode(pk), BASE64_STANDARD.encode(sk))
    };
    let (mut public_key, mut secret_key) = gen_func();
    for _ in 0..300 {
        if !public_key.contains('/') && !public_key.contains(':') {
            break;
        }
        (public_key, secret_key) = gen_func();
    }
    (public_key, secret_key)
}

fn gen_keypair() {
    let (public_key, secret_key) = generate_clean_keypair();
    println!("Public Key:  {public_key}");
    println!("Secret Key:  {secret_key}");
}

fn validate_public_key(pk: &str) -> ResultType<sign::PublicKey> {
    let pk = pk.trim();
    if pk.is_empty() {
        bail!("Invalid public key: empty");
    }
    let pk_bytes = BASE64_STANDARD
        .decode(pk)
        .map_err(|_| hbb_common::anyhow::anyhow!("Invalid public key: invalid base64"))?;
    sign::PublicKey::from_slice(pk_bytes.as_slice()).ok_or_else(|| {
        hbb_common::anyhow::anyhow!(
            "Invalid public key: expected {} raw bytes, got {}",
            sign::PUBLICKEYBYTES,
            pk_bytes.len()
        )
    })
}

fn validate_keypair(pk: &str, sk: &str) -> ResultType<()> {
    let sk = sk.trim();
    let sk_bytes = BASE64_STANDARD
        .decode(sk)
        .map_err(|_| hbb_common::anyhow::anyhow!("Invalid secret key: invalid base64"))?;
    let secret_key = sign::SecretKey::from_slice(sk_bytes.as_slice()).ok_or_else(|| {
        hbb_common::anyhow::anyhow!(
            "Invalid secret key: expected {} raw bytes, got {}",
            sign::SECRETKEYBYTES,
            sk_bytes.len()
        )
    })?;

    let public_key = validate_public_key(pk)?;

    let derived_pk = &sk_bytes[sign::SECRETKEYBYTES / 2..];
    if derived_pk != public_key.as_ref() {
        bail!("Key pair is INVALID: public key does not match secret key");
    }

    let random_data_to_test = b"RustDeskX keypair verification";
    let signed_data = sign::sign(random_data_to_test, &secret_key);
    let verified_data = sign::verify(&signed_data, &public_key)
        .map_err(|_| hbb_common::anyhow::anyhow!("Key pair is INVALID"))?;

    if random_data_to_test != &verified_data[..] {
        bail!("Key pair is INVALID");
    }

    Ok(())
}

fn is_strict_port(port_str: &str) -> bool {
    !port_str.is_empty()
        && port_str.bytes().all(|b| b.is_ascii_digit())
        && matches!(port_str.parse::<u16>(), Ok(p) if p >= 1)
}

fn normalize_doctor_target(raw: &str) -> ResultType<String> {
    let mut s = raw.trim();
    for prefix in ["https://", "http://", "tcp://", "wss://", "ws://"] {
        if s.is_char_boundary(prefix.len()) && s[..prefix.len()].eq_ignore_ascii_case(prefix) {
            s = &s[prefix.len()..];
            break;
        }
    }
    if let Some((before_slash, _)) = s.split_once('/') {
        s = before_slash;
    }
    s = s.trim();
    if s.is_empty() {
        bail!("Server address cannot be empty");
    }
    if let Ok(ip) = s.parse::<IpAddr>() {
        return Ok(ip.to_string());
    }
    if let Some(rest) = s.strip_prefix('[') {
        if let Some((inside, after)) = rest.split_once(']') {
            if let Ok(v6) = inside.parse::<Ipv6Addr>() {
                if after.is_empty()
                    || after.strip_prefix(':').is_some_and(is_strict_port)
                {
                    return Ok(v6.to_string());
                }
            }
            bail!("Invalid IPv6 server address '{raw}'");
        }
        bail!("Invalid bracketed server address '{raw}'");
    }
    if s.contains('[') || s.contains(']') {
        bail!("Invalid bracketed server address '{raw}'");
    }
    if let Some((host, port_str)) = s.rsplit_once(':') {
        if !host.contains(':') && !host.is_empty() && is_strict_port(port_str) {
            return Ok(host.to_lowercase());
        }
        bail!("Invalid server address '{raw}'");
    }
    Ok(s.to_lowercase())
}

fn doctor_tcp(address: IpAddr, port: u16, desc: &str) -> bool {
    let start = std::time::Instant::now();
    let sock_addr = SocketAddr::new(address, port);
    match TcpStream::connect_timeout(&sock_addr, DOCTOR_TCP_TIMEOUT) {
        Ok(_stream) => {
            let elapsed = start.elapsed();
            println!(
                "TCP Port {} ({}): OK in {} ms",
                port,
                desc,
                elapsed.as_millis()
            );
            true
        }
        Err(err) => {
            println!("TCP Port {} ({}): ERROR ({})", port, desc, err.kind());
            false
        }
    }
}

fn doctor_ip(server_ip_address: IpAddr, server_address: Option<&str>) -> bool {
    println!("\nChecking IP address: {server_ip_address}");
    println!("Is IPv4: {}", server_ip_address.is_ipv4());
    println!("Is IPv6: {}", server_ip_address.is_ipv6());

    match lookup_addr(&server_ip_address) {
        Ok(reverse) => {
            if let Some(server_address) = server_address {
                if reverse.eq_ignore_ascii_case(server_address) {
                    println!("Reverse DNS lookup: '{reverse}' MATCHES server address");
                } else {
                    println!(
                        "Reverse DNS lookup: '{reverse}' differs from server address '{server_address}'"
                    );
                }
            } else {
                println!("Reverse DNS lookup: '{reverse}'");
            }
        }
        Err(err) => {
            println!("Reverse DNS lookup: unavailable ({err})");
        }
    }

    // Core RustDeskX ports (no :21114 API server in RustDeskX)
    let ok_21115 = doctor_tcp(server_ip_address, 21115, "hbbs NAT test");
    let ok_21116 = doctor_tcp(server_ip_address, 21116, "hbbs ID/rendezvous");
    let ok_21117 = doctor_tcp(server_ip_address, 21117, "hbbr relay");
    // Optional WebSocket ports
    let _ = doctor_tcp(server_ip_address, 21118, "hbbs websocket, optional");
    let _ = doctor_tcp(server_ip_address, 21119, "hbbr websocket, optional");
    println!("Note: UDP Port 21116 (hbbs registration/heartbeat) must also be open in firewall.");

    ok_21115 && ok_21116 && ok_21117
}

fn doctor(server_address_unclean: &str) -> ResultType<bool> {
    let server_address = normalize_doctor_target(server_address_unclean)?;
    println!("Checking server: {server_address}\n");
    if let Ok(server_ipaddr) = server_address.parse::<IpAddr>() {
        Ok(doctor_ip(server_ipaddr, None))
    } else {
        let ips: Vec<IpAddr> = lookup_host(&server_address)
            .map_err(|e| hbb_common::anyhow::anyhow!("DNS lookup failed for '{server_address}': {e}"))?;
        if ips.is_empty() {
            bail!("No IP addresses resolved for '{server_address}'");
        }
        println!("Found {} IP address(es):", ips.len());
        ips.iter().for_each(|ip| println!(" - {ip}"));

        let mut any_healthy = false;
        for ip in ips {
            if doctor_ip(ip, Some(&server_address)) {
                any_healthy = true;
            }
        }
        Ok(any_healthy)
    }
}

fn main() {
    let args: Vec<_> = env::args().collect();
    if args.len() <= 1 {
        print_help();
    }

    let command = args[1].as_str();
    match command {
        "-V" | "--version" | "version" => {
            println!("rustdesk-utils {}", hbbs::version::VERSION);
            return;
        }
        "-h" | "--help" | "help" => {
            print_help_text();
            return;
        }
        _ => {}
    }

    match command.to_lowercase().as_str() {
        "genkeypair" => gen_keypair(),
        "validatekey" => {
            if args.len() <= 2 {
                error_then_help("You must supply the public key");
            }
            if let Err(e) = validate_public_key(args[2].as_str()) {
                println!("{e}");
                process::exit(0x0001);
            }
            println!("Public key is VALID");
        }
        "validatekeypair" => {
            if args.len() <= 3 {
                error_then_help("You must supply both the public and the secret key");
            }
            let res = validate_keypair(args[2].as_str(), args[3].as_str());
            if let Err(e) = res {
                println!("{e}");
                process::exit(0x0001);
            }
            println!("Key pair is VALID");
        }
        "doctor" => {
            if args.len() <= 2 {
                error_then_help("You must supply the RustDeskX server address");
            }
            match doctor(args[2].as_str()) {
                Ok(true) => {}
                Ok(false) => {
                    println!("\nDoctor summary: one or more required ports (21115/21116/21117) are unreachable.");
                    process::exit(0x0001);
                }
                Err(e) => {
                    println!("ERROR: {e}");
                    process::exit(0x0001);
                }
            }
        }
        _ => print_help(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;
    use std::net::Ipv4Addr;

    proptest! {
        #[test]
        fn prop_normalize_doctor_target_total_no_panic_arbitrary_utf8(raw in "\\PC{0,64}") {
            // Must never panic on arbitrary multibyte UTF-8 / scheme prefixes / punctuation.
            let _ = normalize_doctor_target(&raw);
        }

        #[test]
        fn prop_normalize_doctor_target_valid_ipv4_ipv6_and_schemes(
            v4 in any::<[u8; 4]>(),
            v6 in any::<[u16; 8]>(),
            port in 1u16..=65535u16,
            scheme in prop_oneof![Just(""), Just("http://"), Just("HTTPS://"), Just("tcp://"), Just("ws://"), Just("wss://")],
            path in prop_oneof![Just(""), Just("/status"), Just("/a/b/c")],
        ) {
            let ip4 = Ipv4Addr::from(v4);
            prop_assert_eq!(
                normalize_doctor_target(&format!("{scheme}{ip4}:{port}{path}")).unwrap(),
                ip4.to_string()
            );

            let ip6 = Ipv6Addr::from(v6);
            prop_assert_eq!(
                normalize_doctor_target(&format!("{scheme}[{ip6}]:{port}{path}")).unwrap(),
                ip6.to_string()
            );
            prop_assert_eq!(
                normalize_doctor_target(&format!("[{ip6}]")).unwrap(),
                ip6.to_string()
            );
            prop_assert_eq!(
                normalize_doctor_target(&ip6.to_string()).unwrap(),
                ip6.to_string()
            );
        }

        #[test]
        fn prop_normalize_doctor_target_rejects_malformed_colons_and_brackets(
            bad in prop_oneof![
                Just("   ".to_string()),
                Just("ws://".to_string()),
                Just("[not-ipv6]".to_string()),
                Just("[::1".to_string()),
                Just("::1]".to_string()),
                Just("bad:host:notaport".to_string()),
                Just("1.2.3.4:0".to_string()),
                Just("1.2.3.4:99999".to_string()),
                Just("[::1]:0".to_string()),
                Just("[::1]:+80".to_string()),
            ]
        ) {
            prop_assert!(normalize_doctor_target(&bad).is_err());
        }
    }

    #[test]
    fn behavioral_keypair_generation_and_cross_key_rejection() {
        for _ in 0..8 {
            let (pk_b64, sk_b64) = generate_clean_keypair();
            assert!(!pk_b64.contains('/') && !pk_b64.contains(':'));
            assert!(validate_public_key(&pk_b64).is_ok());
            assert!(validate_public_key(&format!("  {pk_b64}\r\n")).is_ok());
            assert!(validate_keypair(&pk_b64, &sk_b64).is_ok());

            let (other_pk, _) = sign::gen_keypair();
            assert!(validate_keypair(&BASE64_STANDARD.encode(other_pk), &sk_b64).is_err());
        }
        assert!(validate_public_key("").is_err());
        assert!(validate_public_key("not-base64!!!").is_err());
        assert!(validate_public_key(&BASE64_STANDARD.encode([1u8; 16])).is_err());
    }
}
