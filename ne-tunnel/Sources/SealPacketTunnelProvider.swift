//
//  SealPacketTunnelProvider.swift
//  ne-tunnel
//
//  A NEPacketTunnelProvider that gives the app a stable address (10.7.0.1)
//  for the device's own RemotePairing / lockdownd services, without any
//  Wi-Fi interface and without LocalDevVPN.
//
//  How it works: the app connects to 10.7.0.1:49152. Those packets are routed
//  into this extension. We rewrite the destination to the upstream loopback
//  address and write the packet back into the kernel, which delivers it to the
//  local service. Replies have our tunnel address as destination (10.7.0.2),
//  come back into the extension, and we rewrite the source back to 10.7.0.1.
//
//  No TCP stack lives here: the kernel keeps the connection state. That is
//  what keeps this extension small (Seal's equivalent is ~94 KB).
//
//  Verify on device first: whether an extension-originated packet to
//  ::1:49152 is accepted by the service (a plain app's socket is refused).
//  If it is not, fall back to a user-space TCP stack (reuse BariStore's
//  baristore/device/tcp.py equivalent on the Rust side).
//

import Foundation
import NetworkExtension

final class SealPacketTunnelProvider: NEPacketTunnelProvider {

    // Injected through providerConfiguration by TunnelManager.
    private var fakeAddress: String = "10.7.0.1"      // what the app dials
    private var interfaceAddress: String = "10.7.0.2" // our side of the tunnel
    private var upstream: String = "127.0.0.1"        // where packets really go
    private var ports: [UInt16] = [49152]

    private let lock = NSLock()
    private var stopped = false

    // MARK: - Lifecycle

    override func startTunnel(options: [String: NSObject]?,
                              completionHandler: @escaping (Error?) -> Void) {
        let proto = self.protocolConfiguration as? NETunnelProviderProtocol
        let cfg = proto?.providerConfiguration ?? [:]

        if let v = cfg["fakeDeviceAddress"] as? String, !v.isEmpty { fakeAddress = v }
        if let v = cfg["interfaceAddress"] as? String, !v.isEmpty { interfaceAddress = v }
        if let v = cfg["upstreamAddress"] as? String, !v.isEmpty { upstream = v }
        if let raw = cfg["ports"] as? [NSNumber], !raw.isEmpty {
            ports = raw.map { $0.uint16Value }
        }

        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: upstream)
        let ipv4 = NEIPv4Settings(addresses: [interfaceAddress],
                                  subnetMasks: ["255.255.255.0"])
        ipv4.includedRoutes = [NEIPv4Route(destinationAddress: fakeAddress,
                                           subnetMask: "255.255.255.255")]
        ipv4.excludedRoutes = [NEIPv4Route.default()]
        settings.ipv4Settings = ipv4
        settings.mtu = 1500

        setTunnelNetworkSettings(settings) { [weak self] error in
            guard let self = self else { return }
            if let error = error {
                completionHandler(error)
                return
            }
            self.stopped = false
            self.readLoop()
            completionHandler(nil)
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason,
                             completionHandler: @escaping () -> Void) {
        lock.lock()
        stopped = true
        lock.unlock()
        completionHandler()
    }

    // MARK: - Packet pump

    private func readLoop() {
        packetFlow.readPackets { [weak self] packets, protocols in
            guard let self = self else { return }
            self.lock.lock()
            let done = self.stopped
            self.lock.unlock()
            if done { return }

            var out: [Data] = []
            out.reserveCapacity(packets.count)
            for packet in packets {
                if let rewritten = self.rewriteOutbound(packet) {
                    out.append(rewritten)
                }
            }
            if !out.isEmpty {
                self.packetFlow.writePackets(out, withProtocols: protocols)
            }
            self.readLoop()
        }
    }

    // MARK: - IPv4 / TCP rewrite

    /// Outbound: destination == fakeAddress -> upstream.
    /// Inbound (on the way back we read the kernel's echo): source == upstream -> fakeAddress.
    private func rewriteOutbound(_ packet: Data) -> Data? {
        var d = packet
        guard d.count >= 20 else { return nil }
        let version = d[0] >> 4
        guard version == 4 else { return d }          // pass IPv6 through untouched
        let ihl = Int(d[0] & 0x0F) * 4
        guard ihl >= 20, d.count >= ihl + 20 else { return nil }

        let dst = ipv4String(d, offset: 16)
        let src = ipv4String(d, offset: 12)

        if dst == fakeAddress {
            // outbound: retarget to upstream
            guard let up = ipv4Bytes(upstream) else { return nil }
            d.replaceSubrange(16..<20, with: up)
            fixChecksums(&d, ihl: ihl)
            return d
        }

        if src == upstream {
            // reply coming back from the service
            guard let fake = ipv4Bytes(fakeAddress) else { return nil }
            d.replaceSubrange(12..<16, with: fake)
            fixChecksums(&d, ihl: ihl)
            return d
        }

        return d
    }

    private func fixChecksums(_ d: inout Data, ihl: Int) {
        // IP header checksum
        d.replaceSubrange(10..<12, with: [0, 0])
        var sum: UInt32 = 0
        var i = 0
        while i < ihl {
            let word = (UInt32(d[i]) << 8) | UInt32(d[i + 1])
            sum &+= word
            i += 2
        }
        while (sum >> 16) != 0 { sum = (sum & 0xFFFF) + (sum >> 16) }
        let ipCheck = UInt16(~sum & 0xFFFF)
        d[10] = UInt8(ipCheck >> 8)
        d[11] = UInt8(ipCheck & 0xFF)

        // TCP checksum with pseudo header
        guard d.count >= ihl + 20, d[9] == 6 else { return }
        let tcpStart = ihl
        let tcpLen = d.count - ihl
        let sumOffset = tcpStart + 16
        d.replaceSubrange(sumOffset..<sumOffset + 2, with: [0, 0])

        var tcpSum: UInt32 = 0
        // pseudo header: src(4) + dst(4) + zero + proto + tcpLen
        for off in [12, 16] {
            tcpSum &+= (UInt32(d[off]) << 8) | UInt32(d[off + 1])
            tcpSum &+= (UInt32(d[off + 2]) << 8) | UInt32(d[off + 3])
        }
        tcpSum &+= UInt32(d[9])
        tcpSum &+= UInt32(tcpLen)

        var j = tcpStart
        while j + 1 < d.count {
            tcpSum &+= (UInt32(d[j]) << 8) | UInt32(d[j + 1])
            j += 2
        }
        if j < d.count {
            tcpSum &+= (UInt32(d[j]) << 8)
        }
        while (tcpSum >> 16) != 0 { tcpSum = (tcpSum & 0xFFFF) + (tcpSum >> 16) }
        let tcpCheck = UInt16(~tcpSum & 0xFFFF)
        d[sumOffset] = UInt8(tcpCheck >> 8)
        d[sumOffset + 1] = UInt8(tcpCheck & 0xFF)
    }

    private func ipv4String(_ d: Data, offset: Int) -> String {
        "\(d[offset]).\(d[offset + 1]).\(d[offset + 2]).\(d[offset + 3])"
    }

    private func ipv4Bytes(_ s: String) -> Data? {
        let parts = s.split(separator: ".")
        guard parts.count == 4 else { return nil }
        var data = Data()
        for p in parts {
            guard let v = UInt8(p) else { return nil }
            data.append(v)
        }
        return data
    }
}
