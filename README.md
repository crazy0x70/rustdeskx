<p align="left">
  <img src="res/logo-header.svg" alt="RustDeskX" height="44" />
</p>

# RustDeskX

**RustDeskX** 是基于 [RustDesk](https://github.com/rustdesk/rustdesk) 构建的跨平台远程桌面客户端与独立自建 `hbbs` + `hbbr`（`ID Server` + `Relay Server` + `Key`）服务端套件。

## 快速开始

### 1. 部署自建服务端（`hbbs` + `hbbr`）

```bash
cd server
./deploy.sh install --relay-host <你的服务器公网IP或域名>
```

客户端默认不包含任何预置服务端地址。部署完成后，在 RustDeskX 客户端界面点击底部状态栏 **`ID/Relay Server`**（或 `设置 → 网络 → ID/中继服务器`），手动填入你的服务器地址与部署输出的 `Key` 即可连接（详见 [server/README.md](server/README.md)）。

### 2. 本地构建与测试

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

本项目基于开源远程桌面软件 **[RustDesk](https://github.com/rustdesk/rustdesk)** 构建。感谢 RustDesk 开发团队及开源社区贡献者的长期投入与分享。
