#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SERVER_VERSION="${RUSTDESKX_SERVER_VERSION:-latest}"
VERSION_EXPLICIT="false"
GITHUB_REPO="${RUSTDESKX_GITHUB_REPO:-crazy0x70/rustdeskx}"
MODE="auto"
RELAY_HOST=""
RAW_KEY="false"
PURGE="false"

ENV_FILE="${RUSTDESKX_ENV_FILE:-$SCRIPT_DIR/.env}"
DATA_DIR_SYSTEMD="${RUSTDESKX_SYSTEMD_DATA_DIR:-/var/lib/rustdeskx-server}"
SYSTEMD_HBBS_UNIT="/etc/systemd/system/rustdeskx-hbbs.service"
SYSTEMD_HBBR_UNIT="/etc/systemd/system/rustdeskx-hbbr.service"
KEY_WAIT_SECS="${RUSTDESKX_KEY_WAIT_SECS:-30}"

TMP_CLEANUP_DIR=""
cleanup_tmp() {
  if [[ -n "$TMP_CLEANUP_DIR" && -d "$TMP_CLEANUP_DIR" ]]; then
    rm -rf "$TMP_CLEANUP_DIR"
  fi
}
trap cleanup_tmp EXIT

usage() {
  cat <<'EOF'
Usage: ./deploy.sh <command> [options]

Commands:
  install       Deploy RustDeskX ID/Relay server (hbbs + hbbr)
  show-config   Print copy-pasteable ID/Relay/Key config block for RustDeskX clients
  show-key      Print client config block (use --raw for only the public key string)
  status        Show running status, key/DB health, and client config block
  logs          Tail server logs
  uninstall     Stop and remove deployed services (keeps data unless --purge is set)

Options:
  --mode <auto|docker|systemd>   Deployment backend (default: auto)
  --relay-host <host[:port]>     Public IP (IPv4/IPv6) or domain for hbbr
                                 (e.g. 1.2.3.4, desk.example.com, [2001:db8::1]:21117)
  --version <ver>                RustDeskX release version without leading v (default: latest)
  --raw                          With show-key, print only the raw id_ed25519.pub value
  --purge                        With uninstall, also delete stored keys and database
  -h, --help                     Show this help message
EOF
}

