//
// GatewayConnectionConfiguration.swift
//

import Foundation
import MinimuxerCommon

/// Desired configuration can be updated while a native call is running.
/// A native call uses one immutable snapshot; native handles are retired only
/// by the serial native-operation queue, never by a reachability callback.
package struct GatewayConnectionConfiguration: Equatable, Sendable {
    package var endpoint: String? = nil
    package var ports: [PairingProtocol: UInt16] = [:]
    package var revision: UInt64 = 0

    package func port(for proto: PairingProtocol) -> UInt16 {
        ports[proto] ?? proto.defaultPort
    }

    package mutating func setEndpoint(_ endpoint: String?) {
        guard self.endpoint != endpoint else { return }
        self.endpoint = endpoint
        revision &+= 1
    }

    package mutating func setPort(_ port: UInt16, for proto: PairingProtocol) {
        guard self.port(for: proto) != port else { return }
        ports[proto] = port
        revision &+= 1
    }
}
