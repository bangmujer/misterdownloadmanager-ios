import os
import XCTest
@testable import MJRBrowser

/// Tests for the PO-token service. The live attestor (network +
/// `WKWebView`) is not exercised here; the stub attestor stands in
/// for it so TTL, threshold, and release policy are deterministic.
final class PoTokenServiceTests: XCTestCase {

    // MARK: - Challenge fixtures

    /// Real scrambled challenge: the JSON array below, with 97
    /// subtracted from every byte (wrapping) and base64-encoded.
    /// Inner JSON:
    /// `["mid-9f3",[null,"(function(){window.__bgvm={a:function(){return [function(){}]}}})()"],"https://www.youtube.com/s/desktop/abc123/bg.js","a1b2c3d4","BGPROGRAM-XYZ","BGVM"]`
    private let scrambledChallenge =
        "+sEMCAPM2AXSwcv6DRQLC8vBxwUUDQITCA4Nx8gaFggNAw4Wzf7+AQYVDNwaANkFFA0CEwgODcfIGhEEExQRDb/6BRQNAhMIDg3HyBoc/BwcHMjHyMH8y8EHExMPEtnOzhYWFs0YDhQTFAEEzQIODM4SzgMEEgoTDg/OAAEC0NHSzgEGzQkSwcvBANAB0QLSA9PBy8Hh5u/x7ubx4OzM9/j5wcvB4eb17MH8"

    func testDescrambleChallengeFixture() throws {
        let json = try BotGuardChallengeParser.descramble(scrambledChallenge)
        XCTAssertTrue(json.contains("\"mid-9f3\""))
        XCTAssertTrue(json.contains("__bgvm"))
        XCTAssertTrue(json.contains("BGPROGRAM-XYZ"))
    }

    func testParseScrambledChallengeShape() throws {
        let body = "[\"mid-9f3\", \"\(scrambledChallenge)\"]"
        let challenge = try BotGuardChallengeParser.parse(data: Data(body.utf8))
        XCTAssertEqual(challenge.messageId, "mid-9f3")
        XCTAssertTrue(challenge.interpreterJavascript.contains("__bgvm"))
        XCTAssertEqual(challenge.interpreterUrl, "https://www.youtube.com/s/desktop/abc123/bg.js")
        XCTAssertEqual(challenge.interpreterHash, "a1b2c3d4")
        XCTAssertEqual(challenge.program, "BGPROGRAM-XYZ")
        XCTAssertEqual(challenge.globalName, "BGVM")
    }

    func testParsePlainObjectShape() throws {
        let body = """
        [{"messageId":"mid-plain","interpreterJavascript":[null,"(function(){})()"],"interpreterUrl":"https://example.invalid/bg.js","interpreterHash":"h1","program":"PROG","globalName":"GV"}]
        """
        let challenge = try BotGuardChallengeParser.parse(data: Data(body.utf8))
        XCTAssertEqual(challenge.messageId, "mid-plain")
        XCTAssertEqual(challenge.interpreterJavascript, "(function(){})()")
        XCTAssertEqual(challenge.interpreterUrl, "https://example.invalid/bg.js")
        XCTAssertEqual(challenge.program, "PROG")
        XCTAssertEqual(challenge.globalName, "GV")
    }

    func testParseRejectsMalformedResponses() {
        XCTAssertThrowsError(try BotGuardChallengeParser.parse(data: Data("not json".utf8)))
        XCTAssertThrowsError(try BotGuardChallengeParser.parse(data: Data("[1,2]".utf8)))
        XCTAssertThrowsError(try BotGuardChallengeParser.parse(data: Data("[\"only-id\"]".utf8)))
        XCTAssertThrowsError(try BotGuardChallengeParser.descramble("!!!"))
    }

    // MARK: - TTL policy

    func testMinterReusedWithinTTLAndReattestedAfterExpiry() async throws {
        let clock = ManualClock(Date())
        let stub = StubAttestor(validUntil: clock.now.addingTimeInterval(100))
        let service = PoTokenService(attestor: stub, clock: clock.asClosure())

        _ = try await service.token(for: "vid1")
        _ = try await service.token(for: "vid1")
        XCTAssertEqual(stub.attestCount, 1, "Dua panggilan berurutan tidak boleh attest ganda.")

        clock.advance(by: 101)
        _ = try await service.token(for: "vid1")
        XCTAssertEqual(stub.attestCount, 2, "Setelah TTL lewat harus attest ulang.")
    }