trim() {
  local val="$1"
  val="${val#"${val%%[![:space:]]*}"}"
  val="${val%"${val##*[![:space:]]}"}"
  printf '%s' "$val"
}

sanitize_host_input() {
  local raw
  raw="$(trim "$1")"
  # Strip accidental URL scheme prefixes (case-insensitive) and trailing path
  if [[ "$raw" =~ ^[Hh][Tt][Tt][Pp][Ss]?://(.*)$ ]]; then
    raw="${BASH_REMATCH[1]}"
  elif [[ "$raw" =~ ^[Tt][Cc][Pp]://(.*)$ ]]; then
    raw="${BASH_REMATCH[1]}"
  elif [[ "$raw" =~ ^[Ww][Ss][Ss]?://(.*)$ ]]; then
    raw="${BASH_REMATCH[1]}"
  fi
  raw="${raw%%/*}"
  raw="$(trim "$raw")"

  if [[ -z "$raw" ]]; then
    echo "Error: host cannot be empty." >&2
    return 1
  fi
  if [[ "$raw" =~ [[:space:]\;\`\$\\\"\'\|] ]]; then
    echo "Error: host '$raw' contains invalid characters." >&2
    return 1
  fi
  printf '%s' "$raw"
}

validate_port() {
  local port="$1"
  if [[ ! "$port" =~ ^[0-9]+$ ]] || ((10#$port < 1 || 10#$port > 65535)); then
    echo "Error: invalid port '$port' (expected 1-65535)." >&2
    return 1
  fi
}

validate_version() {
  local ver="$1"
  [[ "$ver" == "latest" ]] && return 0
  ver="${ver#v}"
  if [[ -z "$ver" || ! "$ver" =~ ^[0-9A-Za-z][0-9A-Za-z._-]*$ ]]; then
    echo "Error: invalid version '$1' (expected 'latest' or release version such as 0.1.0)." >&2
    return 1
  fi
}

is_valid_ipv6() {
  local s="$1" compressed=0 parts=() count=0 i part
  [[ "$s" == *:*:* && "$s" =~ ^[0-9A-Fa-f:.]+$ && "$s" != *:::* ]] || return 1
  [[ "$s" == :* && "$s" != ::* || "$s" == *: && "$s" != *:: ]] && return 1
  if [[ "$s" == *::* ]]; then
    compressed=1
    [[ "${s#*::}" == *::* ]] && return 1
  fi
  IFS=':' read -r -a parts <<< "$s"
  local last_idx=$((${#parts[@]} - 1))
  for ((i = 0; i <= last_idx; i++)); do
    part="${parts[$i]}"
    if [[ -z "$part" ]]; then
      continue
    elif [[ $i -eq $last_idx && "$part" == *.* ]]; then
      [[ "$part" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
      local o1 o2 o3 o4
      IFS='.' read -r o1 o2 o3 o4 <<< "$part"
      ((10#$o1 <= 255 && 10#$o2 <= 255 && 10#$o3 <= 255 && 10#$o4 <= 255)) || return 1
      count=$((count + 2))
    elif [[ "$part" =~ ^[0-9A-Fa-f]{1,4}$ ]]; then
      count=$((count + 1))
    else
      return 1
    fi
  done
  ((compressed == 1 ? count <= 7 : count == 8))
}

# Format host for hbbs -r <host:port> (always includes brackets for IPv6 and explicit port)
format_relay_addr() {
  local raw h p
  raw="$(sanitize_host_input "$1")" || return 1

  if [[ "$raw" =~ ^\[([^]]+)\](:([0-9]+))?$ ]]; then
    h="${BASH_REMATCH[1]}"
    p="${BASH_REMATCH[3]:-21117}"
    is_valid_ipv6 "$h" || { echo "Error: invalid IPv6 host '$h'." >&2; return 1; }
    validate_port "$p" || return 1
    printf '[%s]:%s' "$h" "$((10#$p))"
  elif is_valid_ipv6 "$raw"; then
    printf '[%s]:21117' "$raw"
  elif [[ "$raw" =~ ^([^:]+):([0-9]+)$ ]]; then
    h="${BASH_REMATCH[1]}"
    p="${BASH_REMATCH[2]}"
    validate_port "$p" || return 1
    printf '%s:%s' "$h" "$((10#$p))"
  elif [[ "$raw" == *:* ]]; then
    echo "Error: invalid host/port format '$raw' (use [ipv6]:port for IPv6 with port)." >&2
    return 1
  else
    printf '%s:21117' "$raw"
  fi
}

# Extract clean ID Server host (unbracketed IPv6 or IPv4/domain without relay port)
extract_id_host() {
  local formatted
  formatted="$(format_relay_addr "$1")" || return 1
  if [[ "$formatted" =~ ^\[([^]]+)\]:[0-9]+$ ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
  else
    printf '%s' "${formatted%:*}"
  fi
}

# Extract clean Relay Server host (omits default :21117, preserves custom non-default port)
extract_relay_host() {
  local formatted
  formatted="$(format_relay_addr "$1")" || return 1
  if [[ "$formatted" =~ ^\[([^]]+)\]:21117$ ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
  elif [[ "$formatted" == *:21117 ]]; then
    printf '%s' "${formatted%:21117}"
  else
    printf '%s' "$formatted"
  fi
}

format_client_config_block() {
  local id_host="$1"
  local relay_host="$2"
  local pub_key="$3"
  printf 'ID Server: %s\nRelay Server: %s\nKey: %s\n' "$id_host" "$relay_host" "$pub_key"
}

read_env_var() {
  local file="$1"
  local key="$2"
  [[ -f "$file" ]] || return 0
  local line val=""
  local dq_re='^"(([^"\\]|\\.)*)"([[:space:]]*(#.*)?)?$'
  local sq_re="^'([^']*)'([[:space:]]*(#.*)?)?$"
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ "$line" =~ ^[[:space:]]*# ]] && continue
    [[ "$line" =~ ^[[:space:]]*$ ]] && continue
    if [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?${key}[[:space:]]*=(.*)$ ]]; then
      val="$(trim "${BASH_REMATCH[2]}")"
      if [[ "$val" =~ $dq_re ]]; then
        val="${BASH_REMATCH[1]}"
        val="${val//\\\"/\"}"
        val="${val//\\\$/\$}"
        val="${val//\\\\/\\}"
      elif [[ "$val" =~ $sq_re ]]; then
        val="${BASH_REMATCH[1]}"
      else
        val="$(trim "${val%%#*}")"
      fi
    fi
  done < "$file"
  printf '%s' "$val"
}

resolve_docker_data_dir() {
  local dir="${RUSTDESKX_DATA_DIR:-}"
  if [[ -z "$dir" ]]; then
    dir="$(read_env_var "$ENV_FILE" "RUSTDESKX_DATA_DIR")"
  fi
  if [[ -z "$dir" ]]; then
    printf '%s' "$SCRIPT_DIR/data"
  elif [[ "$dir" == /* ]]; then
    printf '%s' "$dir"
  else
    printf '%s/%s' "$SCRIPT_DIR" "${dir#./}"
  fi
}

DATA_DIR_DOCKER="$(resolve_docker_data_dir)"

upsert_env_var() {
  local file="$1"
  local key="$2"
  local val="$3"
  local dir tmp_file line found="false" escaped="$val"
  escaped="${escaped//\\/\\\\}"
  escaped="${escaped//\"/\\\"}"
  escaped="${escaped//\$/\\\$}"
  dir="$(dirname "$file")"
  mkdir -p "$dir"
  tmp_file="$(mktemp "${dir}/.env.XXXXXX")"

  if [[ -f "$file" ]]; then
    while IFS= read -r line || [[ -n "$line" ]]; do
      line="${line%$'\r'}"
      if [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?${key}[[:space:]]*= ]]; then
        if [[ "$found" == "false" ]]; then
          printf '%s="%s"\n' "$key" "$escaped" >> "$tmp_file"
          found="true"
        fi
      else
        printf '%s\n' "$line" >> "$tmp_file"
      fi
    done < "$file"
  fi

  if [[ "$found" == "false" ]]; then
    printf '%s="%s"\n' "$key" "$escaped" >> "$tmp_file"
  fi

  chmod 0600 "$tmp_file" 2>/dev/null || true
  mv "$tmp_file" "$file"
}

read_systemd_relay_host() {
  local unit_file="$1"
  [[ -f "$unit_file" ]] || return 0
  local exec_line
  exec_line="$(sed -n 's/^ExecStart=//p' "$unit_file" | head -n 1)"
  if [[ "$exec_line" =~ -r[[:space:]]+\"([^\"]+)\" ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
  elif [[ "$exec_line" =~ -r[[:space:]]+\'([^\']+)\' ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
  elif [[ "$exec_line" =~ -r[[:space:]]+([^[:space:]]+) ]]; then
    printf '%s' "${BASH_REMATCH[1]}"
  fi
}

detect_ip() {
  local ip=""
  if command -v curl >/dev/null 2>&1; then
    ip="$(curl -fsS --max-time 4 https://api.ipify.org 2>/dev/null | tr -d '\r\n' || true)"
  fi
  if [[ -z "$ip" ]] && command -v hostname >/dev/null 2>&1; then
    ip="$(hostname -I 2>/dev/null | awk '{print $1}' | tr -d '\r\n' || true)"
  fi
  if [[ -z "$ip" ]] && command -v ip >/dev/null 2>&1; then
    ip="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") {print $(i+1); exit}}' | tr -d '\r\n' || true)"
  fi
  ip="$(trim "$ip")"
  if [[ -z "$ip" ]]; then
    ip="127.0.0.1"
  fi
  printf '%s' "$ip"
}

has_docker_compose() {
  command -v docker >/dev/null 2>&1 || return 1
  local ver major
  ver="$(docker compose version --short 2>/dev/null || true)"
  [[ -n "$ver" ]] || return 1
  ver="${ver#v}"
  major="${ver%%.*}"
  [[ "$major" =~ ^[0-9]+$ ]] && ((10#$major >= 2))
}

preflight_docker() {
  if ! command -v docker >/dev/null 2>&1; then
    echo "Error: 'docker' is not installed." >&2
    exit 1
  fi
  if ! has_docker_compose; then
    echo "Error: Docker Compose v2 plugin ('docker compose' v2+) is required." >&2
    exit 1
  fi
  if ! docker info >/dev/null 2>&1; then
    echo "Error: Docker daemon is not running or current user lacks permission to access it." >&2
    exit 1
  fi
  if [[ ! -f "$SCRIPT_DIR/docker-compose.yml" ]]; then
    echo "Error: $SCRIPT_DIR/docker-compose.yml not found." >&2
    exit 1
  fi
}

resolve_mode() {
  if [[ "$MODE" == "auto" ]]; then
    if has_docker_compose && docker info >/dev/null 2>&1; then
      MODE="docker"
    elif command -v systemctl >/dev/null 2>&1; then
      MODE="systemd"
    elif has_docker_compose; then
      echo "Error: 'docker compose' v2 is installed, but the Docker daemon is not accessible." >&2
      exit 1
    else
      echo "Error: neither Docker Compose v2 nor 'systemctl' is available." >&2
      exit 1
    fi
  fi
}

resolve_active_backend() {
  if [[ "$MODE" == "docker" ]]; then
    printf 'docker'
    return 0
  elif [[ "$MODE" == "systemd" ]]; then
    printf 'systemd'
    return 0
  fi

  if [[ -s "$DATA_DIR_DOCKER/id_ed25519.pub" || -f "$ENV_FILE" ]]; then
    printf 'docker'
  elif [[ -s "$DATA_DIR_SYSTEMD/id_ed25519.pub" || -f "$SYSTEMD_HBBS_UNIT" ]]; then
    printf 'systemd'
  else
    printf 'none'
  fi
}

resolve_data_dir_for_backend() {
  local backend="$1"
  if [[ "$backend" == "docker" ]]; then
    printf '%s' "$DATA_DIR_DOCKER"
  elif [[ "$backend" == "systemd" ]]; then
    printf '%s' "$DATA_DIR_SYSTEMD"
  else
    printf ''
  fi
}

resolve_configured_host() {
  local backend="$1"
  local configured=""
  if [[ -n "$RELAY_HOST" ]]; then
    configured="$RELAY_HOST"
  elif [[ "$backend" == "docker" ]]; then
    configured="$(read_env_var "$ENV_FILE" "RELAY_HOST")"
  elif [[ "$backend" == "systemd" ]]; then
    configured="$(read_systemd_relay_host "$SYSTEMD_HBBS_UNIT")"
  fi
  if [[ -z "$configured" ]]; then
    configured="$(detect_ip)"
  fi
  printf '%s' "$configured"
}

enforce_key_permissions() {
  local data_dir="$1"
  local sk_file="$data_dir/id_ed25519"
  local pub_file="$data_dir/id_ed25519.pub"
  if [[ -f "$sk_file" ]]; then
    chmod 0600 "$sk_file" 2>/dev/null || true
  fi
  if [[ -f "$pub_file" ]]; then
    chmod 0644 "$pub_file" 2>/dev/null || true
  fi
}

wait_for_key() {
  local data_dir="$1"
  local sk_file="$data_dir/id_ed25519"
  local pub_file="$data_dir/id_ed25519.pub"
  local i pub_val
  for ((i = 1; i <= KEY_WAIT_SECS; i++)); do
    if [[ -s "$pub_file" && -s "$sk_file" ]]; then
      pub_val="$(tr -d '\r\n' < "$pub_file" 2>/dev/null || true)"
      if [[ -n "$pub_val" ]]; then
        enforce_key_permissions "$data_dir"
        return 0
      fi
    fi
    sleep 1
  done
  echo "Error: timed out after ${KEY_WAIT_SECS}s waiting for $pub_file to be generated. Inspect logs with './deploy.sh logs'." >&2
  return 1
}

read_public_key() {
  local key_file="$1"
  local pub_key
  pub_key="$(tr -d '\r\n' < "$key_file")"
  pub_key="$(trim "$pub_key")"
  if [[ -z "$pub_key" ]]; then
    echo "Error: $key_file is empty." >&2
    return 1
  fi
  printf '%s' "$pub_key"
}

print_client_config() {
  local raw_host="$1"
  local key_file="$2"
  local id_host relay_host pub_key config_block
  id_host="$(extract_id_host "$raw_host")"
  relay_host="$(extract_relay_host "$raw_host")"
  pub_key="$(read_public_key "$key_file")"
  config_block="$(format_client_config_block "$id_host" "$relay_host" "$pub_key")"
  cat <<EOF

============================================================
RustDeskX Self-Hosted Server Ready
============================================================
${config_block}
------------------------------------------------------------
Firewall ports required:
  TCP: 21115, 21116, 21117, 21118, 21119
  UDP: 21116

Client setup:
  Open RustDeskX -> ID/Relay Server -> Paste Config
  Copy the 3 lines above (ID Server / Relay Server / Key) and paste.
============================================================
EOF
}

install_docker() {
  preflight_docker

  local host relay_with_port
  host="${RELAY_HOST:-$(read_env_var "$ENV_FILE" "RELAY_HOST")}"
  if [[ -z "$host" ]]; then
    host="$(detect_ip)"
  fi
  relay_with_port="$(format_relay_addr "$host")"

  mkdir -p "$DATA_DIR_DOCKER"
  upsert_env_var "$ENV_FILE" "RELAY_HOST" "$relay_with_port"
  if [[ -n "${RUSTDESKX_DATA_DIR:-}" ]]; then
    upsert_env_var "$ENV_FILE" "RUSTDESKX_DATA_DIR" "$DATA_DIR_DOCKER"
  fi
  if [[ "$VERSION_EXPLICIT" == "true" ]]; then
    if [[ "$SERVER_VERSION" == "latest" ]]; then
      upsert_env_var "$ENV_FILE" "RUSTDESKX_VERSION" "latest"
    else
      upsert_env_var "$ENV_FILE" "RUSTDESKX_VERSION" "v${SERVER_VERSION#v}"
    fi
  elif [[ "$SERVER_VERSION" != "latest" ]]; then
    upsert_env_var "$ENV_FILE" "RUSTDESKX_VERSION" "v${SERVER_VERSION#v}"
  fi

  (cd "$SCRIPT_DIR" && docker compose --env-file "$ENV_FILE" config -q)
  (cd "$SCRIPT_DIR" && docker compose --env-file "$ENV_FILE" up -d)
  wait_for_key "$DATA_DIR_DOCKER"
  print_client_config "$relay_with_port" "$DATA_DIR_DOCKER/id_ed25519.pub"
}

install_systemd() {
  if [[ "$(id -u)" -ne 0 ]]; then
    echo "Error: --mode systemd requires root privileges (run with sudo)." >&2
    exit 1
  fi
  if ! command -v systemctl >/dev/null 2>&1; then
    echo "Error: 'systemctl' is required for --mode systemd." >&2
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

  local host relay_with_port
  host="${RELAY_HOST:-$(read_systemd_relay_host "$SYSTEMD_HBBS_UNIT")}"
  if [[ -z "$host" ]]; then
    host="$(detect_ip)"
  fi
  relay_with_port="$(format_relay_addr "$host")"

  local need_install="false"
  if [[ ! -x /usr/local/bin/hbbs || ! -x /usr/local/bin/hbbr || "$VERSION_EXPLICIT" == "true" ]]; then
    need_install="true"
  fi

  if [[ "$need_install" == "true" ]]; then
    if [[ "$VERSION_EXPLICIT" != "true" && -x "$SCRIPT_DIR/hbbs" && -x "$SCRIPT_DIR/hbbr" ]]; then
      install -m 0755 "$SCRIPT_DIR/hbbs" /usr/local/bin/hbbs.new
      mv -f /usr/local/bin/hbbs.new /usr/local/bin/hbbs
      install -m 0755 "$SCRIPT_DIR/hbbr" /usr/local/bin/hbbr.new
      mv -f /usr/local/bin/hbbr.new /usr/local/bin/hbbr
      if [[ -x "$SCRIPT_DIR/rustdesk-utils" ]]; then
        install -m 0755 "$SCRIPT_DIR/rustdesk-utils" /usr/local/bin/rustdesk-utils.new
        mv -f /usr/local/bin/rustdesk-utils.new /usr/local/bin/rustdesk-utils
      fi
    else
      command -v curl >/dev/null 2>&1 || { echo "Error: curl is required." >&2; exit 1; }
      command -v tar >/dev/null 2>&1 || { echo "Error: tar is required." >&2; exit 1; }
      local ver tag tarball_url release_json hbbs_bin hbbr_bin utils_bin
      if [[ "$SERVER_VERSION" == "latest" ]]; then
        release_json="$(curl -fsSL "https://api.github.com/repos/${GITHUB_REPO}/releases/latest" 2>/dev/null || true)"
        tag="$(printf '%s\n' "$release_json" | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)"
        if [[ -z "$tag" ]]; then
          echo "Error: failed to resolve latest release tag from https://api.github.com/repos/${GITHUB_REPO}/releases/latest (pass --version <ver> once a release is available)." >&2
          exit 1
        fi
        ver="${tag#v}"
      else
        ver="${SERVER_VERSION#v}"
        tag="v${ver}"
      fi
      TMP_CLEANUP_DIR="$(mktemp -d)"
      tarball_url="https://github.com/${GITHUB_REPO}/releases/download/${tag}/rustdeskx-server-${ver}-${platform}.tar.gz"
      echo "Downloading ${tarball_url}..."
      curl -fSL -o "$TMP_CLEANUP_DIR/server.tar.gz" "$tarball_url"
      tar -xzf "$TMP_CLEANUP_DIR/server.tar.gz" -C "$TMP_CLEANUP_DIR"
      hbbs_bin="$(find "$TMP_CLEANUP_DIR" -type f -name hbbs | head -n 1 || true)"
      hbbr_bin="$(find "$TMP_CLEANUP_DIR" -type f -name hbbr | head -n 1 || true)"
      if [[ -z "$hbbs_bin" || -z "$hbbr_bin" ]]; then
        echo "Error: downloaded archive did not contain hbbs and hbbr binaries." >&2
        exit 1
      fi
      install -m 0755 "$hbbs_bin" /usr/local/bin/hbbs.new
      mv -f /usr/local/bin/hbbs.new /usr/local/bin/hbbs
      install -m 0755 "$hbbr_bin" /usr/local/bin/hbbr.new
      mv -f /usr/local/bin/hbbr.new /usr/local/bin/hbbr
      utils_bin="$(find "$TMP_CLEANUP_DIR" -type f -name rustdesk-utils | head -n 1 || true)"
      if [[ -n "$utils_bin" ]]; then
        install -m 0755 "$utils_bin" /usr/local/bin/rustdesk-utils.new
        mv -f /usr/local/bin/rustdesk-utils.new /usr/local/bin/rustdesk-utils
      fi
    fi
  fi

  mkdir -p "$DATA_DIR_SYSTEMD"
  chmod 0750 "$DATA_DIR_SYSTEMD"

  cat >"$SYSTEMD_HBBR_UNIT" <<EOF
[Unit]
Description=RustDeskX Relay Server (hbbr)
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=60
StartLimitBurst=10

[Service]
Type=simple
WorkingDirectory=${DATA_DIR_SYSTEMD}
ExecStart=/usr/local/bin/hbbr -k _
Restart=on-failure
RestartSec=3
TimeoutStopSec=15
LimitNOFILE=100000

[Install]
WantedBy=multi-user.target
EOF

  cat >"$SYSTEMD_HBBS_UNIT" <<EOF
[Unit]
Description=RustDeskX ID/Rendezvous Server (hbbs)
After=network-online.target rustdeskx-hbbr.service
Wants=network-online.target rustdeskx-hbbr.service
StartLimitIntervalSec=60
StartLimitBurst=10

[Service]
Type=simple
WorkingDirectory=${DATA_DIR_SYSTEMD}
ExecStart=/usr/local/bin/hbbs -r "${relay_with_port}" -k _
Restart=on-failure
RestartSec=3
TimeoutStopSec=15
LimitNOFILE=100000

[Install]
WantedBy=multi-user.target
EOF

  systemctl daemon-reload
  systemctl enable rustdeskx-hbbr.service rustdeskx-hbbs.service
  systemctl restart rustdeskx-hbbr.service rustdeskx-hbbs.service
  wait_for_key "$DATA_DIR_SYSTEMD"
  print_client_config "$relay_with_port" "$DATA_DIR_SYSTEMD/id_ed25519.pub"
}

cmd_show_config() {
  local backend data_dir key_file raw_host id_host relay_host pub_key
  backend="$(resolve_active_backend)"
  data_dir="$(resolve_data_dir_for_backend "$backend")"
  key_file="${data_dir}/id_ed25519.pub"

  if [[ -z "$data_dir" || ! -s "$key_file" ]]; then
    echo "Error: id_ed25519.pub not found. Run './deploy.sh install' first." >&2
    exit 1
  fi

  raw_host="$(resolve_configured_host "$backend")"
  id_host="$(extract_id_host "$raw_host")"
  relay_host="$(extract_relay_host "$raw_host")"
  pub_key="$(read_public_key "$key_file")"
  format_client_config_block "$id_host" "$relay_host" "$pub_key"
}

cmd_show_key() {
  if [[ "$RAW_KEY" == "true" ]]; then
    local backend data_dir key_file
    backend="$(resolve_active_backend)"
    data_dir="$(resolve_data_dir_for_backend "$backend")"
    key_file="${data_dir}/id_ed25519.pub"
    if [[ -z "$data_dir" || ! -s "$key_file" ]]; then
      echo "Error: id_ed25519.pub not found. Run './deploy.sh install' first." >&2
      exit 1
    fi
    read_public_key "$key_file"
    printf '\n'
  else
    cmd_show_config
  fi
}

print_data_health() {
  local data_dir="$1"
  local sk_file="$data_dir/id_ed25519"
  local pub_file="$data_dir/id_ed25519.pub"
  local db_file="$data_dir/db_v2.sqlite3"
  echo ""
  echo "Data directory: ${data_dir}"
  if [[ -s "$sk_file" && -s "$pub_file" ]]; then
    echo "Keypair: present (id_ed25519 / id_ed25519.pub)"
  else
    echo "Keypair: missing"
  fi
  if [[ -f "$db_file" ]]; then
    if [[ -f "${db_file}-wal" ]]; then
      echo "Database: present (${db_file}, WAL active)"
    else
      echo "Database: present (${db_file})"
    fi
  else
    echo "Database: not yet initialized"
  fi
}

cmd_status() {
  local backend data_dir
  backend="$(resolve_active_backend)"
  if [[ "$backend" == "docker" ]]; then
    if ! has_docker_compose || ! docker info >/dev/null 2>&1; then
      echo "Error: Docker daemon or Docker Compose v2 is unavailable." >&2
      exit 1
    fi
    if [[ -f "$ENV_FILE" ]]; then
      (cd "$SCRIPT_DIR" && docker compose --env-file "$ENV_FILE" ps)
    else
      (cd "$SCRIPT_DIR" && docker compose ps)
    fi
  elif [[ "$backend" == "systemd" ]]; then
    if ! command -v systemctl >/dev/null 2>&1; then
      echo "Error: 'systemctl' is unavailable." >&2
      exit 1
    fi
    systemctl status --no-pager rustdeskx-hbbs.service rustdeskx-hbbr.service || true
  else
    echo "No active deployment detected." >&2
    exit 1
  fi

  data_dir="$(resolve_data_dir_for_backend "$backend")"
  if [[ -n "$data_dir" ]]; then
    print_data_health "$data_dir"
    if [[ -s "$data_dir/id_ed25519.pub" ]]; then
      local raw_host id_host relay_host pub_key
      raw_host="$(resolve_configured_host "$backend")"
      id_host="$(extract_id_host "$raw_host")"
      relay_host="$(extract_relay_host "$raw_host")"
      pub_key="$(read_public_key "$data_dir/id_ed25519.pub")"
      echo ""
      echo "Client Config (copy into RustDeskX -> ID/Relay Server -> Paste Config):"
      format_client_config_block "$id_host" "$relay_host" "$pub_key"
    fi
  fi
}

cmd_logs() {
  local backend
  backend="$(resolve_active_backend)"
  if [[ "$backend" == "docker" ]] && has_docker_compose; then
    if [[ -f "$ENV_FILE" ]]; then
      (cd "$SCRIPT_DIR" && docker compose --env-file "$ENV_FILE" logs -f --tail=100)
    else
      (cd "$SCRIPT_DIR" && docker compose logs -f --tail=100)
    fi
  elif [[ "$backend" == "systemd" ]] && command -v journalctl >/dev/null 2>&1; then
    journalctl -u rustdeskx-hbbs.service -u rustdeskx-hbbr.service -f -n 100
  else
    echo "No log source detected." >&2
    exit 1
  fi
}

cmd_uninstall() {
  local purge="$1"
  if [[ "$MODE" == "auto" || "$MODE" == "docker" ]] && [[ -f "$ENV_FILE" || -d "$DATA_DIR_DOCKER" ]] && has_docker_compose && docker info >/dev/null 2>&1; then
    if [[ -f "$ENV_FILE" ]]; then
      (cd "$SCRIPT_DIR" && docker compose --env-file "$ENV_FILE" down) || true
      rm -f "$ENV_FILE"
    else
      (cd "$SCRIPT_DIR" && docker compose down) || true
    fi
    if [[ "$purge" == "true" ]]; then
      rm -rf "$DATA_DIR_DOCKER"
    fi
  fi
  if [[ "$MODE" == "auto" || "$MODE" == "systemd" ]] && command -v systemctl >/dev/null 2>&1 && [[ -f "$SYSTEMD_HBBS_UNIT" || -f "$SYSTEMD_HBBR_UNIT" ]]; then
    systemctl disable --now rustdeskx-hbbs.service rustdeskx-hbbr.service || true
    rm -f "$SYSTEMD_HBBS_UNIT" "$SYSTEMD_HBBR_UNIT"
    systemctl daemon-reload
    if [[ "$purge" == "true" ]]; then
      rm -rf "$DATA_DIR_SYSTEMD"
    fi
  fi
  echo "RustDeskX server stopped and removed."
}

CMD="${1:-}"
shift || true

while [[ $# -gt 0 ]]; do
  case "$1" in
    --mode)
      MODE="${2:?missing value for --mode}"
      shift 2
      ;;
    --mode=*)
      MODE="${1#*=}"
      shift
      ;;
    --relay-host)
      RELAY_HOST="${2:?missing value for --relay-host}"
      shift 2
      ;;
    --relay-host=*)
      RELAY_HOST="${1#*=}"
      [[ -n "$RELAY_HOST" ]] || { echo "Error: missing value for --relay-host" >&2; exit 1; }
      shift
      ;;
    --version)
      SERVER_VERSION="${2:?missing value for --version}"
      VERSION_EXPLICIT="true"
      shift 2
      ;;
    --version=*)
      SERVER_VERSION="${1#*=}"
      VERSION_EXPLICIT="true"
      shift
      ;;
    --raw)
      RAW_KEY="true"
      shift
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

case "$MODE" in
  auto|docker|systemd) ;;
  *)
    echo "Error: invalid mode '$MODE' (expected auto|docker|systemd)." >&2
    exit 1
    ;;
esac
validate_version "$SERVER_VERSION" || exit 1

case "$CMD" in
  install)
    resolve_mode
    if [[ "$MODE" == "docker" ]]; then
      install_docker
    else
      install_systemd
    fi
    ;;
  show-config)
    cmd_show_config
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
