# RustDeskX 自建服务端部署指南

`server/` 目录包含 RustDeskX 服务端（`hbbs`、`hbbr`、`rustdesk-utils`）的独立 Rust 源码、多阶段 [`Dockerfile`](Dockerfile)、[`docker-compose.yml`](docker-compose.yml)（默认镜像 `ghcr.io/crazy0x70/rustdeskx-server`）以及部署脚本 [`deploy.sh`](deploy.sh)。

- `hbbs`：ID / 信令服务器，默认启用 `-k _` 强制 Ed25519 公钥鉴权，设备记录以 SQLite WAL 模式持久化在 `db_v2.sqlite3`。
- `hbbr`：中继流量转发服务器，同样使用 `-k _` 与 `hbbs` 共享 `id_ed25519` 密钥。
- `rustdesk-utils`：密钥生成、校验与端口连通性诊断工具。
- RustDeskX 仅保留自建 `hbbs` + `hbbr` 与局域网直连（LAN Direct），不包含账号、云端地址簿、设备分组、Web 控制台与 `:21114` API 服务器，客户端出厂不含任何预置服务器地址。

## 开放端口

在服务器防火墙 / 云安全组中放行以下端口：

| 端口 | 协议 | 用途 |
| --- | --- | --- |
| `21115` | TCP | `hbbs` NAT 类型测试 |
| `21116` | TCP / UDP | `hbbs` ID 注册、心跳与打洞信令 |
| `21117` | TCP | `hbbr` 中继流量转发 |
| `21118` | TCP | `hbbs` WebSocket 支持（可选） |
| `21119` | TCP | `hbbr` WebSocket 支持（可选） |

## 方式一：Docker Compose 部署（推荐）

需预先安装 Docker Engine 与 Docker Compose v2 插件（`docker compose`）。`server/docker-compose.yml` 默认拉取 `ghcr.io/crazy0x70/rustdeskx-server:${RUSTDESKX_VERSION:-latest}`（支持 `linux/amd64` 与 `linux/arm64`）：

```bash
cd server
chmod +x deploy.sh
./deploy.sh install --mode docker --relay-host <服务器公网IP或域名>
```

- IPv6 地址示例：`--relay-host 2001:db8::1` 或 `--relay-host '[2001:db8::1]:21117'`。
- 指定发布版本：附加 `--version 0.1.0`（会在 `server/.env` 中写入 `RUSTDESKX_VERSION="v0.1.0"`，并保留 `.env` 中已有的自定义配置）。
- 脚本会在启动前执行 `docker compose config -q` 预检，启动后等待 `id_ed25519`（权限 `0600`）与 `id_ed25519.pub` 生成，并打印可直接复制的客户端配置块。

常用管理命令：

```bash
./deploy.sh show-config        # 仅输出 3 行客户端配置块，便于直接复制
./deploy.sh show-key           # 输出 3 行客户端配置块（加 --raw 仅输出公钥）
./deploy.sh status             # 查看服务状态、密钥/SQLite WAL 状态与配置块
./deploy.sh logs               # 查看实时日志
./deploy.sh uninstall          # 停止并移除容器（加 --purge 同时删除数据目录）
```

如需从本仓库源码本地构建 Docker 镜像，请在仓库根目录执行：

```bash
docker build -f server/Dockerfile -t ghcr.io/crazy0x70/rustdeskx-server:latest .
```

## 方式二：Linux 原生 systemd 部署

在目标 Linux 服务器上直接安装为系统服务：

```bash
cd server
sudo ./deploy.sh install --mode systemd --relay-host <服务器公网IP或域名>
```

- 默认拉取 GitHub Release 对应架构的 `rustdeskx-server-<version>-linux-<amd64|arm64>.tar.gz`（可用 `--version <ver>` 指定版本）并安装到 `/usr/local/bin/`。
- 若 `server/` 同目录已有本地编译的 `hbbs`、`hbbr`（及可选 `rustdesk-utils`），会直接安装本地二进制并配置 `rustdeskx-hbbr.service` 与 `rustdeskx-hbbs.service`（数据目录 `/var/lib/rustdeskx-server`）。
- 重复执行 `install` 会更新配置并重启服务使其立即生效。

## 方式三：本地从源码编译服务端

在仓库根目录执行：

```bash
cargo build --locked --release --manifest-path server/Cargo.toml --bins
cargo test --locked --manifest-path server/Cargo.toml
```

编译产物位于 `server/target/release/`（`hbbs`、`hbbr`、`rustdesk-utils`）。

## 客户端粘贴配置

`deploy.sh install`、`show-config`、`show-key` 与 `status` 均输出以下固定格式的 3 行配置块：

```text
ID Server: <服务器IP或域名>
Relay Server: <服务器IP或域名>
Key: <ed25519公钥>
```

在 RustDeskX 客户端配置步骤：

1. 点击底部状态栏 `ID/Relay Server`（或 `设置 → 网络 → ID/中继服务器`）。
2. 复制上面的 3 行文本，点击对话框中的「粘贴配置（Paste Config）」按钮，客户端会自动填充 `ID Server`、`Relay Server` 与 `Key` 并清理首尾空白或多余协议前缀。
3. 保存后等待状态栏变为就绪，即可通过设备 ID 连接。

若仅在局域网内使用，无需部署服务端：在被控端开启 `设置 → 安全 → 允许 IP 直接访问`（默认端口 `21118`），控制端直接输入 `<局域网IP>` 或 `<局域网IP>:21118` 即可直连。

## 运维与诊断

### 数据持久化

数据目录（Docker 模式为 `server/data/`，systemd 模式为 `/var/lib/rustdeskx-server/`）包含：

- `id_ed25519` / `id_ed25519.pub`：服务端 Ed25519 密钥对（私钥权限 `0600`）。迁移服务器时需一并备份；重装不加 `--purge` 会自动复用现有密钥。
- `db_v2.sqlite3`（及 WAL 文件 `-wal`、`-shm`）：设备 ID 与公钥注册库，默认开启 `WAL` 日志模式与 `busy_timeout=5000ms`（可通过 `MAX_DATABASE_CONNECTIONS`、`SQLITE_BUSY_TIMEOUT_MS` 调整）。

### 使用 `rustdesk-utils` 检查连通性与密钥

```bash
# 检查核心端口（21115/21116/21117）与可选 WebSocket 端口（21118/21119）
rustdesk-utils doctor <服务器IP或域名>

# 校验客户端填入的公钥格式是否正确
rustdesk-utils validatekey "<公钥内容>"

# 校验公私钥对是否匹配
rustdesk-utils validatekeypair "<公钥内容>" "<私钥内容>"
```
