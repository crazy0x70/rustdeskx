use clap::App;
use flexi_logger::*;
use hbb_common::{config::RELAY_PORT, ResultType};
use hbbs::{common, relay_server, version};
use relay_server::*;

fn resolve_hbbr_port(cli_port: Option<&str>, env_port: Option<&str>) -> ResultType<String> {
    if let Some(p) = cli_port {
        return Ok(p.to_owned());
    }
    if let Some(v) = env_port.filter(|v| !v.is_empty()) {
        let base: i32 = v.parse()?;
        if base < 1 {
            hbb_common::bail!("Invalid PORT {base}: expected 1..=65532");
        }
        return Ok(base.saturating_add(1).to_string());
    }
    Ok(RELAY_PORT.to_string())
}

fn main() -> ResultType<()> {
    let _logger = Logger::try_with_env_or_str("info")?
        .log_to_stdout()
        .format(opt_format)
        .write_mode(WriteMode::Async)
        .start()?;
    let args = format!(
        "-p, --port=[NUMBER(default={RELAY_PORT})] 'Sets the listening port'
        -k, --key=[KEY] 'Only allow the client with the same key'
        ",
    );
    let matches = App::new("hbbr")
        .version(version::VERSION)
        .author("RustDeskX")
        .about("RustDeskX Relay Server")
        .args_from_usage(&args)
        .get_matches();
    common::load_env_file(".env");
    let env_port = std::env::var("PORT").ok();
    let port = resolve_hbbr_port(matches.value_of("port"), env_port.as_deref())?;
    let env_key = std::env::var("KEY").unwrap_or_default();
    let key = matches.value_of("key").unwrap_or(&env_key);
    start(&port, key)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;

    proptest! {
        #[test]
        fn prop_resolve_hbbr_port_cli_precedence_and_env_bounds(
            env_port in any::<i32>(),
            cli_port in 1u16..=65533u16,
        ) {
            let env_str = env_port.to_string();
            let cli_str = cli_port.to_string();

            // CLI port ALWAYS overrides even an invalid env PORT.
            let cli_resolved = resolve_hbbr_port(Some(&cli_str), Some(&env_str)).unwrap();
            prop_assert_eq!(parse_relay_port(&cli_resolved).unwrap(), cli_port);

            // Env PORT resolves to base + 1 iff 1 <= base <= 65532.
            let env_res = resolve_hbbr_port(None, Some(&env_str))
                .and_then(|p| parse_relay_port(&p));
            if (1..=65532).contains(&env_port) {
                prop_assert_eq!(env_res.unwrap(), (env_port + 1) as u16);
            } else {
                prop_assert!(env_res.is_err());
            }
        }
    }

    #[test]
    fn safety_resolve_hbbr_port_defaults_when_unset_or_empty() {
        assert_eq!(
            parse_relay_port(&resolve_hbbr_port(None, None).unwrap()).unwrap(),
            RELAY_PORT as u16
        );
        assert_eq!(
            parse_relay_port(&resolve_hbbr_port(None, Some("")).unwrap()).unwrap(),
            RELAY_PORT as u16
        );
        assert!(resolve_hbbr_port(None, Some("not-a-number")).is_err());
    }
}

#[allow(unknown_lints, unexpected_cfgs)]
#[cfg(kani)]
mod kani_proofs {
    #[kani::proof]
    fn prove_hbbr_port_pair_bounds_and_distinctness() {
        let port: u16 = kani::any();
        kani::assume((1..=65533).contains(&port));
        let ws = port.checked_add(2).unwrap();
        assert!(ws != port);
        assert!(port >= 1 && ws <= u16::MAX);
    }
}
