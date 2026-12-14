//
//  BaseDeviceGateway.swift
//  Minimuxer
//
//  Created by Magesh K on 05/09/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation
import MinimuxerCommon

enum AbstractClassError: Error, Sendable {
    case abstractInitializerInvoked
    case abstractMethodInvoked
}

open class BaseDeviceGateway: @unchecked Sendable {
    public package(set) var pairingFileType: PairingProtocol = .unknown
    public package(set) var pairingDataDict: [String: any Sendable]? = nil

    public package(set) var pairingFileData: Data? = nil {
        didSet {
            guard let pairingFileData else {
                self.pairingDataDict = nil
                return
            }
            self.pairingDataDict = try? PropertyListSerialization.propertyList(
                from: pairingFileData,
                options: [],
                format: nil
            ) as? [String: any Sendable]
        }
    }

    public package(set) var isInitialized: Bool = false
    private let configurationLock = NSLock()
    private var desiredConfiguration = GatewayConnectionConfiguration()
    private var appliedConfiguration = GatewayConnectionConfiguration()
    private var pendingOperations = 0
    private var quarantined = false
    private var admissionEpoch: UInt64 = 0
    private var sessionRevision: UInt64 = 0
    private let nativeQueue = DispatchQueue(label: "minimuxer.gateway.native")

    public var deviceEndpointIp: String? {
        configurationLock.withLock { desiredConfiguration.endpoint }
    }

    public var deviceSessionRevision: UInt64 {
        configurationLock.withLock { sessionRevision }
    }

    public var hasActiveOperation: Bool {
        configurationLock.withLock { pendingOperations > 0 }
    }

    // Only read these from a native-operation closure.
    package var operationEndpointIp: String? { appliedConfiguration.endpoint }
    package func operationPort(for proto: PairingProtocol) -> UInt16 { appliedConfiguration.port(for: proto) }

    /// The deadline is a caller-side bound, not cancellation of C/Rust work.
    /// On expiry, reject other work until the original call has returned and
    /// invalidate its native handles only on the owning queue.
    package func withGatewayOperation<T: Sendable>(
        timeout: TimeInterval? = nil,
        _ action: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        let (revision, epoch, session) = try configurationLock.withLock {
            guard !quarantined else {
                throw DeviceGatewayError(.serviceError, reason: "A previous device operation timed out and is still running. Wait for it to finish or restart the app; do not repeat installation.")
            }
            pendingOperations += 1
            return (desiredConfiguration.revision, admissionEpoch, sessionRevision)
        }
        return try await withCheckedThrowingContinuation { continuation in
            let ticket = NativeOperationCompletion<T>(continuation)
            if let timeout {
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) { [weak self] in
                    ticket.expire(
                        beforeStart: DeviceGatewayError(.serviceError, reason: "Device operation timed out before it started."),
                        whileRunning: DeviceGatewayError(.serviceError, reason: "Device operation timed out; its outcome is unknown. Do not retry until the device state has been checked.")
                    ) {
                        guard let self else { return }
                        self.configurationLock.withLock {
                            self.quarantined = true
                            self.admissionEpoch &+= 1
                        }
                    }
                }
            }
            nativeQueue.async {
                guard ticket.begin() else {
                    self.configurationLock.withLock { self.pendingOperations -= 1 }
                    return
                }
                let result = Result<T, Error> {
                    let snapshot = try self.configurationLock.withLock {
                        guard !self.quarantined, self.admissionEpoch == epoch else {
                            throw DeviceGatewayError(.serviceError, reason: "Queued operation discarded after a previous operation timed out.")
                        }
                        guard self.desiredConfiguration.revision == revision, self.sessionRevision == session else {
                            throw DeviceGatewayError(.serviceError, reason: "Device endpoint changed while the operation was queued; start a new operation.")
                        }
                        return self.desiredConfiguration
                    }
                    if self.appliedConfiguration != snapshot {
                        self.invalidateConnection()
                        self.appliedConfiguration = snapshot
                    }
                    return try action()
                }
                ticket.finish(result) { expiredWhileRunning in
                    if expiredWhileRunning {
                        // Only the native queue may free the handles after a call.
                        self.invalidateConnection()
                    }
                    self.configurationLock.withLock {
                        self.pendingOperations -= 1
                        if expiredWhileRunning { self.quarantined = false }
                    }
                }
            }
        }
    }

    public init() throws {
        if Self.self === BaseDeviceGateway.self {
            throw AbstractClassError.abstractInitializerInvoked
        }
    }

    public func setPairingFileData(_ data: Data?) {
        if pairingFileData != data {
            configurationLock.withLock { sessionRevision &+= 1 }
        }
        self.pairingFileData = data
    }

    public func setPairingFileType(_ type: PairingProtocol) {
        if pairingFileType != type {
            configurationLock.withLock { sessionRevision &+= 1 }
        }
        self.pairingFileType = type
    }

    public func setInitialized(_ initialized: Bool) {
        self.isInitialized = initialized
    }

    public func getPort(for protocolType: PairingProtocol) -> UInt16 {
        configurationLock.withLock { desiredConfiguration.port(for: protocolType) }
    }

    private var logTag: String {
        String(describing: type(of: self))
    }

    public func setPort(_ port: UInt16, for protocolType: PairingProtocol) {
        configurationLock.withLock {
            desiredConfiguration.setPort(port, for: protocolType)
        }
    }

    public func setDeviceEndpointIp(_ ip: String?) {
        configurationLock.withLock {
            if desiredConfiguration.endpoint != ip { sessionRevision &+= 1 }
            desiredConfiguration.setEndpoint(ip)
        }
    }

    public func setDiscoveredPortIfIdle(_ port: UInt16, for protocolType: PairingProtocol, expectedPort: UInt16, expectedEndpoint: String) -> Bool {
        configurationLock.withLock {
            guard pendingOperations == 0,
                  desiredConfiguration.endpoint == expectedEndpoint,
                  desiredConfiguration.port(for: protocolType) == expectedPort else { return false }
            desiredConfiguration.setPort(port, for: protocolType)
            return true
        }
    }

    open func setLogging(_ enabled: Bool) {
        DeviceGatewayLogging.setLogging(enabled)
        debugLog("[\(logTag)] setLogging(\(enabled)) called")
    }

    open func invalidateConnection() {
        // Subclasses override to invalidate cached handles/tunnels
    }

    open func cleanup() {
        setInitialized(false)
        setPairingFileData(nil)
        setPairingFileType(.unknown)
        invalidateConnection()
    }

    open func stop() async throws {
        cleanup()
    }
}


