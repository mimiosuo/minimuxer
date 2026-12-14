//
//  DeviceConnectionManager.swift
//  Minimuxer
//
//  Created by Magesh K on 16/08/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation
internal import MinimuxerCommon
internal import DeviceGatewayAPI

actor DeviceConnectionManager {
    let deviceProvider: DeviceProvider
    var gateway: any DeviceGatewayAPI {
        deviceProvider.gateway
    }

    private var interfacesCache: Set<NetInfo> = []
    private var connectionConfigCache: ConnectionConfigBinding?
    private var lastConnectionMode: DeviceConnectionMode? = nil
    private var refreshGeneration: UInt64 = 0

    private func configuredRemoteAddress() -> String? {
        RemoteEndpointPolicy.configuredAddress(connectionConfigCache?.getRemoteServerIp())
    }

    private func remoteProbeIsCurrent(_ generation: UInt64, _ ip: String?, _ probeGateway: any DeviceGatewayAPI, _ port: UInt16, _ proto: PairingProtocol) -> Bool {
        refreshGeneration == generation &&
        getPreferredConnectionMode() == .remoteServer &&
        configuredRemoteAddress() == ip &&
        gateway === probeGateway &&
        gateway.pairingFileType == proto &&
        gateway.servicePort == port
    }

    /// Used only for the remote mode; local VPN discovery retains its existing behavior.
    private func probeRemote(_ ip: String?, generation: UInt64) async -> Bool? {
        guard let ip else { return false }
        let probeGateway = gateway
        let proto = probeGateway.pairingFileType
        let port = probeGateway.servicePort
        let timeout = RemoteEndpointPolicy.timeout(deviceProbeTimeout)
        // Do not open competing advisory connections during native operations.
        if probeGateway.hasActiveOperation {
            return remoteServerIp == ip && isRemoteServerIpReachable
        }
        let reachable = await RemoteEndpointPolicy.confirm(probe: {
            guard !probeGateway.hasActiveOperation else { return false }
            return (try? await withFFIDispatch {
                NetworkUtils.testTCP(ip: ip, port: port, timeoutMs: timeout)
            }) ?? false
        }, pause: {
            do {
                try await Task.sleep(nanoseconds: RemoteEndpointPolicy.retryDelayNs)
                return true
            } catch { return false }
        })
        guard !Task.isCancelled, remoteProbeIsCurrent(generation, ip, probeGateway, port, proto) else { return nil }
        // A probe that overlapped the start of an operation is not authoritative.
        guard !probeGateway.hasActiveOperation else { return remoteServerIp == ip && isRemoteServerIpReachable }
        if reachable { return true }
        guard let resolver = connectionConfigCache?.resolveServicePort else { return false }
        let resolved = await resolver(ServicePort(protocolType: proto, port: port))
        guard !Task.isCancelled, remoteProbeIsCurrent(generation, ip, probeGateway, port, proto) else { return nil }
        guard !probeGateway.hasActiveOperation else { return remoteServerIp == ip && isRemoteServerIpReachable }
        guard resolved.protocolType == proto, resolved.port != port else { return false }
        let candidateReachable = (try? await withFFIDispatch {
            NetworkUtils.testTCP(ip: ip, port: resolved.port, timeoutMs: timeout)
        }) ?? false
        guard !Task.isCancelled, remoteProbeIsCurrent(generation, ip, probeGateway, port, proto) else { return nil }
        guard candidateReachable else { return false }
        // A successful candidate is applied only if no native operation has started.
        let applied = probeGateway.setDiscoveredPortIfIdle(resolved.port, for: proto, expectedPort: port, expectedEndpoint: ip)
        if applied { connectionConfigCache?.didApplyServicePort?(resolved) }
        return applied
    }

    func remoteObservation() -> RemoteEndpointPolicy.Observation? {
        guard getPreferredConnectionMode() == .remoteServer,
              configuredRemoteAddress() == remoteServerIp else { return nil }
        return .init(address: remoteServerIp, reachable: isRemoteServerIpReachable)
    }
    
    // local vpn params
    var vpnIface: TunnelNetInfo?
    var reportedPeerIp: String?
    var derivedPeerIp: String?
    var derivedPeerSubnetMask: String?
    var isDerivedPeerIpReachable = false
    var overridePeerIp: String?
    var isOverridePeerIpReachable = false

    // remote server params
    var remoteServerIp: String?
    var isRemoteServerIpReachable = false

    private let lock = NSLock()
    private nonisolated(unsafe) var cachedDeviceProbeTimeout: Int

    nonisolated var deviceProbeTimeout: Int {
        get { lock.withLock { cachedDeviceProbeTimeout } }
        set { lock.withLock { cachedDeviceProbeTimeout = newValue } }
    }

    init(deviceProvider: DeviceProvider, deviceProbeTimeout: Int = MinimuxerConstants.defaultTCPProbeTimeoutMs) {
        self.deviceProvider = deviceProvider
        self.cachedDeviceProbeTimeout = deviceProbeTimeout
    }

    func bindConnectionConfig(_ binding: ConnectionConfigBinding) {
        refreshGeneration &+= 1
        connectionConfigCache = binding
        // ensure started if not started already
        let connectionMode = binding.getConnectionMode()
        verboseLog("""
        [minimuxer] [iface] preferred connection mode set in binding
          • mode: .\(connectionMode) 
          • overrideTunnelPeerIp: \(binding.getOverrideTunnelPeerIp()) 
          • remoteServerIp: \(binding.getRemoteServerIp()) 
        
        """)
    }
    
    func getPreferredConnectionMode() -> DeviceConnectionMode {
        connectionConfigCache?.getConnectionMode() ?? .notConfigured
    }

    private func tcpProbe(_ ip: String?) async -> Bool {
        guard let ip, !ip.isEmpty else {
            debugLog("[minimuxer] [iface] tcpProbe skipped — IP is nil or empty")
            return false
        }
        let probeGateway = gateway
        let generation = refreshGeneration
        let currentProtocol = probeGateway.pairingFileType
        let currentPort = probeGateway.servicePort
        var reachable = NetworkUtils.testTCP(ip: ip, port: currentPort, timeoutMs: deviceProbeTimeout)

        if !reachable, let resolver = connectionConfigCache?.resolveServicePort {
            let current = ServicePort(protocolType: currentProtocol, port: currentPort)
            let resolved = await resolver(current)

            guard refreshGeneration == generation, gateway === probeGateway,
                  getPreferredConnectionMode() == .localVPN, gateway.pairingFileType == currentProtocol,
                  gateway.servicePort == currentPort else { return false }
            if resolved.protocolType == currentProtocol && resolved.port != currentPort && !probeGateway.hasActiveOperation {
                // retry probe after resolving new target port
                let newPortReachable = NetworkUtils.testTCP(ip: ip, port: resolved.port, timeoutMs: deviceProbeTimeout)
                if newPortReachable {
                    gateway.setPort(resolved.port, for: currentProtocol)
                    connectionConfigCache?.didApplyServicePort?(resolved)
                    reachable = true
                }
            }
        }
        debugLog("[minimuxer] [iface] tcpProbe \(ip):\(gateway.servicePort) (protocol: .\(gateway.pairingFileType)) -> \(reachable ? "reachable" : "unreachable")")
        return reachable
    }

    @discardableResult
    func refresh(quietScan: Bool = false) async -> Bool {
        let connectionMode = getPreferredConnectionMode()
        refreshGeneration &+= 1
        let generation = refreshGeneration
        defer {
            if refreshGeneration == generation && getPreferredConnectionMode() == connectionMode {
                lastConnectionMode = connectionMode
            }
        }

        switch connectionMode {
            case .notConfigured:
                let changed = lastConnectionMode != .notConfigured
                gateway.setDeviceEndpointIp(nil)
                remoteServerIp = nil
                isRemoteServerIpReachable = false
                connectionConfigCache?.setRemoteReachable(false)
                return changed
            
            case .localVPN:
                if lastConnectionMode == .remoteServer { gateway.setDeviceEndpointIp(nil) }
                // cache last state in locals
                let lastInterfacesCache = interfacesCache
                let lastVpnIface = vpnIface
                let lastReportedPeer = reportedPeerIp
                let lastDerivedPeer = derivedPeerIp
                let lastDerivedPeerMask = derivedPeerSubnetMask
                let lastOverrideIp = overridePeerIp
                let lastIsDerivedPeerIpReachable = isDerivedPeerIpReachable
                let lastIsOverridePeerIpReachable = isOverridePeerIpReachable
                // set new states
                interfacesCache = NetworkIfaceScanner.scan(quiet: quietScan)
                
                let (resolvedTunnel, candidatePeer, isDerivedReachable) = await resolveLocalVPNTunnel(from: interfacesCache)
                guard refreshGeneration == generation, getPreferredConnectionMode() == connectionMode else { return false }
                vpnIface = resolvedTunnel
                reportedPeerIp = resolvedTunnel?.linkLayerDestinationIP?.v4?.host
                derivedPeerIp = candidatePeer?.ip
                derivedPeerSubnetMask = candidatePeer?.mask
                isDerivedPeerIpReachable = isDerivedReachable

                let rawOverrideIp = connectionConfigCache?.getOverrideTunnelPeerIp()
                overridePeerIp = (rawOverrideIp?.isEmpty ?? true) ? nil : rawOverrideIp
                let overrideReachable = await tcpProbe(overridePeerIp)
                guard refreshGeneration == generation, getPreferredConnectionMode() == connectionMode else { return false }
                isOverridePeerIpReachable = overrideReachable
            
                // Apply the effective local endpoint in the same actor turn.
                let effectiveIp = overridePeerIp != nil
                    ? (isOverridePeerIpReachable ? overridePeerIp : nil)
                    : (isDerivedPeerIpReachable ? derivedPeerIp : nil)
                gateway.setDeviceEndpointIp(vpnIface == nil ? nil : effectiveIp)

                let isOverrideIpUnchanged = lastOverrideIp == overridePeerIp
                let isDerivedIpUnchanged = lastDerivedPeer == derivedPeerIp && lastDerivedPeerMask == derivedPeerSubnetMask
                let isReportedIpUnchanged = lastReportedPeer == reportedPeerIp
                if lastConnectionMode == connectionMode &&
                    lastInterfacesCache == interfacesCache &&
                    isOverrideIpUnchanged && isDerivedIpUnchanged && isReportedIpUnchanged &&
                    lastIsDerivedPeerIpReachable == isDerivedPeerIpReachable &&
                    lastIsOverridePeerIpReachable == isOverridePeerIpReachable
                {
                    debugLog("[minimuxer] [iface] no interface state changes detected, skipping refresh")
                    return false
                }
                
                // continue updating
                debugLog("[minimuxer] [iface] using the first uTun vpn interface info")
                // set states for this mode
                // NOTE: we do not alter user configured remote override peer IP
                connectionConfigCache?.setTunnelIfaceIp(vpnIface?.interfaceAddresses.v4.first?.host)
                connectionConfigCache?.setTunnelIfaceSubnetMask(vpnIface?.interfaceAddresses.v4.first?.mask)
                connectionConfigCache?.setTunnelPeerIp(derivedPeerIp)
                connectionConfigCache?.setTunnelPeerSubnetMask(derivedPeerSubnetMask)
                connectionConfigCache?.setTunnelPeerReachable(isDerivedPeerIpReachable)
                connectionConfigCache?.setOverrideTunnelPeerReachable(isOverridePeerIpReachable)
                // clear auto discovered reachability state
                remoteServerIp = nil
                isRemoteServerIpReachable = false
                connectionConfigCache?.setRemoteReachable(false)
            
                debugLog("""
                [minimuxer] [iface] refresh - rescan routes
                  • mode: .\(connectionMode)
                  • local iface count: \(interfacesCache.count)
                  • probable-vpn host: \(vpnIface?.interfaceAddresses.v4.first?.host ?? "nil")
                  • probable-vpn mask: \(vpnIface?.interfaceAddresses.v4.first?.mask ?? "nil")
                  • probable-vpn destination gateway IP: \(reportedPeerIp ?? "nil")
                  • probable-vpn derived peer IP: \(derivedPeerIp ?? "nil")
                  • probable-vpn derived peer mask: \(derivedPeerSubnetMask ?? "nil")
                  • override peer IP: \(overridePeerIp ?? "nil")
                  • override peer reachable: \(isOverridePeerIpReachable)
                
                """)
                return true

            case .remoteServer:
                let serverIp = configuredRemoteAddress()
                // This is a user-configured address, not the result of a probe.
                gateway.setDeviceEndpointIp(serverIp)
                guard let reachable = await probeRemote(serverIp, generation: generation),
                      refreshGeneration == generation,
                      getPreferredConnectionMode() == connectionMode,
                      configuredRemoteAddress() == serverIp else { return false }
                if self.lastConnectionMode == connectionMode && serverIp == remoteServerIp && reachable == isRemoteServerIpReachable {
                    debugLog("[minimuxer] [iface] no remote server state changes detected, skipping refresh")
                    return false
                }
                remoteServerIp = serverIp
                isRemoteServerIpReachable = reachable
                // set states for this mode
                // NOTE: we do not alter user configured remote server IP
                connectionConfigCache?.setRemoteReachable(reachable)
                // clear auto discovered states but not explicit override!
                connectionConfigCache?.setTunnelIfaceIp(nil)
                connectionConfigCache?.setTunnelIfaceSubnetMask(nil)
                connectionConfigCache?.setTunnelPeerIp(nil)
                connectionConfigCache?.setTunnelPeerSubnetMask(nil)
                connectionConfigCache?.setTunnelPeerReachable(false)
                connectionConfigCache?.setOverrideTunnelPeerReachable(false)
                reportedPeerIp = nil
            
                debugLog("""
                [minimuxer] [iface] refresh
                  • mode: .\(connectionMode)
                  • remote server IP: \(remoteServerIp ?? "nil")
                  • remote server reachable: \(isRemoteServerIpReachable)
                
                """)
                return true
        }
    }

    struct CandidatePeer: Equatable, Sendable {
        let tunnel: TunnelNetInfo
        let ip: String
        let mask: String?
    }

    static func resolveCandidateTunnels(from interfaces: Set<NetInfo>) -> [TunnelNetInfo] {
        interfaces
            .compactMap { $0 as? TunnelNetInfo }
            .filter { 
                $0.tunnelType == .utun && 
                !$0.interfaceAddresses.v4.isEmpty && $0.interfaceAddresses.v6.isEmpty 
            }
            .sorted { $0.name < $1.name }
    }

    static func resolveCandidatePeers(from interfaces: Set<NetInfo>) -> [CandidatePeer] {
        resolveCandidateTunnels(from: interfaces).flatMap { resolveCandidatePeers(for: $0) }
    }

    private func resolveLocalVPNTunnel(from interfaces: Set<NetInfo>) async -> (tunnel: TunnelNetInfo?, candidatePeer: CandidatePeer?, isReachable: Bool) {
        // pick all candidate peer ips
        let candidates = Self.resolveCandidatePeers(from: interfaces)
        guard !candidates.isEmpty else { return (nil, nil, false) }

        // parallelized tcp service port probing on all candidate ips
        let resolved = await withTaskGroup(of: CandidatePeer?.self, returning: CandidatePeer?.self) { group in
            for candidate in candidates {
                group.addTask { await self.tcpProbe(candidate.ip) ? candidate : nil }
            }
            for await case let candidate? in group {
                group.cancelAll()
                return candidate
            }
            return nil
        }

        if let resolved {
            return (resolved.tunnel, resolved, true)
        }

        return (nil, nil, false)
    }

    private static func isValidCandidatePeer(_ ip: String, for tunnel: TunnelNetInfo) -> Bool {
        guard !ip.isEmpty,
               ip != "0.0.0.0",             // reject catch all  addr (not unicast connectable)
               ip != "default",             // reject default    addr (not unicast connectable)
               ip != "255.255.255.255",     // reject broadcast  addr (not unicast connectable)
              !ip.hasPrefix("127."),        // reject localhost  addr (not preferred coz ourself)
              !ip.hasPrefix("224."),        // reject multicast  addr (not unicast connectable)
              !ip.hasPrefix("239.") else    // private multicast addr (not unicast connectable)
        {
            return false
        }
        // Reject self-addresses
        let isSelf = tunnel.interfaceAddresses.v4.contains { $0.host == ip }
        return !isSelf
    }

    private static func resolveCandidatePeers(for tunnel: TunnelNetInfo) -> [CandidatePeer] {
        var candidates: [CandidatePeer] = []
        var seen = Set<String>()

        func addCandidate(_ ip: String?, mask: String?) {
            guard let ip = ip, isValidCandidatePeer(ip, for: tunnel), !seen.contains(ip) else { return }
            seen.insert(ip)
            let candidate = CandidatePeer(tunnel: tunnel, ip: ip, mask: mask)
            candidates.append(candidate)
        }

        // Priority 1: Destination Gateway from route table
        for route in tunnel.destinationRoutes {
            addCandidate(route.gatewayIPv4, mask: "255.255.255.255")
        }
        // Priority 2: Target Destination IP from route table (preserves route destination subnet mask)
        for route in tunnel.destinationRoutes {
            addCandidate(route.destinationIPv4, mask: route.destinationIPv4Mask)
        }
        // Priority 3: Point-to-point link layer destination
        addCandidate(tunnel.linkLayerDestinationIP?.v4?.host, mask: "255.255.255.255")

        return candidates
    }
}
