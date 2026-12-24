import CoreGraphics
import Darwin
import Foundation
import Testing
@testable import BarXCore

private struct SeededRNG {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func nextUInt64() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }

    mutating func nextInt(upperBound: Int) -> Int {
        Int(nextUInt64() % UInt64(upperBound))
    }

    mutating func nextBytes(count: Int) -> Data {
        var bytes = [UInt8]()
        bytes.reserveCapacity(count)
        for _ in 0..<count {
            bytes.append(UInt8(truncatingIfNeeded: nextUInt64()))
        }
        return Data(bytes)
    }
}

private func makeUniqueShortSocketPath(prefix: String = "bxf") -> String {
    "/tmp/\(prefix)-\(getpid())-\(UUID().uuidString.prefix(10)).sock"
}

private func countOpenFDs(limit: Int32 = 1024) -> Int {
    var count = 0
    for fd in 0..<limit where fcntl(fd, F_GETFD) != -1 {
        count += 1
    }
    return count
}

private func waitForCondition(timeoutSeconds: Double = 2.0, _ predicate: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeoutSeconds)
    while Date() < deadline {
        if predicate() {
            return true
        }
        usleep(1_000)
    }
    return predicate()
}

/// Multiplexes non-blocking send and receive on one socket so oversized writes never deadlock.
private func exchangeNonBlocking(fd: Int32, payload: Data, timeoutMs: Int32 = 3000) -> Data {
    let origFlags = fcntl(fd, F_GETFL)
    if origFlags >= 0 {
        _ = fcntl(fd, F_SETFL, origFlags | O_NONBLOCK)
    }
    defer {
        if origFlags >= 0 {
            _ = fcntl(fd, F_SETFL, origFlags)
        }
    }

    var reply = Data()
    var sent = 0
    var writeDone = false
    let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
    var buf = [UInt8](repeating: 0, count: 4096)

    payload.withUnsafeBytes { rawBuf in
        guard let base = rawBuf.baseAddress else { return }
        while Date() < deadline {
            var pfd = pollfd(
                fd: fd,
                events: Int16(POLLIN) | ((!writeDone && sent < rawBuf.count) ? Int16(POLLOUT) : 0),
                revents: 0
            )
            let remaining = max(1, Int32(deadline.timeIntervalSinceNow * 1000.0))
            let ready = Darwin.poll(&pfd, 1, remaining)
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }
            if ready == 0 { break }

            if (pfd.revents & Int16(POLLIN | POLLHUP)) != 0 {
                let n = Darwin.recv(fd, &buf, buf.count, 0)
                if n > 0 {
                    if let nl = buf[0..<n].firstIndex(of: 0x0A) {
                        reply.append(contentsOf: buf[0..<nl])
                        return
                    }
                    reply.append(contentsOf: buf[0..<n])
                } else if n == 0 {
                    return
                } else if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR {
                    return
                }
            }

            if !writeDone && sent < rawBuf.count && (pfd.revents & Int16(POLLOUT)) != 0 {
                let n = Darwin.send(fd, base.advanced(by: sent), min(4096, rawBuf.count - sent), 0)
                if n > 0 {
                    sent += n
                } else if n < 0 {
                    if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR {
                        continue
                    }
                    writeDone = true
                } else {
                    writeDone = true
                }
            } else if (pfd.revents & Int16(POLLERR)) != 0 {
                writeDone = true
            }
        }
    }
    return reply
}

/// Constructs a valid 142-byte binary plist whose array objects form a DAG with 2^levels paths.
private func makeBinaryPlistDAGBomb(levels: Int = 25) -> Data {
    precondition(levels >= 1 && levels <= 60)
    var out = Data("bplist00".utf8)
    var offsets: [UInt8] = []
    offsets.reserveCapacity(levels + 1)

    for i in 0..<levels {
        offsets.append(UInt8(out.count))
        out.append(contentsOf: [0xA2, UInt8(i + 1), UInt8(i + 1)])
    }
    offsets.append(UInt8(out.count))
    out.append(0xA0) // empty leaf array

    let offsetTableOffset = UInt64(out.count)
    out.append(contentsOf: offsets)

    // 32-byte trailer: 6 unused bytes, offsetIntSize=1, objectRefSize=1, numObjects, topObject=0, offsetTableOffset
    out.append(contentsOf: [0, 0, 0, 0, 0, 0, 1, 1])
    var numObjectsBE = UInt64(levels + 1).bigEndian
    var topObjectBE = UInt64(0).bigEndian
    var tableOffsetBE = offsetTableOffset.bigEndian
    withUnsafeBytes(of: &numObjectsBE) { out.append(contentsOf: $0) }
    withUnsafeBytes(of: &topObjectBE) { out.append(contentsOf: $0) }
    withUnsafeBytes(of: &tableOffsetBE) { out.append(contentsOf: $0) }
    return out
}