public struct RSPStopReply: Codable, Sendable {
    public let rawPacket: String
    public let signal: UInt8?
    public let threadId: String?
    public let registers: [String: String]
    public let metadata: [String: String]

    public init?(rawPacket: String) {
        guard rawPacket.hasPrefix("T") else { return nil }
        self.rawPacket = rawPacket

        let hexSig = rawPacket.dropFirst().prefix(2)
        self.signal = UInt8(hexSig, radix: 16)

        var parsedThreadId: String?
        var parsedRegs: [String: String] = [:]
        var parsedMeta: [String: String] = [:]

        let body = rawPacket.dropFirst(1 + hexSig.count)
        let pairs = body.split(separator: ";")
        for pair in pairs {
            let parts = pair.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let key = String(parts[0])
            let val = String(parts[1])

            if key == "thread" {
                parsedThreadId = val
            } else if key.allSatisfy({ $0.isHexDigit }) || ["pc", "sp", "fp", "lr", "cpsr"].contains(key) {
                parsedRegs[key] = val
            } else {
                parsedMeta[key] = val
            }
        }

        self.threadId = parsedThreadId
        self.registers = parsedRegs
        self.metadata = parsedMeta
    }

    public var jsonPrettyPrinted: String? {
        guard let data = try? JSONEncoder().encode(self),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let prettyData = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) else {
            return nil
        }
        return String(data: prettyData, encoding: .utf8)
    }
}

public struct RSPProcessInfo: Sendable, Equatable, Hashable {
    public let pid: UInt32
    public let name: String
    public let executable: String

    public init?(rawResponse: String) {
        guard !rawResponse.isEmpty, !rawResponse.hasPrefix("E") else { return nil }

        var parsedPid: UInt32?
        var parsedName = ""
        var parsedExecutable = ""

        let pairs = rawResponse.split(separator: ";")
        for pair in pairs {
            let parts = pair.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let key = parts[0].trimmingCharacters(in: .whitespaces)
            let val = String(parts[1]).trimmingCharacters(in: .whitespaces)

            switch key {
            case "pid":
                parsedPid = UInt32(val, radix: 16) ?? UInt32(val)
            case "name":
                parsedName = BaseDeviceGateway.decodeHexASCII(val) ?? val
            case "executable":
                parsedExecutable = BaseDeviceGateway.decodeHexASCII(val) ?? val
            default:
                break
            }
        }

        guard let pid = parsedPid else { return nil }
        self.pid = pid
        self.name = parsedName
        self.executable = parsedExecutable
    }

