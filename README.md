<p align="left">
  <img src="res/logo-header.svg" alt="RustDeskX" height="44" />
</p>

# RustDeskX

RustDeskX 是基于 [RustDesk](https://github.com/rustdesk/rustdesk) 构建的跨平台远程桌面客户端与自建 `hbbs` + `hbbr`（`ID Server` + `Relay Server` + `Key`）服务端套件。客户端默认不包含任何预置服务端地址，支持自建中继/信令服务端与无服务端局域网直连（LAN Direct）两种使用方式。

## 快速开始

### 1. 局域网直连（无需服务端）

在同一局域网或内网穿透环境下，无需配置 `ID/Relay Server` 即可直接使用：

1. 在被控端打开 `设置 → 安全 → 允许 IP 直接访问`（默认 TCP 端口 `21118`，也可在主界面 `LAN Direct` 卡片直接开启并复制本机 `IP:端口`）。
2. 在控制端远程地址输入框直接填写 `<局域网IP>`、`<局域网IP>:<端口>` 或 `[IPv6]:<端口>` 发起连接。

### 2. 部署自建服务端（`hbbs` + `hbbr`）

在拥有公网 IP 或域名的 Linux 服务器上执行：

```bash
cd server
./deploy.sh install --relay-host <服务器公网IP或域名>
```

部署完成后（或随时运行 `./deploy.sh show-config` / `./deploy.sh status`），脚本会输出 3 行客户端配置块：

```text
ID Server: <服务器IP或域名>
Relay Server: <服务器IP或域名>
Key: <ed25519公钥>
```

复制这 3 行文本，在 RustDeskX 客户端点击底部状态栏 `ID/Relay Server`（或 `设置 → 网络 → ID/中继服务器`），点击「粘贴配置（Paste Config）」自动填充并保存即可连接。更多部署模式（Docker Compose / systemd / IPv6 / `rustdesk-utils doctor` 诊断）见 [server/README.md](server/README.md)。

### 3. 本地构建与测试

```bash
git clone https://github.com/crazy0x70/rustdeskx.git
cd rustdeskx

# 客户端 Rust 测试
cargo test --locked --release --lib --features "flutter,hwcodec,unix-file-copy-paste"

# 服务端（hbbs / hbbr / rustdesk-utils）构建与测试
cargo build --locked --release --manifest-path server/Cargo.toml --bins
cargo test --locked --manifest-path server/Cargo.toml

# Flutter 测试
cd flutter && flutter test --timeout 60s
```

## 开源协议

本项目遵循原项目的 [AGPL-3.0](LICENCE) 开源协议。

## 致谢

本项目基于开源远程桌面软件 [RustDesk](https://github.com/rustdesk/rustdesk) 构建。感谢 RustDesk 开发团队及开源社区贡献者的长期投入与分享。
