//
//  DeviceEndpoint.swift
//  Minimuxer
//
//  Original Rust Implementation by @jkcoxson
//  Swift Port created by Magesh K on 02/03/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation
internal import DeviceGatewayAPI

actor DeviceEndpoint {

    let deviceProvider: DeviceProvider
    var gateway: any DeviceGatewayAPI {
        deviceProvider.gateway
    }

    init(deviceProvider: DeviceProvider) {
        self.deviceProvider = deviceProvider
    }

    func ip() throws -> String {
        guard let ip = gateway.deviceEndpointIp else { throw MinimuxerInternalError.deviceEndpointNotInitialized }
        return ip
    }

    func update(_ newIP: String) {
        self.gateway.setDeviceEndpointIp(newIP)
        verboseLog("[minimuxer] device endpoint updated -> \(newIP)")
    }

    func clear() {
        self.gateway.setDeviceEndpointIp(nil)
        verboseLog("[minimuxer] device endpoint cleared -> nil")
    }

    var isInitialized: Bool {
        gateway.deviceEndpointIp != nil
    }
}