struct ControlCenterAllowlistFuzzTests {
    @Test func walkEnforcesRecursionDepthAndNodeBudget() throws {
        // 120-level nested dict with a client past the depth limit and one near the top.
        var nestedDict: [String: Any] = ["bundle:com.example.TooDeep": ["displayName": "Too Deep"]]
        for i in 0..<120 {
            nestedDict = ["level\(i)": nestedDict]
        }
        nestedDict["bundle:com.example.Shallow"] = ["displayName": "Shallow"]
        let deepDictData = try PropertyListSerialization.data(fromPropertyList: nestedDict, format: .binary, options: 0)
        let dictClients = ControlCenterAllowlist.extractProtectionClients(fromDisplayInUseStateData: deepDictData)
        #expect(dictClients.map(\.id) == ["com.example.Shallow"])

        // 120-level nested array.
        var nestedArray: [Any] = [["identityKey": "bundle:com.example.DeepArray"]]
        for _ in 0..<120 {
            nestedArray = [nestedArray]
        }
        let deepArrayData = try PropertyListSerialization.data(fromPropertyList: nestedArray, format: .binary, options: 0)
        let arrayClients = ControlCenterAllowlist.extractProtectionClients(fromDisplayInUseStateData: deepArrayData)
        #expect(arrayClients.isEmpty)

        // Binary plist DAG bomb (2^25 paths in 142 bytes) must terminate promptly via node budget.
        let dagBomb = makeBinaryPlistDAGBomb(levels: 25)
        let start = Date()
        let dagClients = ControlCenterAllowlist.extractProtectionClients(fromDisplayInUseStateData: dagBomb)
        #expect(dagClients.isEmpty)
        #expect(Date().timeIntervalSince(start) < 0.5)
    }

    @Test func rejectsWrongTypeBooleansAndMalformedTrackedPlists() throws {
        let intZero = try PropertyListSerialization.data(
            fromPropertyList: [["bundle": ["_0": "com.a"]], ["isAllowed": 0]],
            format: .binary,
            options: 0
        )
        let intOne = try PropertyListSerialization.data(
            fromPropertyList: [["bundle": ["_0": "com.a"]], ["isAllowed": 1]],
            format: .binary,
            options: 0
        )
        let floatOne = try PropertyListSerialization.data(
            fromPropertyList: [["bundle": ["_0": "com.a"]], ["isAllowed": 1.0]],
            format: .binary,
            options: 0
        )
        let dictRoot = try PropertyListSerialization.data(
            fromPropertyList: ["not": "an array"],
            format: .binary,
            options: 0
        )
        let truncatedHeader = Data("bplist00\u{00}\u{01}".utf8)

        for bad in [Data(), intZero, intOne, floatOne, dictRoot, truncatedHeader] {
            #expect(ControlCenterAllowlist.disallowedBundleIDs(fromTrackedData: bad) == nil)
            #expect(ControlCenterAllowlist.isBundleAllowed(fromTrackedData: bad, bundleID: "com.a") == nil)
            #expect(ControlCenterAllowlist.updatingTrackedData(bad, bundleID: "com.a", isAllowed: false) == nil)
            #expect(ControlCenterAllowlist.removingTrackedEntries(bad, bundleIDs: ["com.a"]) == nil)
        }
    }

    @Test func handlesHugeTrackedPlistAndNonASCIIWeirdKeys() throws {
        var flat: [Any] = []
        flat.reserveCapacity(2004)
        // Non-bundle entry that macOS may store alongside bundle entries must be preserved.
        flat.append(["systemSlot": 7])
        flat.append(["custom": "keep"])
        for i in 0..<1000 {
            let id = i % 3 == 0 ? "com.example.日本語.\(i)" : (i % 3 == 1 ? "com.emoji.🚀.\(i)" : "com.weird/key space.\(i)")
            flat.append(["bundle": ["_0": id]])
            flat.append(["isAllowed": i % 2 == 0])
        }
        let data = try PropertyListSerialization.data(fromPropertyList: flat, format: .binary, options: 0)
        let disallowed = try #require(ControlCenterAllowlist.disallowedBundleIDs(fromTrackedData: data))
        #expect(disallowed.count == 500)

        var batchUpdates: [String: Bool] = [:]
        for i in 0..<100 {
            batchUpdates["com.new.batch.\(i)"] = (i % 2 == 0)
        }
        batchUpdates["com.example.日本語.0"] = false
        let updated = try #require(ControlCenterAllowlist.updatingTrackedData(data, updates: batchUpdates))
        #expect(ControlCenterAllowlist.isBundleAllowed(fromTrackedData: updated, bundleID: "com.example.日本語.0") == false)
        #expect(ControlCenterAllowlist.isBundleAllowed(fromTrackedData: updated, bundleID: "com.new.batch.0") == true)
        #expect(ControlCenterAllowlist.isBundleAllowed(fromTrackedData: updated, bundleID: "com.new.batch.1") == false)
    }

