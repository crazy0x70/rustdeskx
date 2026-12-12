// https://tools.ietf.org/rfc/rfc5128.txt

use flexi_logger::*;
use hbb_common::{bail, config::RENDEZVOUS_PORT, ResultType};
use hbbs::{common::*, *};

const RMEM: usize = 0;

fn parse_hbbs_port(raw: &str) -> ResultType<i32> {
    let port = raw.parse::<i32>()?;
    if !(3..=65533).contains(&port) {
        bail!("Invalid port {port}: expected 3..=65533");
    }
    Ok(port)
}

fn main() -> ResultType<()> {
    let _logger = Logger::try_with_env_or_str("info")?
        .log_to_stdout()
        .format(opt_format)
        .write_mode(WriteMode::Async)
        .start()?;
    let args = format!(
        "-c --config=[FILE] +takes_value 'Sets a custom config file'
        -p, --port=[NUMBER(default={RENDEZVOUS_PORT})] 'Sets the listening port'
        -s, --serial=[NUMBER(default=0)] 'Sets configure update serial number'
        -R, --rendezvous-servers=[HOSTS] 'Sets rendezvous servers, separated by comma'
        -u, --software-url=[URL] 'Sets download url of RustDeskX software of newest version'
        -r, --relay-servers=[HOST] 'Sets the default relay servers, separated by comma'
        -M, --rmem=[NUMBER(default={RMEM})] 'Sets UDP recv buffer size, set system rmem_max first, e.g., sudo sysctl -w net.core.rmem_max=52428800. vi /etc/sysctl.conf, net.core.rmem_max=52428800, sudo sysctl -p'
        , --mask=[MASK] 'Determine if the connection comes from LAN, e.g. 192.168.0.0/16'
        -k, --key=[KEY] 'Only allow the client with the same key'",
    );
    init_args(&args, "hbbs", "RustDeskX ID/Rendezvous Server");
    let port = parse_hbbs_port(&get_arg_or("port", RENDEZVOUS_PORT.to_string()))?;
    let rmem = get_arg("rmem").parse::<usize>().unwrap_or(RMEM);
    let serial: i32 = get_arg("serial").parse().unwrap_or(0);
    RendezvousServer::start(port, serial, &get_arg_or("key", "-".to_owned()), rmem)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;

    proptest! {
        #[test]
        fn prop_parse_hbbs_port_bounds_and_derived_ports(port in any::<i32>()) {
            let raw = port.to_string();
            let res = parse_hbbs_port(&raw);
            if (3..=65533).contains(&port) {
                let parsed = res.unwrap();
                prop_assert_eq!(parsed, port);
                prop_assert!((1..=65535).contains(&(parsed - 1)));
                prop_assert!((1..=65535).contains(&(parsed + 2)));
            } else {
                prop_assert!(res.is_err());
            }
        }

        #[test]
        fn prop_parse_hbbs_port_rejects_non_numeric(s in "[^0-9\\-].{0,16}") {
            prop_assert!(parse_hbbs_port(&s).is_err());
        }
    }
}

#[allow(unknown_lints, unexpected_cfgs)]
#[cfg(kani)]
mod kani_proofs {
    #[kani::proof]
    fn prove_hbbs_port_triple_bounds_and_distinctness() {
        let port: i32 = kani::any();
        kani::assume((3..=65533).contains(&port));
        let nat = port - 1;
        let ws = port + 2;
        assert!((1..=65535).contains(&nat));
        assert!((1..=65535).contains(&port));
        assert!((1..=65535).contains(&ws));
        assert!(nat != port && port != ws && nat != ws);
    }
}
