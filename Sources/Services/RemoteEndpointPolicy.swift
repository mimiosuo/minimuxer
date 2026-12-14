//
// RemoteEndpointPolicy.swift
// Minimuxer
//

import Foundation

/// A reachability observation is advisory: only explicit configuration can
/// choose or remove an endpoint. A failed probe must not retire an authenticated
/// transport that may still be carrying an AFC or installation request.
struct RemoteEndpointPolicy: Sendable {
    static let minimumTimeoutMs = 250
    static let maximumTimeoutMs = 5_000
    static let retryDelayNs: UInt64 = 300_000_000

    static func timeout(_ requested: Int) -> Int {
        min(maximumTimeoutMs, max(minimumTimeoutMs, requested))
    }

    static func configuredAddress(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let ip = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return ip.isEmpty ? nil : ip
    }

    struct Observation: Equatable, Sendable {
        let address: String?
        let reachable: Bool

        init(address: String?, reachable: Bool) {
            self.address = address
            self.reachable = address != nil && reachable
        }
    }

    /// Confirm a negative result once before declaring the endpoint unreachable.
    /// No more than two attempts, and no retry after cancellation.
    static func confirm(
        probe: () async -> Bool,
        pause: () async -> Bool
    ) async -> Bool {
        guard !Task.isCancelled else { return false }
        if await probe() { return true }
        guard !Task.isCancelled, await pause(), !Task.isCancelled else { return false }
        return await probe()
    }

    /// Pure selection used by the network observer. Reachability is not a
    /// prerequisite for retaining the address; actual device calls still
    /// perform normal authenticated connection and error handling.
    static func endpoint(for observation: Observation) -> String? {
        observation.address
    }
}