    @Test func displayInUseStateEdgeCasesAndRandomByteFuzz() throws {
        // Mixed-type clients array with empty/prefix-only IDs and usage targets that must stay excluded.
        let trickyState: [String: Any] = [
            "clients": [
                "not-a-dict",
                42,
                ["client": ["identityKey": "bundle:"]],
                ["client": ["identityKey": "path:   "]],
                ["client": ["identityKey": "  bundle:com.example.Trimmed  "]],
                ["client": ["identityKey": 999, "clientID": "bundle:com.example.FallbackID"]],
                ["client": ["identityKey": "bundle:*allApps"]],
                ["client": ["identityKey": "path:/"]],
            ],
            "usage": [
                "stray",
                [
                    "source": ["identityKey": "bundle:com.example.日本語App", "displayName": "日本語 🚀"],
                    "target": ["identityKey": "bundle:com.apple.ShouldNeverAppear"],
                ],
            ],
        ]
        let trickyData = try PropertyListSerialization.data(fromPropertyList: trickyState, format: .binary, options: 0)
        let extracted = ControlCenterAllowlist.extractProtectionClients(fromDisplayInUseStateData: trickyData)
        let ids = Set(extracted.map(\.id))
        #expect(ids == ["com.example.Trimmed", "com.example.FallbackID", "/", "com.example.日本語App"])

        // Random byte fuzzing must never crash any parser.
        var rng = SeededRNG(seed: 0xC0C0_A110)
        for _ in 0..<100 {
            let len = rng.nextInt(upperBound: 256)
            let blob = rng.nextBytes(count: len)
            _ = ControlCenterAllowlist.disallowedBundleIDs(fromTrackedData: blob)
            _ = ControlCenterAllowlist.isBundleAllowed(fromTrackedData: blob, bundleID: "com.a")
            _ = ControlCenterAllowlist.updatingTrackedData(blob, bundleID: "com.a", isAllowed: true)
            _ = ControlCenterAllowlist.removingTrackedEntries(blob, bundleIDs: ["com.a"])
            _ = ControlCenterAllowlist.extractProtectionClients(fromDisplayInUseStateData: blob)
        }
    }
}

struct LayoutFuzzTests {
    @Test func nonFiniteAndInvertedRectsAlwaysReturnOffScreen() {
        let validBar = CGRect(x: 0, y: 0, width: 1512, height: 38)
        let validFrame = CGRect(x: 1100, y: 6, width: 24, height: 24)

        let badFrames: [CGRect] = [
            .null,
            .infinite,
            .zero,
            CGRect(x: CGFloat.nan, y: 6, width: 24, height: 24),
            CGRect(x: 100, y: CGFloat.nan, width: 24, height: 24),
            CGRect(x: 100, y: 6, width: CGFloat.nan, height: 24),
            CGRect(x: 100, y: 6, width: 24, height: CGFloat.nan),
            CGRect(x: CGFloat.infinity, y: 6, width: 24, height: 24),
            CGRect(x: -CGFloat.infinity, y: 6, width: 24, height: 24),
            CGRect(x: 100, y: 6, width: CGFloat.infinity, height: 24),
            CGRect(x: 100, y: 6, width: 24, height: -CGFloat.infinity),
            CGRect(x: 100, y: 6, width: -24, height: 24),
            CGRect(x: 100, y: 6, width: 24, height: -24),
            CGRect(x: CGFloat.greatestFiniteMagnitude, y: 6, width: CGFloat.greatestFiniteMagnitude, height: 24),
        ]
        for frame in badFrames {
            #expect(Layout.isLikelyOffScreenOrNotched(frame, menuBarBounds: validBar))
        }

        for badBar in badFrames {
            #expect(Layout.isLikelyOffScreenOrNotched(validFrame, menuBarBounds: badBar))
        }

        // Null and zero notchRect mean no notch; non-finite or negative notchRect fail safe to true.
        #expect(!Layout.isLikelyOffScreenOrNotched(validFrame, menuBarBounds: validBar, notchRect: .null))
        #expect(!Layout.isLikelyOffScreenOrNotched(validFrame, menuBarBounds: validBar, notchRect: .zero))

        let badNotches: [CGRect] = [
            .infinite,
            CGRect(x: CGFloat.nan, y: 0, width: 200, height: 38),
            CGRect(x: 656, y: 0, width: CGFloat.infinity, height: 38),
            CGRect(x: 656, y: 0, width: -200, height: 38),
            CGRect(x: 656, y: 0, width: 200, height: -38),
            CGRect(x: CGFloat.greatestFiniteMagnitude, y: 0, width: CGFloat.greatestFiniteMagnitude, height: 38),
        ]
        for badNotch in badNotches {
            #expect(Layout.isLikelyOffScreenOrNotched(validFrame, menuBarBounds: validBar, notchRect: badNotch))
        }

        // Deterministic property check across 100 random non-finite / negative rect combinations.
        let specialValues: [CGFloat] = [CGFloat.nan, CGFloat.infinity, -CGFloat.infinity, -100, -1, 0, 10, 500, CGFloat.greatestFiniteMagnitude]
        var rng = SeededRNG(seed: 0x1A70_0777)
        for _ in 0..<100 {
            let x = specialValues[rng.nextInt(upperBound: specialValues.count)]
            let y = specialValues[rng.nextInt(upperBound: specialValues.count)]
            let w = specialValues[rng.nextInt(upperBound: specialValues.count)]
            let h = specialValues[rng.nextInt(upperBound: specialValues.count)]
            let rect = CGRect(x: x, y: y, width: w, height: h)
            let isBad = !x.isFinite || !y.isFinite || !w.isFinite || !h.isFinite
                || w <= 0 || h <= 0 || !(x + w).isFinite || !(y + h).isFinite
            if isBad {
                #expect(Layout.isLikelyOffScreenOrNotched(rect, menuBarBounds: validBar))
            }
        }
    }

