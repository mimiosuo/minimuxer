import Foundation
import XCTest
@testable import Minimuxer

final class RemoteEndpointReliabilityTests: XCTestCase {
    func testFailedProbeDoesNotEraseConfiguredAddress() {
        let endpoint = "192.0.2.10"
        let duringAFC = RemoteEndpointPolicy.Observation(address: endpoint, reachable: false)
        XCTAssertFalse(duringAFC.reachable)
        XCTAssertEqual(RemoteEndpointPolicy.endpoint(for: duringAFC), endpoint)
        let duringInstall = RemoteEndpointPolicy.Observation(address: endpoint, reachable: true)
        XCTAssertEqual(RemoteEndpointPolicy.endpoint(for: duringInstall), endpoint)
    }

    func testExplicitRemovalAndReplacement() {
        XCTAssertNil(RemoteEndpointPolicy.endpoint(for: .init(address: nil, reachable: true)))
        XCTAssertNil(RemoteEndpointPolicy.configuredAddress("   "))
        XCTAssertEqual(RemoteEndpointPolicy.endpoint(for: .init(address: "192.0.2.20", reachable: false)), "192.0.2.20")
    }

    func testTransientProbeFailureIsConfirmed() async {
        var attempts = 0
        var pauses = 0
        let result = await RemoteEndpointPolicy.confirm(probe: {
            attempts += 1
            return attempts == 2
        }, pause: {
            pauses += 1
            return true
        })
        XCTAssertTrue(result)
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(pauses, 1)
    }

    func testPersistentFailureHasBoundedAttempts() async {
        var attempts = 0
        let result = await RemoteEndpointPolicy.confirm(probe: {
            attempts += 1
            return false
        }, pause: { true })
        XCTAssertFalse(result)
        XCTAssertEqual(attempts, 2)
    }

    func testCancelledPauseDoesNotRetry() async {
        var attempts = 0
        let result = await RemoteEndpointPolicy.confirm(probe: {
            attempts += 1
            return false
        }, pause: { false })
        XCTAssertFalse(result)
        XCTAssertEqual(attempts, 1)
    }

    func testProbeTimeoutBounds() {
        XCTAssertEqual(RemoteEndpointPolicy.timeout(0), 250)
        XCTAssertEqual(RemoteEndpointPolicy.timeout(1_500), 1_500)
        XCTAssertEqual(RemoteEndpointPolicy.timeout(Int.max), 5_000)
    }
}
