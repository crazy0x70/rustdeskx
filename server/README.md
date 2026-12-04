# RustDeskX 原生自建服务端部署指南

`server/` 目录原生包含 RustDeskX 服务端（`hbbs`、`hbbr`、`rustdesk-utils`）的独立 Rust 源码、多阶段构建 [`Dockerfile`](Dockerfile)、[`docker-compose.yml`](docker-compose.yml)（默认使用 GHCR 镜像 `ghcr.io/crazy0x70/rustdeskx-server`）以及一键部署脚本 [`deploy.sh`](deploy.sh)。

- `hbbs`：ID / 信令服务器，默认开启 `-k _` 强制加密公钥认证。
- `hbbr`：中继流量转发服务器。
- `rustdesk-utils`：服务端辅助工具（如密钥生成与诊断）。
- RustDeskX 纯粹面向自建 `hbbs` + `hbbr` 模式，客户端不内置任何公共或预置服务端地址，且已完整移除所有 Pro / API 服务器功能（账号、云端地址簿、设备分组、Web 控制台与 API 服务器），无需配置或开放 `:21114` 端口，仅需在客户端运行时填入 `ID Server`、`Relay Server` 与 `Key`。

## 开放端口

在服务器防火墙 / 云安全组中放行以下端口：

| 端口 | 协议 | 用途 |
| --- | --- | --- |
| `21115` | TCP | `hbbs` NAT 类型测试 |
| `21116` | TCP / UDP | `hbbs` ID 注册、心跳与打洞信令 |
| `21117` | TCP | `hbbr` 中继流量转发 |
| `21118` | TCP | `hbbs` WebSocket 支持（可选） |
| `21119` | TCP | `hbbr` WebSocket 支持（可选） |

## 方式一：Docker Compose 一键部署（推荐）

`server/docker-compose.yml` 默认拉取 GHCR 多架构镜像 `ghcr.io/crazy0x70/rustdeskx-server:${RUSTDESKX_VERSION:-latest}`（支持 `linux/amd64` 与 `linux/arm64`）：

```bash
cd server
chmod +x deploy.sh
./deploy.sh install --mode docker --relay-host <你的服务器公网IP或域名>
```

如需固定某个已发布版本（例如 `0.1.0`），可附加 `--version 0.1.0`（脚本会自动在 `server/.env` 中写入 `RUSTDESKX_VERSION=v0.1.0`）。

脚本启动后会自动等待公钥生成，并输出客户端所需的 `ID Server`、`Relay Server` 和 `Key`（来自 `server/data/id_ed25519.pub`）。

常用管理命令：

```bash
./deploy.sh show-key   # 查看公钥 Key
./deploy.sh status     # 查看服务状态
./deploy.sh logs       # 查看实时日志
./deploy.sh uninstall  # 停止并移除容器（加 --purge 同时清理数据目录）
```

如需从本仓库源码本地构建 Docker 镜像，请在**仓库根目录**执行：

```bash
docker build -f server/Dockerfile -t ghcr.io/crazy0x70/rustdeskx-server:latest .
```

## 方式二：Linux 原生 systemd 部署（无 Docker）

在目标 Linux 服务器上可直接通过 `deploy.sh` 安装：

```bash
cd server
sudo ./deploy.sh install --mode systemd --relay-host <你的服务器公网IP或域名>
```

- 默认拉取本仓库最新 GitHub Release 中的对应架构 `rustdeskx-server-<version>-linux-<amd64|arm64>.tar.gz` 压缩包（也可通过 `--version <ver>` 指定版本），并安装 `hbbs`、`hbbr` 与 `rustdesk-utils` 到 `/usr/local/bin/`。
- 如果已将本地编译好的 `hbbs`、`hbbr`（以及可选的 `rustdesk-utils`）放在 `server/` 同目录，脚本会直接安装本地二进制并注册 `rustdeskx-hbbs.service` 与 `rustdeskx-hbbr.service`。

## 方式三：本地从源码编译服务端

在仓库根目录执行：

```bash
cargo build --locked --release --manifest-path server/Cargo.toml --bins
cargo test --locked --manifest-path server/Cargo.toml
```

编译产物位于 `server/target/release/`（`hbbs`、`hbbr`、`rustdesk-utils`）。

## 客户端连接自建服务端

RustDeskX 客户端纯粹面向自建 `hbbs` + `hbbr`（无需 API 服务器，且已移除账号、云端地址簿、设备分组、Web 控制台等 Pro/API 功能），出厂不包含任何硬编码服务器。请在客户端运行时手动配置：

1. 打开 **RustDeskX** → 点击底部状态栏 **`ID/Relay Server`**（或 `设置 → 网络 → ID/中继服务器`）。
2. 按实际部署信息填入：
   - **ID 服务器**：`<你的服务器公网IP或域名>`
   - **中继服务器**：`<你的服务器公网IP或域名>`（留空时由 `hbbs -r` 自动下发）
   - **Key**：`./deploy.sh show-key` 输出的 `id_ed25519.pub` 公钥内容
3. 保存后等待状态栏提示“就绪”，即可发起远程连接。
