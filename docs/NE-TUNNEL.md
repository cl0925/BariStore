# 无 WiFi 自签：NEProvider 隧道改造方案

> 分支 `ne-tunnel`。目标：让 BariStore 不依赖 WiFi，也不依赖 LocalDevVPN。

## 1. 为什么现在的实现离不开 WiFi

BariStore 访问设备自身的开发者服务，走的是 `10.7.0.1`：

```rust
pub const LOOPBACK: &str = "10.7.0.1";
pub const PAIRING_PORT: u16 = 49152;
```

这个地址由 LocalDevVPN 提供。实测（iPhone18,1 / iOS 27.0.1）：

| 条件 | `10.7.0.1:49152` | 说明 |
|---|---|---|
| WiFi 连上 AP（en0 有 IPv4） | 应答 `RPPairing` | 可用 |
| 纯蜂窝 | refused | en0 没有地址 |
| 个人热点（bridge100 172.20.10.1） | 静默 | lockdownd 不监听 bridge100 |
| `127.0.0.1` / `::1` | RST / 立即关闭 | 沙盒或服务端拒绝 |

LocalDevVPN 的实现等于把 `10.7.0.1` 转发到 **en0 自己的地址**，所以 en0 必须有 IP。这就是 WiFi 依赖的根。

## 2. 无 WiFi 时设备做了什么

关掉 WiFi 后，设备会把自己的 RemotePairing 服务挂到 **IPv6 loopback**：

```
browse _remotepairing._tcp
  interfaces: [ { name: lo0, type: loopback } ]
resolve
  remote = ::1%lo0.49152, local = ::1.60227, connected: true
```

但三种协议都被拒：

| 发送 | 结果 |
|---|---|
| RPPairing 明文帧（`attemptPairVerify`） | 连接立即关闭 |
| 普通 TLS ClientHello | 超时 |
| HTTP/2 前言 | 超时 |

结论：`_remotepairing._tcp` 是设备广播给**其它设备**做 pair-verify 的，自己连自己会被拒；BariStore 走的是裸 TCP + RPPairing，与它对不上。

## 3. 为什么必须用 NEProvider

| 身份 | 能否访问本机 lockdownd/remotepairingd |
|---|---|
| 普通 app（含 a-Shell / Minis 沙盒） | 不能（`127.0.0.1:62078` 直接 `PermissionError`） |
| NEPacketTunnelProvider 扩展 | 可以（系统进程，不受 app 网络沙盒那套限制） |

Seal 的 `device-loopback-v1` 能脱离 WiFi，关键就在身份，不在地址。它的 `SealTunnel.appex` 只有 94 KB，说明它没有自己写 TCP 栈，采用的是**地址改写 + 写回内核**的做法。

## 4. 架构

```
┌───────────────────────────────┐
│ 主 app（BariStore 业务逻辑）   │
│  连 10.7.0.1:49152            │
└──────────────┬────────────────┘
               │ IP 包（路由到 tunnel）
┌──────────────▼────────────────┐
│ SealTunnel 等价物              │
│  readPackets                  │
│   ├─ 解析 IPv4/TCP 头          │
│   ├─ dst 10.7.0.1 → 上游地址    │
│   ├─ 重算校验和                │
│   └─ writePackets 写回内核     │
└──────────────┬────────────────┘
               │ 内核按新目标投递
┌──────────────▼────────────────┐
│ 设备自身服务                   │
│  ::1:49152 / [上游候选]        │
└───────────────────────────────┘
```

不走自写 TCP 栈，让内核处理连接状态，隧道只做地址翻译。

## 5. 三个必须实测的假设

按优先级：

1. **上游地址**：扩展身份下发往 `::1:49152` 的包，服务是否接受？（普通 app 被拒，扩展可能不同）
2. **回程路由**：响应包会不会回到 tunnel？需要 `includedRoutes` 只含 `10.7.0.1/32`，并确认回程不被 tunnel 截获。
3. **端口发现**：无 WiFi 时服务端口是否稳定 49152，还是要扫描（BariStore 有 49153–65535 的 knock 逻辑）。

任何一条不成立，就退到"NEProvider 内建 TCP 代理"（自己维护连接表），工作量增加约 2 倍。

## 6. 里程碑

| 阶段 | 产出 | 预估 |
|---|---|---|
| M0 | Swift 骨架 + VPN 配置管理 + 端点发现 | 3 天 |
| M1 | 地址改写隧道跑通（能连上 `::1:49152` 并握手） | 1 周 |
| M2 | BariStore Rust 核心打成 `aarch64-apple-ios` 静态库 + FFI | 1 周 |
| M3 | SwiftUI 壳接上业务（登录/签名/安装） | 2 周 |
| M4 | GitHub Actions 出 IPA | 2 天 |

M1 是唯一的未知项，其余都是工程量。

## 7. 构建

不需要 Mac 本地环境，GitHub Actions 的 `macos-15` runner 可以：

```yaml
- uses: actions/checkout@v4
- run: xcodebuild -project Seal.xcodeproj -scheme Seal -sdk iphoneos -configuration Release CODE_SIGNING_ALLOWED=NO
```

产物是未签名 IPA，用现有工具签一次即可。

## 8. 法律

BariStore 是 MIT。新增的隧道代码属于本仓库，可闭源、可商用，保留原版权声明即可。不要引入 Seal 的 AGPL 代码（没有公开源码，且其第三方声明里自己也标注了 Apple corecrypto 的再分发限制）。
