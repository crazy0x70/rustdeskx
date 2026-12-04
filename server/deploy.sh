#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SERVER_VERSION="${RUSTDESKX_SERVER_VERSION:-latest}"
GITHUB_REPO="${RUSTDESKX_GITHUB_REPO:-crazy0x70/rustdeskx}"
MODE="auto"
RELAY_HOST=""
DATA_DIR_DOCKER="$SCRIPT_DIR/data"
DATA_DIR_SYSTEMD="/var/lib/rustdeskx-server"

usage() {
  cat <<'EOF'
Usage: ./deploy.sh <command> [options]

Commands:
  install     Deploy RustDeskX ID/Relay server (hbbs + hbbr)
  show-key    Print the server public key (id_ed25519.pub) for RustDeskX clients
  status      Show running status of hbbs and hbbr
  logs        Tail server logs
  uninstall   Stop and remove deployed services (keeps data unless --purge is set)

Options (for install):
  --mode <auto|docker|systemd>   Deployment backend (default: auto)
  --relay-host <host[:port]>     Public IP or domain for hbbr (e.g. 1.2.3.4 or desk.example.com)
  --version <ver>                RustDeskX release version without leading v (default: latest)
  --purge                        With uninstall, also delete stored keys and database
EOF
}

detect_ip() {
  local ip=""
  ip="$(curl -fsS --max-time 4 https://api.ipify.org 2>/dev/null || true)"
  if [[ -z "$ip" ]]; then
    ip="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
  fi
  if [[ -z "$ip" ]]; then
    ip="127.0.0.1"
  fi
  printf '%s' "$ip"
}

has_docker_compose() {
  command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1
}

resolve_mode() {
  if [[ "$MODE" == "auto" ]]; then
    if has_docker_compose; then
      MODE="docker"
    elif command -v systemctl >/dev/null 2>&1; then
      MODE="systemd"
    else
      echo "Error: neither 'docker compose' nor 'systemctl' is available." >&2
      exit 1
    fi
  fi
}

wait_for_key() {
  local key_file="$1"
  for _ in $(seq 1 30); do
    if [[ -s "$key_file" ]]; then
      return 0
    fi
    sleep 1
  done
  echo "Error: timed out waiting for $key_file to be generated." >&2
  return 1
}

print_client_config() {
  local host="$1"
  local key_file="$2"
  local pub_key
  pub_key="$(tr -d '\r\n' < "$key_file")"
  cat <<EOF

============================================================
RustDeskX Self-Hosted Server Ready
============================================================
ID Server    : ${host}
Relay Server : ${host}
Key          : ${pub_key}
------------------------------------------------------------
Firewall ports required:
  TCP: 21115, 21116, 21117, 21118, 21119
  UDP: 21116

Client setup:
  Open RustDeskX -> Settings -> Network -> ID/Relay Server
  Fill in ID Server, Relay Server, and Key above.
============================================================
EOF
}

install_docker() {
  if ! has_docker_compose; then
    echo "Error: 'docker compose' is required for --mode docker." >&2
    exit 1
  fi
  local host="${RELAY_HOST:-$(detect_ip)}"
  local relay_with_port="$host"
  if [[ "$relay_with_port" != *:* ]]; then
    relay_with_port="${relay_with_port}:21117"
  fi
  mkdir -p "$DATA_DIR_DOCKER"
  {
    printf 'RELAY_HOST=%s\n' "$relay_with_port"
    if [[ "$SERVER_VERSION" != "latest" ]]; then
      printf 'RUSTDESKX_VERSION=v%s\n' "${SERVER_VERSION#v}"
    fi
  } > "$SCRIPT_DIR/.env"
  (cd "$SCRIPT_DIR" && docker compose up -d)
  wait_for_key "$DATA_DIR_DOCKER/id_ed25519.pub"
  print_client_config "${host%%:*}" "$DATA_DIR_DOCKER/id_ed25519.pub"
}