    @Test func fuzzyMatchScoreHandlesHugeStringsUnicodeAndWhitespace() {
        // Whitespace-only queries always return 0.
        for ws in ["", " ", "   ", "\t\n\r", "\u{00A0}\u{2003}\u{3000}"] {
            #expect(Layout.fuzzyMatchScore(query: ws, appName: "Slack", bundleID: "com.tinyspeck.slackmacgap") == 0)
        }

        // Grapheme clusters, combining marks, ZWJ emoji, flags, NFC/NFD, Turkish I, embedded NUL.
        let unicodeCases: [(String, String, String, String?)] = [
            ("caf\u{00E9}", "Cafe\u{0301}", "com.example.cafe", nil),
            ("e\u{0301}", "e\u{0301}x", "com.example.accent", "detail"),
            ("👨‍👩‍👧‍👦", "Family 👨‍👩‍👧‍👦 App", "com.example.family", nil),
            ("👩", "👨‍👩‍👧‍👦", "com.example.zwj", nil),
            ("🇨🇦", "🇺🇸🇨🇦", "com.example.flags", nil),
            ("İ", "İstanbul", "com.example.tr", nil),
            ("straße", "Straße", "com.example.de", nil),
            ("a\u{0327}\u{0301}", "a\u{0301}\u{0327}b", "com.example.comb", nil),
            ("foo\0bar", "foo\0bar", "com.example.nul", "x\r\ny"),
            ("\u{200F}rtl", "app \u{200F}rtl", "com.example.rtl", nil),
        ]
        for (q, name, bundle, detail) in unicodeCases {
            _ = Layout.fuzzyMatchScore(query: q, appName: name, bundleID: bundle, detail: detail)
        }
        #expect(Layout.fuzzyMatchScore(query: "caf\u{00E9}", appName: "Cafe\u{0301}", bundleID: "com.a") != nil)
        #expect(Layout.fuzzyMatchScore(query: "👨‍👩‍👧‍👦", appName: "Family 👨‍👩‍👧‍👦 App", bundleID: "com.a") != nil)

        // Huge strings stay fast and preserve ranking without overflow.
        let hugePrefix = String(repeating: "a", count: 10_000)
        let hugeNeedle = String(repeating: "a", count: 5_000)
        let hugeExact = Layout.fuzzyMatchScore(query: hugeNeedle, appName: hugeNeedle, bundleID: "com.example.huge")
        let hugeSubseq = Layout.fuzzyMatchScore(
            query: hugeNeedle,
            appName: String(repeating: "ab", count: 5_000),
            bundleID: "com.example.huge"
        )
        #expect(hugeExact != nil && hugeSubseq != nil)
        #expect(hugeExact! > hugeSubseq!)
        #expect(Layout.fuzzyMatchScore(query: hugePrefix + "z", appName: hugePrefix, bundleID: hugePrefix) == nil)
    }
}

struct IPCTransportFuzzTests {
    @Test func makeSockAddrRejectsNulEmptyAndTestsPathBoundaries() throws {
        // NUL bytes and empty paths must be rejected.
        for bad in ["", "\0", "/tmp/a\0b.sock", "/tmp/a.sock\0"] {
            do {
                _ = try IPCTransport.makeSockAddr(path: bad)
                Issue.record("Expected error for invalid socket path")
            } catch IPCTransportError.systemError(_, let code) {
                #expect(code == EINVAL)
            }
        }

        let limit = IPCTransport.sunPathLimit
        #expect(limit == 103)

        // 102 and 103 UTF-8 bytes succeed; 104 bytes fail with pathTooLong.
        let baseDir = "/tmp/bxb-\(getpid())-\(UUID().uuidString.prefix(6))"
        try FileManager.default.createDirectory(atPath: baseDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: baseDir) }

        func pathOfExactUTF8Length(_ target: Int) -> String {
            let prefix = baseDir + "/"
            let suffix = ".sock"
            let fillCount = target - prefix.utf8.count - suffix.utf8.count
            return prefix + String(repeating: "x", count: fillCount) + suffix
        }

        let path102 = pathOfExactUTF8Length(102)
        let path103 = pathOfExactUTF8Length(103)
        let path104 = pathOfExactUTF8Length(104)
        #expect(path102.utf8.count == 102)
        #expect(path103.utf8.count == 103)
        #expect(path104.utf8.count == 104)

        // Multi-byte UTF-8 boundary check (character count < 103, UTF-8 byte count == 104).
        let multiByte104 = "/tmp/" + String(repeating: "é", count: 47) + ".sock" // 5 + 94 + 5 = 104 UTF-8 bytes
        #expect(multiByte104.count < 103)
        #expect(multiByte104.utf8.count == 104)

