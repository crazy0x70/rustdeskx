use super::*;
use super::super::client::{
    normalize_direct_ip_namespace, normalize_rendezvous_namespace, Session,
};
use base::message_proto::{LoginRequest, Message};
use hbb_common::{password_security::symmetric_crypt, rendezvous_proto::ConnType};

#[test]
fn id_credentials_saved_before_direct_ip_support_remain_readable() {
    const NAMESPACE: &str = "[\"rs.example.com\"]";
    const PUBLIC_KEY: [u8; TOKEN_BYTES] = [1; TOKEN_BYTES];

    initialize_config();
    let peer_id = uuid::Uuid::new_v4().to_string();
    let token = random_token().unwrap();
    let saved = serde_json::json!({
        "issuer": {
            "namespace": NAMESPACE,
            "public_key": PUBLIC_KEY,
        },
        "ciphertext": symmetric_crypt(&token, true).unwrap(),
    });
    PeerConfig::set_trusted_device_v2(&peer_id, saved.to_string(), Default::default()).unwrap();

    let credentials = Credentials::new(peer_id, NAMESPACE.into(), &PUBLIC_KEY).unwrap();
    assert_eq!(credentials.load().unwrap(), Some(token.to_vec()));
}

#[test]
fn direct_ip_and_rendezvous_namespaces_normalize_and_stay_isolated() {
    assert_eq!(
        normalize_direct_ip_namespace("192.168.1.50"),
        "direct-ip:192.168.1.50:21118"
    );
    assert_eq!(
        normalize_direct_ip_namespace(" 192.168.1.50:21118 "),
        "direct-ip:192.168.1.50:21118"
    );
    assert_eq!(
        normalize_direct_ip_namespace("192.168.1.50:21119"),
        "direct-ip:192.168.1.50:21119"
    );
    assert_eq!(
        normalize_direct_ip_namespace("::1"),
        "direct-ip:[::1]:21118"
    );
    assert_eq!(
        normalize_direct_ip_namespace("[::1]"),
        "direct-ip:[::1]:21118"
    );
    assert_eq!(
        normalize_direct_ip_namespace("[::1]:21118"),
        "direct-ip:[::1]:21118"
    );
    assert_eq!(
        normalize_direct_ip_namespace("LAN-Host.Example.com:21118"),
        "direct-ip:lan-host.example.com:21118"
    );

    assert_eq!(normalize_rendezvous_namespace(vec![]).unwrap(), None);
    assert_eq!(
        normalize_rendezvous_namespace(vec!["   ".into()]).unwrap(),
        None
    );
    // Default port :21116 strips cleanly to match pre-existing saved credentials.
    assert_eq!(
        normalize_rendezvous_namespace(vec![" RS.Example.COM:21116 ".into()]).unwrap(),
        Some("[\"rs.example.com\"]".to_owned())
    );
    // Custom ports stay distinct; duplicates and order normalize deterministically.
    assert_eq!(
        normalize_rendezvous_namespace(vec![
            "b.example.com:21120".into(),
            "a.example.com:21116".into(),
            "A.EXAMPLE.COM".into(),
        ])
        .unwrap(),
        Some("[\"a.example.com\",\"b.example.com:21120\"]".to_owned())
    );
    assert_eq!(
        normalize_rendezvous_namespace(vec!["2001:db8::1".into()]).unwrap(),
        normalize_rendezvous_namespace(vec!["[2001:db8::1]:21116".into()]).unwrap()
    );
    assert_eq!(
        normalize_rendezvous_namespace(vec!["2001:0db8::0001".into()]).unwrap(),
        normalize_rendezvous_namespace(vec!["[2001:db8::1]:21116".into()]).unwrap()
    );
    assert_ne!(
        normalize_rendezvous_namespace(vec!["[2001:db8::1]:21116".into()]).unwrap(),
        normalize_rendezvous_namespace(vec!["[2001:db8::1]:21120".into()]).unwrap()
    );
}