    func testAttestReceivesRequestedVideoID() async throws {
        let clock = ManualClock(Date())
        let stub = StubAttestor(validUntil: clock.now.addingTimeInterval(100))
        let service = PoTokenService(attestor: stub, clock: clock.asClosure())

        _ = try await service.token(for: "vid-abc")
        XCTAssertEqual(stub.attestVideoIDs, ["vid-abc"], "Attestor harus menerima videoID yang diminta untuk ekstraksi WebPo.")
    }

    func testConcurrentCallsAttestOnce() async throws {
        let clock = ManualClock(Date())
        let stub = StubAttestor(validUntil: clock.now.addingTimeInterval(100))
        let service = PoTokenService(attestor: stub, clock: clock.asClosure())

        async let first = service.token(for: "vid1")
        async let second = service.token(for: "vid1")
        _ = try await (first, second)
        XCTAssertEqual(stub.attestCount, 1)
    }

    func testInvalidateForcesReattest() async throws {
        let clock = ManualClock(Date())
        let stub = StubAttestor(validUntil: clock.now.addingTimeInterval(100))
        let service = PoTokenService(attestor: stub, clock: clock.asClosure())

        _ = try await service.token(for: "vid1")
        await service.invalidate()
        _ = try await service.token(for: "vid1")
        XCTAssertEqual(stub.attestCount, 2)
    }

    func testLongMintTriggersReattest() async throws {
        let clock = ManualClock(Date())
        let stub = StubAttestor(
            validUntil: clock.now.addingTimeInterval(100),
            mintResults: [String(repeating: "x", count: 130), "tok-ok"]
        )
        let service = PoTokenService(attestor: stub, clock: clock.asClosure())

        // Mint 130 karakter (= 97 byte) melebihi ambang byte dan
        // tidak ada fallback: panggilan pertama gagal, panggilan
        // berikutnya attest ulang dan berhasil.
        do {
            _ = try await service.token(for: "vid1")
            XCTFail("Mint terlalu panjang harus gagal.")
        } catch {
            XCTAssertTrue(error is PoTokenError)
        }
        XCTAssertEqual(stub.attestCount, 1)
        let token = try await service.token(for: "vid1")
        XCTAssertEqual(token, "tok-ok")
        XCTAssertEqual(stub.attestCount, 2, "Setelah mint gagal harus attest ulang.")
    }