    public func matches(term: String) -> Bool {
        name.localizedCaseInsensitiveContains(term) ||
        (!executable.isEmpty && executable.localizedCaseInsensitiveContains(term))
    }
}

extension BaseDeviceGateway { 

    public static func stringToHex(_ str: String) -> String {
        str.utf8.map { String(format: "%02x", $0) }.joined()
    }

    public static func decodeHexASCII(_ hex: String) -> String? {
        let utf8 = hex.utf8
        guard utf8.count % 2 == 0 else { return nil }
        var data = Data(capacity: utf8.count / 2)
        var byte: UInt8 = 0

        for (index, char) in utf8.enumerated() {
            let val: UInt8
            switch char {
            case 48...57:  val = char - 48       // '0'...'9'
            case 65...70:  val = char - 65 + 10  // 'A'...'F'
            case 97...102: val = char - 97 + 10  // 'a'...'f'
            default: return nil
            }

            if index.isMultiple(of: 2) {
                byte = val << 4
            } else {
                data.append(byte | val)
            }
        }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .ascii)
    }

    open func findProcessPID(
        appId: String,
        bundlePath: String? = nil,
        executableName: String? = nil,
        sendCommand: (String, [String]) throws -> String?
    ) throws -> UInt32? {
        debugLog("[\(logTag)] findProcessPID() searching for appId: \(appId), bundlePath: \(bundlePath ?? "nil"), executableName: \(executableName ?? "nil")")

        var targetTerms: [String] = []

        if let executableName, !executableName.isEmpty {
            targetTerms.append(executableName)
        }

        if let bundlePath, !bundlePath.isEmpty {
            let lastComponent = URL(fileURLWithPath: bundlePath).deletingPathExtension().lastPathComponent
            if !lastComponent.isEmpty && lastComponent != "App" && !targetTerms.contains(lastComponent) {
                targetTerms.append(lastComponent)
            }
        }

        let components = appId.split(whereSeparator: { $0 == "." || $0 == "-" || $0 == "_" })
        for comp in components {
            let str = String(comp)
            if ["com", "org", "net", "io", "app", "ios"].contains(str.lowercased()) { continue }
            if str.count == 10 && str.allSatisfy({ $0.isLetter || $0.isNumber }) && str.uppercased() == str {
                continue
            }
            let stripped = str.trimmingCharacters(in: .decimalDigits)
            if !stripped.isEmpty && stripped != str && !targetTerms.contains(stripped) {
                targetTerms.append(stripped)
            }
            if !targetTerms.contains(str) {
                targetTerms.append(str)
            }
        }

        let dotComponents = appId.split(separator: ".")
        if dotComponents.count > 1 {
            let withoutSuffix = dotComponents.dropLast().joined(separator: ".")
            if !withoutSuffix.isEmpty && !targetTerms.contains(withoutSuffix) {
                targetTerms.append(withoutSuffix)
            }
        }

        if !targetTerms.contains(appId) {
            targetTerms.append(appId)
        }

        verboseLog("[\(logTag)] findProcessPID() target search terms: \(targetTerms)")

        // Direct attach via RSP vAttachName
        for term in targetTerms {
            let hex = Self.stringToHex(term)
            let attachCmd = "vAttachName;\(hex)"
            debugLog("[\(logTag)] findProcessPID() trying direct attach: '\(attachCmd)' for term '\(term)'")

            guard let attachResp = try? sendCommand(attachCmd, []),
                  !attachResp.isEmpty,
                  !attachResp.hasPrefix("E")
            else {
                continue
            }

            debugLog("[\(logTag)] findProcessPID() direct attach succeeded: '\(attachResp)'")
            if let stopReply = RSPStopReply(rawPacket: attachResp), let json = stopReply.jsonPrettyPrinted {
                debugLog("[\(logTag)] direct attach stop reply JSON:\n\(json)")
            }
            _ = try? sendCommand("D", [])
            return 0
        }

        debugLog("[\(logTag)] findProcessPID() no running process found for \(appId)")
        return nil
    }
}