install_systemd() {
  if [[ "$(id -u)" -ne 0 ]]; then
    echo "Error: --mode systemd requires root privileges (run with sudo)." >&2
    exit 1
  fi
  local arch platform
  arch="$(uname -m)"
  case "$arch" in
    x86_64|amd64) platform="linux-amd64" ;;
    aarch64|arm64) platform="linux-arm64" ;;
    *)
      echo "Error: unsupported architecture '$arch' for automatic systemd install." >&2
      exit 1
      ;;
  esac

  local host="${RELAY_HOST:-$(detect_ip)}"
  local relay_with_port="$host"
  if [[ "$relay_with_port" != *:* ]]; then
    relay_with_port="${relay_with_port}:21117"
  fi

  if [[ ! -x /usr/local/bin/hbbs || ! -x /usr/local/bin/hbbr ]]; then
    if [[ -x "$SCRIPT_DIR/hbbs" && -x "$SCRIPT_DIR/hbbr" ]]; then
      install -m 0755 "$SCRIPT_DIR/hbbs" /usr/local/bin/hbbs
      install -m 0755 "$SCRIPT_DIR/hbbr" /usr/local/bin/hbbr
      [[ -x "$SCRIPT_DIR/rustdesk-utils" ]] && install -m 0755 "$SCRIPT_DIR/rustdesk-utils" /usr/local/bin/rustdesk-utils
    else
      command -v curl >/dev/null 2>&1 || { echo "Error: curl is required." >&2; exit 1; }
      command -v tar >/dev/null 2>&1 || { echo "Error: tar is required." >&2; exit 1; }
      local ver tag tarball_url tmp_dir release_json
      if [[ "$SERVER_VERSION" == "latest" ]]; then
        release_json="$(curl -fsSL "https://api.github.com/repos/${GITHUB_REPO}/releases/latest" 2>/dev/null || true)"
        tag="$(printf '%s\n' "$release_json" | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)"
        if [[ -z "$tag" ]]; then
          echo "Error: failed to resolve latest release tag from https://api.github.com/repos/${GITHUB_REPO}/releases/latest (no published release found? Pass --version <ver> once a release is available)." >&2
          exit 1
        fi
        ver="${tag#v}"
      else
        ver="${SERVER_VERSION#v}"
        tag="v${ver}"
      fi
      tmp_dir="$(mktemp -d)"
      trap 'rm -rf "$tmp_dir"' RETURN
      tarball_url="https://github.com/${GITHUB_REPO}/releases/download/${tag}/rustdeskx-server-${ver}-${platform}.tar.gz"
      echo "Downloading ${tarball_url}..."
      curl -fSL -o "$tmp_dir/server.tar.gz" "$tarball_url"
      tar -xzf "$tmp_dir/server.tar.gz" -C "$tmp_dir"
      install -m 0755 "$(find "$tmp_dir" -type f -name hbbs | head -n 1)" /usr/local/bin/hbbs
      install -m 0755 "$(find "$tmp_dir" -type f -name hbbr | head -n 1)" /usr/local/bin/hbbr
      local utils_bin
      utils_bin="$(find "$tmp_dir" -type f -name rustdesk-utils | head -n 1 || true)"
      [[ -n "$utils_bin" ]] && install -m 0755 "$utils_bin" /usr/local/bin/rustdesk-utils
    fi
  fi

  mkdir -p "$DATA_DIR_SYSTEMD"

  cat >/etc/systemd/system/rustdeskx-hbbr.service <<EOF
[Unit]
Description=RustDeskX Relay Server (hbbr)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=${DATA_DIR_SYSTEMD}
ExecStart=/usr/local/bin/hbbr -k _
Restart=always
RestartSec=3
LimitNOFILE=100000

[Install]
WantedBy=multi-user.target
EOF

  cat >/etc/systemd/system/rustdeskx-hbbs.service <<EOF
[Unit]
Description=RustDeskX ID/Rendezvous Server (hbbs)
After=network-online.target rustdeskx-hbbr.service
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=${DATA_DIR_SYSTEMD}
ExecStart=/usr/local/bin/hbbs -r ${relay_with_port} -k _
Restart=always
RestartSec=3
LimitNOFILE=100000