    func testFailureSetsCooldown() async throws {
        let clock = ManualClock(Date())
        let stub = StubAttestor(validUntil: clock.now.addingTimeInterval(100), failAttest: true)
        let service = PoTokenService(attestor: stub, clock: clock.asClosure())

        _ = try? await service.token(for: "aaaaaaaaaaa")
        XCTAssertEqual(stub.attestCount, 1)
        let started = Date()
        _ = try? await service.token(for: "bbbbbbbbbbb")
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.5)
        XCTAssertEqual(stub.attestCount, 1, "Cooldown harus mencegah attest kedua.")
    }

    func testByteThreshold96BytePasses() async throws {
        let token96 = Data(repeating: 0x41, count: 96).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let clock = ManualClock(Date())
        let stub = StubAttestor(validUntil: clock.now.addingTimeInterval(100), mintResults: [token96])
        let service = PoTokenService(attestor: stub, clock: clock.asClosure())

        let token = try await service.token(for: "vid1")
        XCTAssertEqual(token, token96)
        XCTAssertEqual(stub.attestCount, 1)
    }

    func testByteThresholdFallbackReturnsFallback() async throws {
        let big = Data(repeating: 0x41, count: 130).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let clock = ManualClock(Date())
        let stub = StubAttestor(
            validUntil: clock.now.addingTimeInterval(100),
            mintResults: [big, "tok-ok"],
            fallback: "fallback-tok"
        )
        let service = PoTokenService(attestor: stub, clock: clock.asClosure())

        let token = try await service.token(for: "vid1")
        XCTAssertEqual(token, "fallback-tok")
        // Jalur fallback meng-invalidasi minter, jadi panggilan
        // berikutnya attest ulang.
        let next = try await service.token(for: "vid1")
        XCTAssertEqual(next, "tok-ok")
        XCTAssertEqual(stub.attestCount, 2)
    }

    func testUnreachableErrorNamesStepAndHost() {
        let error = PoTokenError.unreachable(step: "Langkah 1 (challenge)", host: "jnn-pa.googleapis.com")
        XCTAssertEqual(error.stepName, "Langkah 1 (challenge)")
        XCTAssertTrue(error.localizedDescription.contains("jnn-pa.googleapis.com"))
    }

    func testCacheExpiryClamp() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertEqual(
            PoTokenService.cacheExpiry(estimatedTtlSecs: 3600, now: now).timeIntervalSince(now),
            2880, accuracy: 0.001
        )
        XCTAssertEqual(
            PoTokenService.cacheExpiry(estimatedTtlSecs: 10_000, now: now).timeIntervalSince(now),
            3600, accuracy: 0.001, "TTL di-clamp maksimum 3600 detik."
        )
        XCTAssertEqual(
            PoTokenService.cacheExpiry(estimatedTtlSecs: 0, now: now).timeIntervalSince(now),
            0, accuracy: 0.001
        )
    }

    // MARK: - Minter release

    /// Dropping a minter must drop what its mint closure captured
    /// (in production: the `WKWebView` runner). This is the
    /// mechanism `invalidate()` relies on.
    func testMinterReleaseDropsCapture() async throws {
        weak var weakBox: TokenBox?
        do {
            let box = TokenBox()
            weakBox = box
            var minter: PoTokenMinter? = PoTokenMinter(
                validUntil: .distantFuture,
                mint: { _ in _ = box; return "tok" },
                release: {}
            )
            _ = try await minter?.mint("vid1")
            minter = nil
        }
        for _ in 0..<100 where weakBox != nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertNil(weakBox)
    }

    // MARK: - Cold-start token

    func testColdStartRoundTrip() {
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        let token = PoTokenColdStart.make(videoId: "dQw4w9WgXcQ", timestamp: timestamp, randomBytes: (0xAB, 0xCD))
        let decoded = PoTokenColdStart.decode(token)
        XCTAssertEqual(decoded?.videoId, "dQw4w9WgXcQ")
        XCTAssertNotNil(decoded)
        if let decoded {
            XCTAssertEqual(decoded.timestamp.timeIntervalSince1970, 1_700_000_000, accuracy: 0.001)
        }
    }

    func testColdStartRejectsGarbage() {
        XCTAssertNil(PoTokenColdStart.decode("!!!not-base64!!!"))
        let wrongMagic = Data([0x00, 0x0A, 0x01, 0x02, 0x00, 0x01, 0, 0, 0, 1, UInt8(ascii: "v")])
        let encoded = wrongMagic.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        XCTAssertNil(PoTokenColdStart.decode(encoded))
    }

    func testColdStartRoundTripKeepsKeysAndLength() {
        let token = PoTokenColdStart.make(videoId: "226qBcvRSOg", randomBytes: (0x11, 0x22))
        var base64 = token
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder != 0 { base64 += String(repeating: "=", count: 4 - remainder) }
        guard let data = Data(base64Encoded: base64) else { return XCTFail("decode gagal") }
        let raw = [UInt8](data)
        XCTAssertEqual(Int(raw[1]), raw.count - 2)
        XCTAssertEqual(raw[2], 0x11)
        XCTAssertEqual(raw[3], 0x22)
        XCTAssertEqual(PoTokenColdStart.decode(token)?.videoId, "226qBcvRSOg")
    }
}

// MARK: - Test doubles

private final class TokenBox: Sendable {
    let id = UUID()
}

private final class ManualClock: Sendable {
    private let state: OSAllocatedUnfairLock<Date>

    init(_ now: Date) {
        state = OSAllocatedUnfairLock(initialState: now)
    }

    var now: Date { state.withLock { $0 } }

    func advance(by interval: TimeInterval) {
        state.withLock { $0.addTimeInterval(interval) }
    }

    func asClosure() -> @Sendable () -> Date {
        { self.now }
    }
}

private final class StubAttestor: PoTokenAttesting {
    private struct State {
        var attestCount = 0
        var attestVideoIDs: [String] = []
        var mintResults: [String] = []
        var validUntil: Date = .distantFuture
        var failAttest = false
        var fallback: String? = nil
    }

    private let state: OSAllocatedUnfairLock<State>

    init(validUntil: Date, mintResults: [String] = [], failAttest: Bool = false, fallback: String? = nil) {
        state = OSAllocatedUnfairLock(initialState: State(
            mintResults: mintResults, validUntil: validUntil, failAttest: failAttest, fallback: fallback
        ))
    }

    var attestCount: Int { state.withLock { $0.attestCount } }

    var attestVideoIDs: [String] { state.withLock { $0.attestVideoIDs } }

    func attest(for videoId: String) async throws -> PoTokenMinter {
        let shouldFail = state.withLock { state -> Bool in
            state.attestCount += 1
            state.attestVideoIDs.append(videoId)
            return state.failAttest
        }
        if shouldFail { throw PoTokenError.timeout(step: "Langkah 1 (challenge)") }
        let (validUntil, result, fallback) = state.withLock { state -> (Date, String, String?) in
            let result = state.mintResults.isEmpty ? "tok-valid" : state.mintResults.removeFirst()
            return (state.validUntil, result, state.fallback)
        }
        return PoTokenMinter(validUntil: validUntil, mint: { _ in result }, fallback: fallback, release: {})
    }
}