        for tooLong in [path104, multiByte104] {
            do {
                _ = try IPCTransport.makeSockAddr(path: tooLong)
                Issue.record("Expected pathTooLong for 104-byte path")
            } catch IPCTransportError.pathTooLong(_, let reportedLimit) {
                #expect(reportedLimit == 103)
            }
        }

        // Verify live server bind + client round-trip at both 102-byte and 103-byte boundaries.
        for boundaryPath in [path102, path103] {
            let server = LocalIPCServer(socketPath: boundaryPath) { req in
                .success(id: req.id, result: .pong(version: "boundary"))
            }
            try server.start()
            defer { server.stop() }
            let resp = try LocalIPCClient(socketPath: boundaryPath).send(IPCRequest(id: "b", command: .ping))
            #expect(resp.ok)
            #expect(resp.result == .pong(version: "boundary"))
        }
    }

    @Test func serverHandlesMalformedInvalidUTF8FragmentedEOFOversizedAndExactLimit() throws {
        let socketPath = makeUniqueShortSocketPath(prefix: "bxfz")
        defer { _ = unlink(socketPath) }

        let server = LocalIPCServer(socketPath: socketPath) { req in
            switch req.command {
            case .ping:
                return .success(id: req.id, result: .pong(version: "ok"))
            case let .setVisibility(targets, tier):
                return .success(id: req.id, result: .updated(targets: targets, tier: tier))
            default:
                return .failure(id: req.id, code: "unsupported", message: "unsupported")
            }
        }
        try server.start()
        defer { server.stop() }

        // 1. Malformed JSON and invalid UTF-8 produce clean invalid_request replies.
        let badPayloads: [Data] = [
            Data("{broken\n".utf8),
            Data("[]\n".utf8),
            Data("null\n".utf8),
            Data("123\n".utf8),
            Data("{\"command\":{\"op\":\"nonexistent\"}}\n".utf8),
            Data([0xFF, 0xFE, 0x80, 0xC0, 0xAF, 0x0A]),
        ]
        for payload in badPayloads {
            let fd = try IPCTransport.connectSocket(path: socketPath, timeoutSeconds: 2)
            defer { close(fd) }
            try IPCTransport.writeAll(fd: fd, data: payload)
            let reply = try IPCTransport.readLine(fd: fd, maxBytes: IPCTransport.maxResponseBytes)
            let decoded = try JSONDecoder().decode(IPCResponse.self, from: reply)
            #expect(!decoded.ok)
            #expect(decoded.error?.code == "invalid_request")
        }

        // 2. Fragmented 1-byte sends assemble cleanly.
        do {
            let fd = try IPCTransport.connectSocket(path: socketPath, timeoutSeconds: 2)
            defer { close(fd) }
            let raw = try JSONEncoder().encode(IPCRequest(id: "frag", command: .ping)) + Data([0x0A])
            for byte in raw {
                try IPCTransport.writeAll(fd: fd, data: Data([byte]))
            }
            let reply = try IPCTransport.readLine(fd: fd, maxBytes: IPCTransport.maxResponseBytes)
            let decoded = try JSONDecoder().decode(IPCResponse.self, from: reply)
            #expect(decoded.ok)
            #expect(decoded.id == "frag")
            #expect(decoded.result == .pong(version: "ok"))
        }

        // 3. Abrupt EOF (immediate close, bare newline, truncated without newline).
        for eofPayload in [Data(), Data([0x0A]), Data("{\"id\":\"trunc\"".utf8)] {
            let fd = try IPCTransport.connectSocket(path: socketPath, timeoutSeconds: 2)
            if !eofPayload.isEmpty {
                try? IPCTransport.writeAll(fd: fd, data: eofPayload)
            }
            close(fd)
        }

        // 4. Exact maxRequestBytes payload is accepted; maxRequestBytes + 1 and + 16KB are rejected cleanly.
        let template = IPCRequest(id: "max", command: .setVisibility(targets: [""], tier: .hidden))
        let baseLen = try JSONEncoder().encode(template).count
        let pad = String(repeating: "a", count: IPCTransport.maxRequestBytes - baseLen)
        let exactReq = IPCRequest(id: "max", command: .setVisibility(targets: [pad], tier: .hidden))
        #expect(try JSONEncoder().encode(exactReq).count == IPCTransport.maxRequestBytes)
        let exactResp = try LocalIPCClient(socketPath: socketPath).send(exactReq)
        #expect(exactResp.ok)

        for overflow in [1, 16_384] {
            let fd = try IPCTransport.connectSocket(path: socketPath, timeoutSeconds: 2)
            defer { close(fd) }
            var oversized = Data(repeating: 0x61, count: IPCTransport.maxRequestBytes + overflow)
            oversized.append(0x0A)
            let reply = exchangeNonBlocking(fd: fd, payload: oversized)
            let decoded = try JSONDecoder().decode(IPCResponse.self, from: reply)
            #expect(!decoded.ok)
            #expect(decoded.error?.code == "payload_too_large")
        }

        #expect(waitForCondition { server.activeClientCount == 0 })
        let healthy = try LocalIPCClient(socketPath: socketPath).send(IPCRequest(id: "post", command: .ping))
        #expect(healthy.ok)
    }

    @Test func concurrentClientBurstExceedingLimitDoesNotCrashOrLeakFDs() throws {
        let socketPath = makeUniqueShortSocketPath(prefix: "bxbr")
        defer { _ = unlink(socketPath) }

        let gate = DispatchSemaphore(value: 0)
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            var entered = 0
            func inc() {
                lock.lock()
                entered += 1
                lock.unlock()
            }
            func get() -> Int {
                lock.lock()
                defer { lock.unlock() }
                return entered
            }
        }
        let counter = Counter()

        let server = LocalIPCServer(socketPath: socketPath) { req in
            counter.inc()
            // Hold handler briefly until test releases the gate.
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().async {
                    _ = gate.wait(timeout: .now() + .seconds(2))
                    cont.resume()
                }
            }
            return .success(id: req.id, result: .pong(version: "burst"))
        }
        try server.start()
        defer { server.stop() }

        final class BurstStats: @unchecked Sendable {
            private let lock = NSLock()
            private var succeeded = 0
            private var rejectedOrFailed = 0
            func recordSuccess() {
                lock.lock()
                succeeded += 1
                lock.unlock()
            }
            func recordFailure() {
                lock.lock()
                rejectedOrFailed += 1
                lock.unlock()
            }
            func snapshot() -> (succeeded: Int, failed: Int) {
                lock.lock()
                defer { lock.unlock() }
                return (succeeded, rejectedOrFailed)
            }
        }

        let totalClients = LocalIPCServer.maxConcurrentClients + 12
        let group = DispatchGroup()
        let stats = BurstStats()

        for i in 0..<totalClients {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { group.leave() }
                let client = LocalIPCClient(socketPath: socketPath, timeoutSeconds: 3)
                do {
                    let resp = try client.send(IPCRequest(id: "c\(i)", command: .ping))
                    if resp.ok {
                        stats.recordSuccess()
                    } else {
                        stats.recordFailure()
                    }
                } catch {
                    stats.recordFailure()
                }
            }
        }

        // Wait until the server is saturated at maxConcurrentClients.
        #expect(waitForCondition(timeoutSeconds: 2.0) { counter.get() >= LocalIPCServer.maxConcurrentClients })
        #expect(server.activeClientCount <= LocalIPCServer.maxConcurrentClients)

        // Release all gated handlers.
        for _ in 0..<totalClients {
            gate.signal()
        }
        #expect(group.wait(timeout: .now() + .seconds(5)) == .success)

        let (succeeded, rejectedOrFailed) = stats.snapshot()
        #expect(succeeded >= LocalIPCServer.maxConcurrentClients)
        #expect(succeeded + rejectedOrFailed == totalClients)
        #expect(waitForCondition { server.activeClientCount == 0 })

        // Verify rapid start/stop cycles do not leak FDs.
        let fdsBefore = countOpenFDs()
        for _ in 0..<10 {
            let cyclePath = makeUniqueShortSocketPath(prefix: "bxfd")
            let s = LocalIPCServer(socketPath: cyclePath) { req in
                .success(id: req.id, result: .pong(version: "ok"))
            }
            try s.start()
            _ = try LocalIPCClient(socketPath: cyclePath).send(IPCRequest(command: .ping))
            s.stop()
            _ = unlink(cyclePath)
        }
        // Allow cancel handlers a moment to close listening FDs asynchronously.
        usleep(20_000)
        let fdsAfter = countOpenFDs()
        #expect(fdsAfter - fdsBefore < 10)
    }

    @Test func clientRejectsMalformedServerResponsesCleanly() throws {
        let cases: [Data] = [
            Data(), // abrupt EOF
            Data("not-json\n".utf8),
            Data([0xFF, 0xFE, 0x0A]),
            Data((#"{"ok":true,"schemaVersion":99,"result":{"type":"pong","version":"1"}}"# + "\n").utf8),
            Data((#"{"ok":true,"id":"wrong","schemaVersion":1,"result":{"type":"pong","version":"1"}}"# + "\n").utf8),
            Data((#"{"ok":true,"id":"req","schemaVersion":1}"# + "\n").utf8),
            Data((#"{"ok":false,"id":"req","schemaVersion":1}"# + "\n").utf8),
        ]

        for badReply in cases {
            let path = makeUniqueShortSocketPath(prefix: "bxmk")
            defer { _ = unlink(path) }

            let listenFD = socket(AF_UNIX, SOCK_STREAM, 0)
            #expect(listenFD >= 0)
            defer { close(listenFD) }
            _ = IPCTransport.setNoSigPipe(fd: listenFD)
            var (addr, addrLen) = try IPCTransport.makeSockAddr(path: path)
            let bindRC = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(listenFD, $0, addrLen) }
            }
            #expect(bindRC == 0)
            #expect(listen(listenFD, 4) == 0)

            let group = DispatchGroup()
            group.enter()
            DispatchQueue.global().async {
                defer { group.leave() }
                let clientFD = accept(listenFD, nil, nil)
                guard clientFD >= 0 else { return }
                defer { close(clientFD) }
                _ = try? IPCTransport.readLine(fd: clientFD, maxBytes: 4096)
                if !badReply.isEmpty {
                    try? IPCTransport.writeAll(fd: clientFD, data: badReply)
                }
            }

            let client = LocalIPCClient(socketPath: path, timeoutSeconds: 2)
            do {
                _ = try client.send(IPCRequest(id: "req", command: .ping))
                Issue.record("Expected invalidResponse error")
            } catch IPCTransportError.invalidResponse {
                // Expected.
            }
            _ = group.wait(timeout: .now() + .seconds(2))
        }
    }
}

struct ConfigAndBackupFuzzTests {
    @Test func encodedPlistValueRejectsInvalidBase64AndWrongTypes() throws {
        let intZero = try PropertyListSerialization.data(fromPropertyList: 0, format: .binary, options: 0).base64EncodedString()
        let intOne = try PropertyListSerialization.data(fromPropertyList: 1, format: .binary, options: 0).base64EncodedString()
        let floatOne = try PropertyListSerialization.data(fromPropertyList: 1.0, format: .binary, options: 0).base64EncodedString()
        let strTrue = try PropertyListSerialization.data(fromPropertyList: "true", format: .binary, options: 0).base64EncodedString()
        let arrBool = try PropertyListSerialization.data(fromPropertyList: [true], format: .binary, options: 0).base64EncodedString()
        let dictBool = try PropertyListSerialization.data(fromPropertyList: ["a": true], format: .binary, options: 0).base64EncodedString()
        let notPlist = Data("definitely-not-a-plist".utf8).base64EncodedString()
        let truncPlist = Data("bplist00".utf8).base64EncodedString()

        let invalidValues: [EncodedPlistValue] = [
            EncodedPlistValue(type: "none", data: nil),
            EncodedPlistValue(type: "xml", data: intOne),
            EncodedPlistValue(type: "bplist_b64", data: nil),
            EncodedPlistValue(type: "bplist_b64", data: ""),
            EncodedPlistValue(type: "bplist_b64", data: "!!!not-base64!!!"),
            EncodedPlistValue(type: "bplist_b64", data: notPlist),
            EncodedPlistValue(type: "bplist_b64", data: truncPlist),
            EncodedPlistValue(type: "bplist_b64", data: intZero),
            EncodedPlistValue(type: "bplist_b64", data: intOne),
            EncodedPlistValue(type: "bplist_b64", data: floatOne),
            EncodedPlistValue(type: "bplist_b64", data: strTrue),
            EncodedPlistValue(type: "bplist_b64", data: arrBool),
            EncodedPlistValue(type: "bplist_b64", data: dictBool),
        ]
        for val in invalidValues {
            #expect(val.decodeBool() == nil)
        }
    }

    @Test func storesSurviveCorruptAndEmptyFilesWithoutCrashing() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("barx-fuzz-stores-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let corruptPayloads: [Data] = [
            Data(),
            Data("{".utf8),
            Data("[]".utf8),
            Data("null".utf8),
            Data("42".utf8),
            Data("\"str\"".utf8),
            Data("{\"version\":2,\"mode\":\"live\"}".utf8),
            Data("{\"version\":1,\"mode\":\"bogus\"}".utf8),
            Data([0xFF, 0xFE, 0x00, 0x01]),
        ]

        for (i, payload) in corruptPayloads.enumerated() {
            let sub = dir.appendingPathComponent("case-\(i)", isDirectory: true)
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)

            let cfgURL = sub.appendingPathComponent("config.json")
            try payload.write(to: cfgURL)
            #expect(BarXConfigStore(url: cfgURL).load() == BarXConfig())

            let ledgerURL = sub.appendingPathComponent("managed-hidden.json")
            try payload.write(to: ledgerURL)
            let ledgerResult = ManagedHiddenLedgerStore(url: ledgerURL).loadChecked()
            if payload == Data("[]".utf8) {
                #expect(ledgerResult == .loaded([]))
            } else if case .corrupt = ledgerResult {
                // Expected.
            } else {
                Issue.record("Expected corrupt ledger result for case \(i)")
            }

            let bakURL = sub.appendingPathComponent("backup.json")
            try payload.write(to: bakURL)
            #expect(IndicatorBackupStore(fileURL: bakURL).load() == nil)
        }
    }

    @Test func indicatorBackupNormalizesWhitespaceAndPrefixesOnRestore() {
        let section = IndicatorBackup.UniversalAccessSection(
            had_hidden_clients: true,
            hidden_clients: ["  bundle:com.pre.Existing  ", "bundle:   ", ""],
            added_clients: ["  bundle:com.barx.Added ", "path:"]
        )
        let plan = IndicatorBackup.computeRestoredClients(
            currentPersisted: ["com.pre.Existing", "  com.barx.Added  ", "path:/usr/local/bin/tool"],
            section: section
        )
        #expect(plan.targetIDs == ["com.pre.Existing", "/usr/local/bin/tool"])
        #expect(plan.unhideIDs == ["com.barx.Added"])
    }
}

struct BarXCLIFuzzTests {
    @Test func parsesAndRejectsCLIEdgeCasesCleanly() {
        // Missing/empty/bad flag values.
        let usageErrorCases: [[String]] = [
            [],
            ["--"],
            ["--", "--help"],
            ["--tier"],
            ["--tier="],
            ["--tier=bogus"],
            ["--tier", "bogus", "list"],
            ["--socket"],
            ["--socket="],
            ["--socket", ""],
            ["--socket", "   "],
            ["-"],
            ["-x"],
            ["--unknown"],
            ["status", "extra"],
            ["list", "extra"],
            ["show"],
            ["hide"],
            ["always-hide"],
            ["set"],
            ["set", "hidden"],
            ["set", "bogus", "com.a"],
            ["set", "com.a", "com.b", "hidden"],
            ["reveal"],
            ["reveal", "a", "b"],
            ["expand", "extra"],
            ["collapse", "extra"],
            ["toggle", "extra"],
            ["restore-menubar", "extra"],
            ["config"],
            ["config", "get", "extra"],
            ["config", "set"],
            ["config", "set", "key"],
            ["config", "set", "key", "val", "extra"],
            ["config", "unknown"],
            ["indicator"],
            ["indicator", "bogus"],
            ["indicator", "status", "extra"],
            ["schema", "extra"],
            ["not-a-command"],
        ]

        for args in usageErrorCases {
            switch BarXCLIArguments.parseArgs(args, defaultSocketPath: "/tmp/default.sock") {
            case .failure:
                break
            case let .success(parsed):
                if parsed.showHelp || parsed.showVersion {
                    Issue.record("Unexpected help/version for \(args)")
                } else if case .success = BarXCLIArguments.buildCommand(from: parsed) {
                    Issue.record("Expected usage error for \(args)")
                }
            }
        }

        // Verify wantsJSON ignores --json after --.
        #expect(BarXCLIArguments.wantsJSON(in: ["--json", "--unknown"]))
        #expect(!BarXCLIArguments.wantsJSON(in: ["--unknown", "--", "--json"]))
        #expect(!BarXCLIArguments.wantsJSON(in: ["--", "--json"]))

        // Verify valid edge cases including -- terminator and --socket= / --tier=.
        let hideDash = try? BarXCLIArguments.parseArgs(["hide", "--", "--weird-app", "-x"]).get()
        #expect(hideDash != nil)
        if let hideDash, case let .success(cmd) = BarXCLIArguments.buildCommand(from: hideDash) {
            #expect(cmd == .setVisibility(targets: ["--weird-app", "-x"], tier: .hidden))
        } else {
            Issue.record("Expected hide after -- to succeed")
        }

        let listParsed = try? BarXCLIArguments.parseArgs(["--socket=/tmp/s.sock", "--tier=always-hidden", "--running-only", "list"]).get()
        #expect(listParsed?.socketPath == "/tmp/s.sock")
        #expect(listParsed?.tier == .alwaysHidden)
        #expect(listParsed?.runningOnly == true)
        if let listParsed, case let .success(cmd) = BarXCLIArguments.buildCommand(from: listParsed) {
            #expect(cmd == .list(tier: .alwaysHidden, runningOnly: true))
        } else {
            Issue.record("Expected list command")
        }

        let setSwapped = try? BarXCLIArguments.parseArgs(["set", "com.example.App", "hidden"]).get()
        if let setSwapped, case let .success(cmd) = BarXCLIArguments.buildCommand(from: setSwapped) {
            #expect(cmd == .setVisibility(targets: ["com.example.App"], tier: .hidden))
        } else {
            Issue.record("Expected swapped set command")
        }

        // Deterministic fuzzing of 200 random CLI token arrays never crashes.
        let vocab = [
            "", " ", "-", "--", "-h", "--help", "--version", "--json", "--all", "--running-only",
            "--tier", "--tier=", "--tier=hidden", "--tier=invalid", "--socket", "--socket=",
            "--socket=/tmp/a.sock", "--unknown", "status", "list", "show", "hide", "always-hide",
            "set", "reveal", "expand", "collapse", "toggle", "restore-menubar", "config", "get",
            "indicator", "schema", "visible", "hidden", "always-hidden", "com.example.🚀",
            String(repeating: "x", count: 512),
        ]
        var rng = SeededRNG(seed: 0xBA4C_C110)
        for _ in 0..<200 {
            let count = rng.nextInt(upperBound: 8)
            var args: [String] = []
            args.reserveCapacity(count)
            for _ in 0..<count {
                args.append(vocab[rng.nextInt(upperBound: vocab.count)])
            }
            _ = BarXCLIArguments.wantsJSON(in: args)
            if case let .success(parsed) = BarXCLIArguments.parseArgs(args, defaultSocketPath: "/tmp/def.sock") {
                _ = BarXCLIArguments.buildCommand(from: parsed)
            }
        }
    }
}
