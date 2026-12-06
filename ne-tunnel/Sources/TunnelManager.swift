//
//  TunnelManager.swift
//  ne-tunnel
//
//  Installs and starts the packet tunnel that replaces LocalDevVPN.
//  The app never talks to the extension directly: it just dials 10.7.0.1,
//  and the tunnel puts those packets where the device's services listen.
//
//  First start shows the system "VPN" permission sheet once. After that the
//  tunnel can be started from code, including in the background, and keeps
//  running while the app is suspended (unlike a normal socket).
//

import Foundation
import NetworkExtension

final class TunnelManager {

    static let shared = TunnelManager()

    /// Must match the extension's bundle id in the Xcode project.
    static let providerBundleIdentifier = "com.cl0925.baristore.tunnel"

    struct Config {
        var fakeDeviceAddress = "10.7.0.1"
        var interfaceAddress = "10.7.0.2"
        var upstreamAddress = "127.0.0.1"
        var ports: [UInt16] = [49152]
    }

    private(set) var manager: NETunnelProviderManager?
    private var statusHandler: ((NEVPNStatus) -> Void)?

    // MARK: - Install / load

    func load(_ completion: @escaping (Result<NETunnelProviderManager, Error>) -> Void) {
        NETunnelProviderManager.loadAllFromPreferences { managers, error in
            if let error = error {
                completion(.failure(error))
                return
            }
            let existing = managers?.first {
                ($0.protocolConfiguration as? NETunnelProviderProtocol)?
                    .providerBundleIdentifier == Self.providerBundleIdentifier
            }
            let manager = existing ?? NETunnelProviderManager()

            let proto = (manager.protocolConfiguration as? NETunnelProviderProtocol)
                ?? NETunnelProviderProtocol()
            proto.providerBundleIdentifier = Self.providerBundleIdentifier
            proto.serverAddress = "device-loopback"
            proto.providerConfiguration = [
                "fakeDeviceAddress": "10.7.0.1",
                "interfaceAddress": "10.7.0.2",
                "upstreamAddress": "127.0.0.1",
                "ports": [49152]
            ]
            manager.protocolConfiguration = proto
            manager.localizedDescription = "BariStore Tunnel"
            manager.isEnabled = true

            manager.saveToPreferences { error in
                if let error = error {
                    completion(.failure(error))
                } else {
                    // Reload: the identifier is only valid after save.
                    manager.loadFromPreferences { _ in
                        self.manager = manager
                        completion(.success(manager))
                    }
                }
            }
        }
    }

    // MARK: - Start / stop

    func start(_ config: Config = Config(),
               completion: @escaping (Error?) -> Void) {
        load { result in
            switch result {
            case .failure(let error):
                completion(error)
            case .success(let manager):
                if let proto = manager.protocolConfiguration as? NETunnelProviderProtocol {
                    proto.providerConfiguration = [
                        "fakeDeviceAddress": config.fakeDeviceAddress,
                        "interfaceAddress": config.interfaceAddress,
                        "upstreamAddress": config.upstreamAddress,
                        "ports": config.ports.map { NSNumber(value: $0) }
                    ]
                    manager.protocolConfiguration = proto
                }
                manager.isEnabled = true
                manager.saveToPreferences { error in
                    if let error = error { completion(error); return }
                    do {
                        try manager.connection.startVPNTunnel()
                        completion(nil)
                    } catch {
                        completion(error)
                    }
                }
            }
        }
    }

    func stop() {
        manager?.connection.stopVPNTunnel()
    }

    func observeStatus(_ handler: @escaping (NEVPNStatus) -> Void) {
        statusHandler = handler
        NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let status = self?.manager?.connection.status else { return }
            handler(status)
        }
    }

    var isRunning: Bool {
        manager?.connection.status == .connected
    }
}
