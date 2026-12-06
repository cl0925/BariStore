# ne-tunnel — 设备环回隧道

BariStore 的 WiFi 依赖来自 LocalDevVPN：它把 `10.7.0.1` 转发到 **en0 自己的地址**，en0 没 IP 就失效。

这个目录放的是替代品：一个 `NEPacketTunnelProvider`，把 `10.7.0.1` 的包改写后直接写回内核，交给设备自己的 loopback 服务。不经过任何物理接口。

设计依据见 [`docs/NE-TUNNEL.md`](../docs/NE-TUNNEL.md)。

## 文件

| 文件 | 作用 |
|---|---|
| `Sources/SealPacketTunnelProvider.swift` | 扩展本体：读包、地址改写、重算校验和、写回 |
| `Sources/TunnelManager.swift` | 主 app 侧：安装/启动/停止 VPN 配置 |
| `Sources/EndpointDiscovery.swift` | Bonjour 发现 `_remotepairing._tcp`，优先 loopback |
| `Info.plist` | 扩展的 NSExtension 声明 |
| `Seal.entitlements` | 主 app 的 VPN 权限 |
| `SealTunnel.entitlements` | 扩展的 VPN 权限 |

## 接入 Xcode 工程

1. 新建 iOS App target（`com.cl0925.baristore`），加一个 **Packet Tunnel Provider** extension target（`com.cl0925.baristore.tunnel`）。
2. 把 `Sources/` 里的三个文件分别放进 app target 和 extension target —— `SealPacketTunnelProvider.swift` 只进 extension，其余两个只进 app。
3. 两个 target 都打开 **App Groups**（`group.com.cl0925.baristore`），配对记录和签名密钥要共享。
4. 主 app 的 Info.plist 加：

```xml
<key>NSBonjourServices</key>
<array>
  <string>_remotepairing._tcp</string>
  <string>_remotepairing-pairable-host._tcp</string>
</array>
<key>NSLocalNetworkUsageDescription</key>
<string>Seal 使用本地网络发布设备配对服务，并连接此设备安装应用。</string>
<key>UIBackgroundModes</key>
<array><string>audio</string></array>
```

5. entitlements：

```xml
<!-- 主 app -->
<key>com.apple.developer.networking.networkextension</key>
<array><string>packet-tunnel-provider</string></array>
<key>com.apple.security.application-groups</key>
<array><string>group.com.cl0925.baristore</string></array>
```

6. 跑起来之前，先把 BariStore 的 `LOOPBACK` 从 `10.7.0.1` 改成同一个值（默认就是），然后调用：

```swift
TunnelManager.shared.start { error in
    // 之后照旧连 10.7.0.1:49152
}
```

## 上机验证顺序

按这个顺序做，每一步不成立就停下，别往下堆：

1. **扩展能不能起**：`startTunnel` 返回 nil，系统 VPN 图标出现。
2. **包有没有进扩展**：在 `readLoop` 里打日志，`nc 10.7.0.1 49152` 应能看到 SYN。
3. **上游收不收**：把 `upstreamAddress` 换成 `::1` 再试一次。服务在 loopback 上监听 IPv6，`127.0.0.1` 可能被拒（普通 app 实测是 RST）。
4. **回程通不通**：收到 SYN-ACK 才算成功；否则检查 `excludedRoutes` 和回程是否被 `10.7.0.0/24` 截获。

## 已知未决

- 扩展身份下发往 `::1:49152` 的包，服务是否接受 —— **未经实测**，这是整个方案的唯一未知项。
- 若 IPv4 → IPv6 改写必须做，需要补一层 SIIT 头转换，或者退回用户态 TCP 栈（复用 BariStore 的 `device/tcp` 逻辑，扩展内存上限约 50 MB，要注意）。
- 端口不固定时要先跑 `EndpointDiscovery`，把拿到的端口写进 `providerConfiguration.ports`。

## 构建

`xcodebuild -project Seal.xcodeproj -scheme Seal -sdk iphoneos -configuration Release CODE_SIGNING_ALLOWED=NO`

GitHub Actions 的 `macos-15` runner 可直接跑，不需要本地 Mac。