[Install]
WantedBy=multi-user.target
EOF

  systemctl daemon-reload
  systemctl enable --now rustdeskx-hbbr.service rustdeskx-hbbs.service
  wait_for_key "$DATA_DIR_SYSTEMD/id_ed25519.pub"
  print_client_config "${host%%:*}" "$DATA_DIR_SYSTEMD/id_ed25519.pub"
}

cmd_show_key() {
  if [[ -s "$DATA_DIR_DOCKER/id_ed25519.pub" ]]; then
    cat "$DATA_DIR_DOCKER/id_ed25519.pub"
    echo
  elif [[ -s "$DATA_DIR_SYSTEMD/id_ed25519.pub" ]]; then
    cat "$DATA_DIR_SYSTEMD/id_ed25519.pub"
    echo
  else
    echo "Error: id_ed25519.pub not found. Run './deploy.sh install' first." >&2
    exit 1
  fi
}

cmd_status() {
  if [[ -f "$SCRIPT_DIR/.env" ]] && has_docker_compose; then
    (cd "$SCRIPT_DIR" && docker compose ps)
  elif command -v systemctl >/dev/null 2>&1; then
    systemctl status --no-pager rustdeskx-hbbs.service rustdeskx-hbbr.service
  else
    echo "No active deployment detected." >&2
    exit 1
  fi
}

cmd_logs() {
  if [[ -f "$SCRIPT_DIR/.env" ]] && has_docker_compose; then
    (cd "$SCRIPT_DIR" && docker compose logs -f --tail=100)
  elif command -v journalctl >/dev/null 2>&1; then
    journalctl -u rustdeskx-hbbs.service -u rustdeskx-hbbr.service -f -n 100
  else
    echo "No log source detected." >&2
    exit 1
  fi
}

cmd_uninstall() {
  local purge="$1"
  if [[ -f "$SCRIPT_DIR/.env" ]] && has_docker_compose; then
    (cd "$SCRIPT_DIR" && docker compose down)
    rm -f "$SCRIPT_DIR/.env"
    if [[ "$purge" == "true" ]]; then
      rm -rf "$DATA_DIR_DOCKER"
    fi
  fi
  if command -v systemctl >/dev/null 2>&1 && [[ -f /etc/systemd/system/rustdeskx-hbbs.service ]]; then
    systemctl disable --now rustdeskx-hbbs.service rustdeskx-hbbr.service || true
    rm -f /etc/systemd/system/rustdeskx-hbbs.service /etc/systemd/system/rustdeskx-hbbr.service
    systemctl daemon-reload
    if [[ "$purge" == "true" ]]; then
      rm -rf "$DATA_DIR_SYSTEMD"
    fi
  fi
  echo "RustDeskX server stopped and removed."
}

CMD="${1:-}"
shift || true
PURGE="false"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --mode)
      MODE="${2:?missing value for --mode}"
      shift 2
      ;;
    --relay-host)
      RELAY_HOST="${2:?missing value for --relay-host}"
      shift 2
      ;;
    --version)
      SERVER_VERSION="${2:?missing value for --version}"
      shift 2
      ;;
    --purge)
      PURGE="true"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage
      exit 1
      ;;
  esac
done

case "$CMD" in
  install)
    resolve_mode
    if [[ "$MODE" == "docker" ]]; then
      install_docker
    elif [[ "$MODE" == "systemd" ]]; then
      install_systemd
    else
      echo "Error: invalid mode '$MODE' (expected auto|docker|systemd)." >&2
      exit 1
    fi
    ;;
  show-key)
    cmd_show_key
    ;;
  status)
    cmd_status
    ;;
  logs)
    cmd_logs
    ;;
  uninstall)
    cmd_uninstall "$PURGE"
    ;;
  -h|--help)
    usage
    exit 0
    ;;
  *)
    usage
    exit 1
    ;;
esac
