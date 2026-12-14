import Foundation
import MinimuxerCommon

private enum TestError: Error { case failed(String) }
private func check(_ condition: Bool, _ message: String) throws {
    if !condition { throw TestError.failed(message) }
}

private final class FakeGateway: BaseDeviceGateway, @unchecked Sendable {
    private let countLock = NSLock()
    private var count = 0
    var invalidations: Int { countLock.withLock { count } }
    override func invalidateConnection() { countLock.withLock { count += 1 } }
    func readSnapshot() async throws -> String? {
        try await withGatewayOperation { self.operationEndpointIp }
    }
    func block(entered: DispatchSemaphore, release: DispatchSemaphore, timeout: Double) async throws -> String? {
        try await withGatewayOperation(timeout: timeout) {
            let original = self.operationEndpointIp
            entered.signal()
            guard release.wait(timeout: .now() + 5) == .success else { throw TestError.failed("fixture release timed out") }
            guard original == self.operationEndpointIp else { throw TestError.failed("snapshot changed during native call") }
            return self.operationEndpointIp
        }
    }
}

@main
struct RemoteEndpointRegression {
    static func main() async throws {
        var attempts = 0
        let recovered = await RemoteEndpointPolicy.confirm(probe: {
            attempts += 1
            return attempts == 2
        }, pause: { true })
        try check(recovered && attempts == 2, "one failed probe then recovery")
        attempts = 0
        let unreachable = await RemoteEndpointPolicy.confirm(probe: {
            attempts += 1
            return false
        }, pause: { true })
        try check(!unreachable && attempts == 2, "bounded persistent failure")
        let observation = RemoteEndpointPolicy.Observation(address: "192.0.2.10", reachable: false)
        try check(!observation.reachable && RemoteEndpointPolicy.endpoint(for: observation) == "192.0.2.10", "failed probe retains address")
        try check(RemoteEndpointPolicy.endpoint(for: .init(address: nil, reachable: true)) == nil, "explicit removal")
        try check(RemoteEndpointPolicy.timeout(Int.max) == 5000, "bounded timeout")
        let gateway = try FakeGateway()
        gateway.setDeviceEndpointIp("192.0.2.10")
        let revision = gateway.deviceSessionRevision
        let initial = try await gateway.readSnapshot()
        try check(initial == "192.0.2.10", "initial configured snapshot")
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let active = Task.detached { try await gateway.block(entered: entered, release: release, timeout: 4) }
        guard entered.wait(timeout: .now() + 2) == .success else { throw TestError.failed("operation did not start") }
        let count = gateway.invalidations
        let changed = gateway.setDiscoveredPortIfIdle(50000, for: .rppairing, expectedPort: gateway.getPort(for: .rppairing), expectedEndpoint: "192.0.2.10")
        try check(!changed && gateway.hasActiveOperation, "discovery cannot change live transport")
        gateway.setDeviceEndpointIp("192.0.2.20")
        try check(gateway.invalidations == count, "cannot free handles during AFC/installation")
        try check(gateway.deviceSessionRevision != revision, "explicit endpoint changes retire staged identity")
        release.signal()
        let completed = try await active.value
        try check(completed == "192.0.2.10", "active operation retains its immutable snapshot")
        let next = try await gateway.readSnapshot()
        try check(next == "192.0.2.20" && gateway.invalidations == count + 1, "next operation applies new endpoint")
        let timeoutEntered = DispatchSemaphore(value: 0)
        let timeoutRelease = DispatchSemaphore(value: 0)
        let timed = Task.detached { try await gateway.block(entered: timeoutEntered, release: timeoutRelease, timeout: 0.5) }
        guard timeoutEntered.wait(timeout: .now() + 2) == .success else { throw TestError.failed("timeout operation did not start") }
        do {
            _ = try await timed.value
            throw TestError.failed("expected deadline")
        } catch let error as DeviceGatewayError {
            try check(error.reason.contains("outcome is unknown"), "timeout reports unknown outcome")
        }
        let beforeRelease = gateway.invalidations
        do {
            _ = try await gateway.readSnapshot()
            throw TestError.failed("expected quarantine")
        } catch let error as DeviceGatewayError {
            try check(error.reason.contains("still running"), "quarantine prevents duplicate action")
        }
        try check(gateway.invalidations == beforeRelease, "timeout must not free live handles")
        timeoutRelease.signal()
        for _ in 0..<100 {
            if !gateway.hasActiveOperation { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        try check(!gateway.hasActiveOperation && gateway.invalidations == beforeRelease + 1, "retire transport after native call returns")
        let recoveredSnapshot = try await gateway.readSnapshot()
        try check(recoveredSnapshot == "192.0.2.20", "new work admitted after safe cleanup")
        print("PASS: endpoint policy, native snapshot, port protection, staged identity, timeout, quarantine and recovery")
    }
}
