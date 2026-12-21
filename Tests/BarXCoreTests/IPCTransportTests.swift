import Darwin
import Foundation
import Testing
@testable import BarXCore

private func makeShortSocketPath() -> String {
    // Keep well under macOS 104-byte sun_path limit.
    "/tmp/bx-\(UInt32.random(in: 100000...999999)).sock"
}

struct IPCTransportTests {
    @Test func roundTripsRequestsAndRespectsSocketPermissions() throws {
        let socketPath = makeShortSocketPath()
        defer { _ = unlink(socketPath) }

        let server = LocalIPCServer(socketPath: socketPath) { request in
            switch request.command {
            case .ping:
                return .success(id: request.id, result: .pong(version: "0.2.0"))
            case .schema:
                return .success(id: request.id, result: .schema(IPCProtocol.makeSchema(defaultSocketPath: socketPath)))
            case let .setVisibility(targets, tier):
                return .success(id: request.id, result: .updated(targets: targets, tier: tier))
            default:
                return .failure(id: request.id, code: "unsupported", message: "unsupported in test")
            }
        }
        try server.start()
        defer { server.stop() }

        let attrs = try FileManager.default.attributesOfItem(atPath: socketPath)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(perms == 0o600)

        let client = LocalIPCClient(socketPath: socketPath)
        let pong = try client.send(IPCRequest(id: "1", command: .ping))
        #expect(pong.ok)
        #expect(pong.id == "1")
        #expect(pong.schemaVersion == IPCProtocol.ipcSchemaVersion)
        #expect(pong.result == .pong(version: "0.2.0"))

        let updated = try client.send(IPCRequest(id: "2", command: .setVisibility(targets: ["com.example.a"], tier: .hidden)))
        #expect(updated.ok)
        #expect(updated.result == .updated(targets: ["com.example.a"], tier: .hidden))

        let schemaResp = try client.send(IPCRequest(id: "3", command: .schema))
        #expect(schemaResp.ok)
        if case let .schema(payload) = schemaResp.result {
            #expect(payload.schemaVersion == IPCProtocol.ipcSchemaVersion)
            #expect(payload.commands.contains { $0.op == "indicator" })
        } else {
            Issue.record("Expected schema result")
        }
    }

    @Test func refusesToHijackLiveServer() throws {
        let socketPath = makeShortSocketPath()
        defer { _ = unlink(socketPath) }

        let first = LocalIPCServer(socketPath: socketPath) { req in
            .success(id: req.id, result: .pong(version: "first"))
        }
        try first.start()
        defer { first.stop() }

        let second = LocalIPCServer(socketPath: socketPath) { req in
            .success(id: req.id, result: .pong(version: "second"))
        }
        do {
            try second.start()
            second.stop()
            Issue.record("Expected serverAlreadyRunning error")
        } catch IPCTransportError.serverAlreadyRunning {
            // Expected.
        }

        let client = LocalIPCClient(socketPath: socketPath)
        let resp = try client.send(IPCRequest(command: .ping))
        #expect(resp.result == .pong(version: "first"))
    }