#[test]
fn behavioral_direct_ip_credentials_save_and_load_across_equivalent_spellings() {
    initialize_config();
    let token = random_token().unwrap();
    // CE-05a/b: saving under `[2001:0db8::0001]` must be loadable under `2001:db8::1` and `[2001:db8::1]:21118`!
    let writer = Credentials::direct_ip("[2001:0db8::0001]");
    writer.save(&token, Default::default()).unwrap();
    for alias in [
        "2001:db8::1",
        "2001:0DB8::0001",
        "[2001:db8::1]",
        "[2001:db8::1]:21118",
        " [2001:0db8::1]:21118 ",
    ] {
        let reader = Credentials::direct_ip(alias);
        assert_eq!(
            reader.load().unwrap(),
            Some(token.to_vec()),
            "direct-IP alias '{alias}' must load saved credential"
        );
    }
    // Different port remains isolated.
    let other_port = Credentials::direct_ip("[2001:db8::1]:21119");
    assert_eq!(other_port.load().unwrap(), None);

    // IPv4 equivalent spellings (`ip` vs `ip:21118`).
    let v4_writer = Credentials::direct_ip("198.51.100.77");
    v4_writer.save(&token, Default::default()).unwrap();
    assert_eq!(
        Credentials::direct_ip("198.51.100.77:21118").load().unwrap(),
        Some(token.to_vec())
    );
}

proptest::proptest! {
    #[test]
    fn prop_direct_ip_ipv6_canonicalization_matches_across_forms(
        segs in proptest::prelude::any::<[u16; 8]>(),
        port in 1u16..=65535u16,
    ) {
        let ip6 = std::net::Ipv6Addr::from(segs);
        let expanded = format!(
            "{:04X}:{:04X}:{:04X}:{:04X}:{:04X}:{:04X}:{:04X}:{:04X}",
            segs[0], segs[1], segs[2], segs[3], segs[4], segs[5], segs[6], segs[7]
        );
        let compact_default = normalize_direct_ip_namespace(&ip6.to_string());
        let bracketed_default = normalize_direct_ip_namespace(&format!("[{expanded}]"));
        let explicit_default = normalize_direct_ip_namespace(&format!("[{ip6}]:21118"));
        proptest::prop_assert_eq!(&compact_default, &bracketed_default);
        proptest::prop_assert_eq!(&compact_default, &explicit_default);

        let p_expanded = normalize_direct_ip_namespace(&format!("[{expanded}]:{port}"));
        let p_compact = normalize_direct_ip_namespace(&format!("[{ip6}]:{port}"));
        proptest::prop_assert_eq!(p_expanded, p_compact);
    }
}

#[hbb_common::tokio::test]
async fn direct_ip_session_works_offline_and_unconfigured_id_disables_trust() {
    initialize_config();

    // Direct IP works offline without a rendezvous server or public key.
    let mut direct_login = crate::client::LoginConfigHandler::default();
    direct_login.initialize(
        "[::1]".to_owned(),
        ConnType::DEFAULT_CONN,
        None,
        false,
        None,
        None,
        None,
        "",
    );
    let mut direct_session = Session::new(&direct_login, false, None).unwrap();
    let mut req = Message::new();
    req.set_login_request(LoginRequest::new());
    let out = direct_session.login(req).await.unwrap();
    assert!(out.login_request().trusted_device_v2_supported);

    // Non-direct ID with an empty server disables trusted-device negotiation cleanly.
    let mut unconfigured_login = crate::client::LoginConfigHandler::default();
    unconfigured_login.initialize(
        "123456789".to_owned(),
        ConnType::DEFAULT_CONN,
        None,
        false,
        None,
        None,
        None,
        "",
    );
    unconfigured_login.other_server = Some(("123456789".into(), "   ".into(), "".into()));
    let mut unconfigured_session =
        Session::new(&unconfigured_login, true, Some(&[2; TOKEN_BYTES])).unwrap();
    let mut req = Message::new();
    req.set_login_request(LoginRequest::new());
    let out = unconfigured_session.login(req).await.unwrap();
    assert!(!out.login_request().trusted_device_v2_supported);
}
