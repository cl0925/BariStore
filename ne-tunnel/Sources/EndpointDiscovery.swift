//
//  EndpointDiscovery.swift
//  ne-tunnel
//
//  Finds the device's own RemotePairing endpoint through Bonjour.
//
//  On iOS 27 with Wi-Fi off, this service moves to the loopback interface:
//
//      _remotepairing._tcp   ->   ::1%lo0.49152
//
//  With Wi-Fi on it answers on en0 (the device's own Wi-Fi address). Both are
//  reachable from a tunnel extension, neither is reachable from a plain app's
//  socket to 127.0.0.1 (the sandbox reports PermissionError on 62078 and the
//  service resets 49152).
//
//  Requires NSBonjourServices = ["_remotepairing._tcp"] in Info.plist.
//

import Foundation
import Network

final class EndpointDiscovery {

    struct Endpoint {
        let port: UInt16
        let overLoopback: Bool
        let interfaceName: String
    }

    enum DiscoveryError: Error {
        case timedOut
        case noServices
    }

    private var browser: NWBrowser?
    private var connections: [NWConnection] = []

    /// Browses for `timeout` seconds and reports every resolved endpoint,
    /// loopback first.
    func discover(timeout: TimeInterval = 5,
                  completion: @escaping (Result<[Endpoint], DiscoveryError>) -> Void) {

        let params = NWParameters.tcp
        params.includePeerToPeer = true

        let browser = NWBrowser(for: .bonjour(type: "_remotepairing._tcp", domain: nil),
                                using: params)
        self.browser = browser

        var found: [Endpoint] = []
        var finished = false
        let group = DispatchGroup()
        let queue = DispatchQueue(label: "seal.endpoint.discovery")

        let finish = { [weak self] in
            queue.async {
                guard !finished else { return }
                finished = true
                self?.browser?.cancel()
                self?.connections.forEach { $0.cancel() }
                self?.connections.removeAll()
                if found.isEmpty {
                    completion(.failure(.noServices))
                } else {
                    let sorted = found.sorted { $0.overLoopback && !$1.overLoopback }
                    completion(.success(sorted))
                }
            }
        }

        browser.browseResultsChangedHandler = { results, _ in
            for result in results {
                group.enter()
                let conn = NWConnection(to: result.endpoint, using: params)
                self.connections.append(conn)
                conn.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        let path = conn.currentPath
                        let interfaces = path?.availableInterfaces ?? []
                        let loopback = interfaces.contains { $0.type == .loopback }
                        let name = interfaces.first?.name ?? "?"
                        if let remote = conn.currentPath?.remoteEndpoint,
                           case let .hostPort(_, port) = remote {
                            found.append(Endpoint(port: port.rawValue,
                                                  overLoopback: loopback,
                                                  interfaceName: name))
                        }
                        conn.cancel()
                        group.leave()
                    case .failed, .cancelled:
                        conn.cancel()
                        group.leave()
                    default:
                        break
                    }
                }
                conn.start(queue: queue)
            }
        }

        browser.stateUpdateHandler = { state in
            if case .failed = state { finish() }
        }
        browser.start(queue: queue)

        queue.asyncAfter(deadline: .now() + timeout) {
            group.wait(timeout: .now() + 0.5)
            finish()
        }
    }

    func cancel() {
        browser?.cancel()
        connections.forEach { $0.cancel() }
    }
}