    @Test func replacesStaleSocketFile() throws {
        let socketPath = makeShortSocketPath()
        defer { _ = unlink(socketPath) }

        // Create and bind a socket without listening/cleaning up to simulate a crashed server.
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(fd >= 0)
        var (addr, len) = try IPCTransport.makeSockAddr(path: socketPath)
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, len) }
        }
        #expect(rc == 0)
        close(fd)

        let server = LocalIPCServer(socketPath: socketPath) { req in
            .success(id: req.id, result: .pong(version: "recovered"))
        }
        try server.start()
        defer { server.stop() }

        let resp = try LocalIPCClient(socketPath: socketPath).send(IPCRequest(command: .ping))
        #expect(resp.result == .pong(version: "recovered"))
    }

    @Test func rejectsOversizedPath() {
        let tooLong = "/tmp/" + String(repeating: "a", count: 120) + ".sock"
        let server = LocalIPCServer(socketPath: tooLong) { req in
            .success(id: req.id, result: .pong(version: "nope"))
        }
        do {
            try server.start()
            server.stop()
            Issue.record("Expected pathTooLong")
        } catch IPCTransportError.pathTooLong {
            // Expected.
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test func rejectsOversizedRequestPayload() throws {
        let socketPath = makeShortSocketPath()
        defer { _ = unlink(socketPath) }

        let server = LocalIPCServer(socketPath: socketPath) { req in
            .success(id: req.id, result: .pong(version: "ok"))
        }
        try server.start()
        defer { server.stop() }

        let fd = try IPCTransport.connectSocket(path: socketPath, timeoutSeconds: 2)
        defer { close(fd) }

        var huge = Data(repeating: 0x61, count: IPCTransport.maxRequestBytes + 128)
        huge.append(0x0A)
        try? IPCTransport.writeAll(fd: fd, data: huge)
        let reply = try IPCTransport.readLine(fd: fd, maxBytes: IPCTransport.maxResponseBytes)
        let decoded = try JSONDecoder().decode(IPCResponse.self, from: reply)
        #expect(!decoded.ok)
        #expect(decoded.error?.code == "payload_too_large")
    }

    @Test func serverStopUnlinksOwnedSocket() throws {
        let socketPath = makeShortSocketPath()
        let server = LocalIPCServer(socketPath: socketPath) { req in
            .success(id: req.id, result: .pong(version: "ok"))
        }
        try server.start()
        #expect(FileManager.default.fileExists(atPath: socketPath))
        server.stop()
        #expect(!FileManager.default.fileExists(atPath: socketPath))
    }

    @Test func preservesPermissionsOfExistingCustomParentDirectory() throws {
        let customDir = "/tmp/bx-dir-\(UInt32.random(in: 100000...999999))"
        try FileManager.default.createDirectory(atPath: customDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: customDir) }
        #expect(chmod(customDir, 0o755) == 0)

        let socketPath = "\(customDir)/barx.sock"
        let server = LocalIPCServer(socketPath: socketPath) { req in
            .success(id: req.id, result: .pong(version: "ok"))
        }
        try server.start()
        defer { server.stop() }

        let attrs = try FileManager.default.attributesOfItem(atPath: customDir)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(perms == 0o755)
    }

    @Test func stopInsideRequestHandlerStillDeliversFinalReply() throws {
        let socketPath = makeShortSocketPath()
        defer { _ = unlink(socketPath) }

        final class Box: @unchecked Sendable {
            var server: LocalIPCServer?
        }
        let box = Box()
        let server = LocalIPCServer(socketPath: socketPath) { req in
            box.server?.stop()
            box.server = nil
            return .success(id: req.id, result: .config(BarXConfig(ipcEnabled: false)))
        }
        box.server = server
        try server.start()

        let client = LocalIPCClient(socketPath: socketPath)
        let response = try client.send(IPCRequest(id: "disable-ipc", command: .setConfig(key: "ipcEnabled", value: "false")))
        #expect(response.ok)
        #expect(response.id == "disable-ipc")
        #expect(response.result == .config(BarXConfig(ipcEnabled: false)))
        #expect(!FileManager.default.fileExists(atPath: socketPath))
    }

    @Test func stopRevokesAlreadyConnectedClient() throws {
        let socketPath = makeShortSocketPath()
        defer { _ = unlink(socketPath) }

        let server = LocalIPCServer(socketPath: socketPath) { req in
            .success(id: req.id, result: .pong(version: "should-not-run"))
        }
        try server.start()

        let fd = try IPCTransport.connectSocket(path: socketPath, timeoutSeconds: 2)
        defer { close(fd) }

        server.stop()
        let payload = try JSONEncoder().encode(IPCRequest(id: "revoked", command: .ping)) + Data([0x0A])
        try? IPCTransport.writeAll(fd: fd, data: payload)
        let reply = (try? IPCTransport.readLine(fd: fd, maxBytes: IPCTransport.maxResponseBytes)) ?? Data()
        if !reply.isEmpty {
            let decoded = try JSONDecoder().decode(IPCResponse.self, from: reply)
            #expect(!decoded.ok)
            #expect(decoded.error?.code == "ipc_disabled")
        }
    }

    @Test func statusPayloadDecodesLegacyAndUnknownBackendLeniently() throws {
        let legacyJSON = Data("""
        {
          "version": "0.2.0",
          "isExpanded": false,
          "includeAlwaysHidden": false,
          "allowListAvailable": true,
          "assertionActive": false,
          "clockZoneActive": false,
          "hideProtectionIndicator": false,
          "visibleCount": 1,
          "hiddenCount": 2,
          "alwaysHiddenCount": 0,
          "socketPath": "/tmp/x.sock",
          "hidingBackend": "future-backend"
        }
        """.utf8)
        let decoded = try JSONDecoder().decode(IPCStatusPayload.self, from: legacyJSON)
        #expect(decoded.isTrusted == true)
        #expect(decoded.needsMenuBarAccess == false)
        #expect(decoded.hidingBackend == .assessmentMode)
    }

    @Test func indicatorPayloadDecodesLegacyAndExtendedFields() throws {
        let legacyJSON = Data("""
        {
          "available": true,
          "hideEnabled": false,
          "activeClients": []
        }
        """.utf8)
        let legacy = try JSONDecoder().decode(IPCIndicatorPayload.self, from: legacyJSON)
        #expect(legacy.available == true)
        #expect(legacy.hideEnabled == false)
        #expect(legacy.liveActivityHidden == nil)
        #expect(legacy.fallbackIconLockedByOS == nil)

        let extendedJSON = Data("""
        {
          "available": true,
          "hideEnabled": true,
          "activeClients": [],
          "message": "macOS 27.4+ enforces fallback icon",
          "liveActivityHidden": true,
          "fallbackIconLockedByOS": true
        }
        """.utf8)
        let extended = try JSONDecoder().decode(IPCIndicatorPayload.self, from: extendedJSON)
        #expect(extended.liveActivityHidden == true)
        #expect(extended.fallbackIconLockedByOS == true)
        #expect(extended.message == "macOS 27.4+ enforces fallback icon")
    }

    @Test func schemaConfigKeysMatchConfigKeyRegistry() {
        let schemaKeys = IPCProtocol.makeSchema().configKeys.map(\.key)
        let registryKeys = BarXConfigKey.allCases.map(\.rawValue)
        #expect(schemaKeys == registryKeys)
        #expect(Set(schemaKeys).count == schemaKeys.count)
    }

    @Test func barXVersionFormatsBuildMetadata() {
        #expect(BarXVersion.displayString(version: "0.2.0", commit: nil, buildDate: nil) == "0.2.0")
        #expect(BarXVersion.displayString(version: "0.2.0", commit: "6fd0faa", buildDate: nil) == "0.2.0 (6fd0faa)")
        #expect(BarXVersion.displayString(version: "0.2.0", commit: "6fd0faa-dirty", buildDate: "2026-12-21 15:50Z") == "0.2.0 (6fd0faa-dirty, 2026-12-21 15:50Z)")
        #expect(BarXVersion.bundleDisplayVersion(infoDictionary: [
            "CFBundleShortVersionString": "0.2.0",
            "BarXGitCommit": "abc1234",
            "BarXBuildDate": "2026-12-21 15:50Z",
        ]) == "0.2.0 (abc1234, 2026-12-21 15:50Z)")
        #expect(BarXVersion.bundleDisplayVersion(infoDictionary: nil) == BarXVersion.current)
    }
}
