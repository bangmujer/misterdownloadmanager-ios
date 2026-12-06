import Foundation
import UIKit
import WebKit
import YouTubeKit

/// YouTube PO-token (Proof of Origin) service.
///
/// The token produced here is a **Web BotGuard** attestation. It is
/// valid ONLY for the web-family Innertube clients (`web`, `mweb`,
/// `tv_simply`, `web_music`). It MUST NOT be attached to requests
/// with `clientName: IOS` or `ANDROID`: those clients need
/// iOSGuard/DroidGuard (native VMs), and a BotGuard token on them is
/// a client/token mismatch that YouTube rejects.
///
/// Tokens are bound to one video ID: one token per video, never
/// reused across videos. The expensive attestation is cached and
/// reused; the cheap mint runs per video.
///
/// No JSContext is used (the runtime is a `WKWebView`) and no token is
/// ever written to disk. The WebPo `apiKey`/`requestKey` come from
/// YouTubeKit's extraction over the current player script.
public actor PoTokenService {

    /// The single service instance used by the download paths. The
    /// actor serializes all minting; the cached minter is shared.
    public static let shared = PoTokenService()

    private let attestor: any PoTokenAttesting
    private let clock: @Sendable () -> Date
    private var minter: PoTokenMinter?
    /// One attestation shared by all concurrent callers (single-flight):
    /// a second caller awaits the running task instead of starting its
    /// own 30-second attestation.
    private var inFlight: Task<PoTokenMinter, Error>?
    /// After a failed attestation, callers fail fast for 60 seconds
    /// instead of each burning another 30-second budget.
    private var cooldownUntil: Date?
    private var cooldownStep = "-"
    private static let cooldown: TimeInterval = 60

    public init(
        attestor: any PoTokenAttesting = LivePoTokenAttestor(),
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.attestor = attestor
        self.clock = clock
    }

    /// A PO token for one video, minted for the `mweb` client family.
    /// Concurrent calls share one attestation (single-flight); after
    /// a failed attestation a 60-second cooldown makes further calls
    /// fail fast so six tapped rows no longer burn six 30-second
    /// budgets in a row.
    public func token(for videoId: String) async throws -> String {
        if let until = cooldownUntil, until > clock() {
            throw PoTokenError.notAttested(step: cooldownStep)
        }
        let current = try await minterForUse(for: videoId)
        do {
            return try await mintOnce(current, videoId: videoId)
        } catch {
            MJRLog("[PO] mint gagal (\(error.localizedDescription)) videoID=\(videoId)")
            await release(current)
            minter = nil
            throw error
        }
    }

    /// Drops the cached minter and releases its `WKWebView`, and
    /// cancels an attestation that is still running. The next
    /// `token(for:)` call attests again.
    public func invalidate() async {
        inFlight?.cancel()
        await release(minter)
        minter = nil
        MJRLog("[PO] invalidate, minter dilepas")
    }

    /// Cache expiry for an integrity token: `estimatedTtlSecs * 0.8`,
    /// clamped to at most 3600 seconds.
    public static func cacheExpiry(estimatedTtlSecs: Double, now: Date) -> Date {
        let seconds: Double
        if estimatedTtlSecs.isFinite {
            seconds = min(max(estimatedTtlSecs, 0) * 0.8, 3600)
        } else {
            seconds = 3600
        }
        return now.addingTimeInterval(seconds)
    }

    // MARK: - Private mint flow

    /// Returns a usable minter: the cached one inside its TTL, the
    /// in-flight attestation when one is already running, or a fresh
    /// attestation. A failed attestation arms the cooldown.
    private func minterForUse(for videoId: String) async throws -> PoTokenMinter {
        if let current = minter, current.validUntil > clock() { return current }
        if let running = inFlight { return try await running.value }
        let task = Task<PoTokenMinter, Error> { try await self.attestWithTimeout(for: videoId) }
        inFlight = task
        defer { inFlight = nil }
        do {
            let fresh = try await task.value
            minter = fresh
            cooldownUntil = nil
            MJRLog("[PO] mint ok, minter siap ttl=\(Int(fresh.validUntil.timeIntervalSince(clock())))s")
            return fresh
        } catch {
            cooldownUntil = clock().addingTimeInterval(Self.cooldown)
            cooldownStep = (error as? PoTokenError)?.stepName ?? "attestation"
            MJRLog("[PO] attest gagal, cooldown \(Int(Self.cooldown))s langkah=\(cooldownStep)")
            throw error
        }
    }

    /// One mint attempt. The threshold is decoded BYTES, not string
    /// length: a valid token is 90–96 bytes (121–128 base64url
    /// characters), so a 121–128 character result must not be
    /// mislabelled as a fallback. A longer result uses the
    /// websafe fallback token when one was issued (and drops the
    /// minter, since its mint is unusable); without a fallback it
    /// is a protocol failure.
    private func mintOnce(_ minter: PoTokenMinter, videoId: String) async throws -> String {
        let token = try await mintWithTimeout(minter, videoId: videoId)
        guard let bytes = Base64URL.decode(token), bytes.count <= 96 else {
            MJRLog("[PO] mint \(token.count) char, diduga fallback videoID=\(videoId)")
            if let fallback = minter.fallback, !fallback.isEmpty {
                await self.invalidate()
                return fallback
            }
            throw PoTokenError.badResponse(step: "Langkah 7 (mint)", detail: "token \(token.count) char")
        }
        return token
    }

    private func attestWithTimeout(for videoId: String) async throws -> PoTokenMinter {
        try await withStepTimeout(seconds: 30, step: "Langkah 1-6 (attestation)") {
            try await self.attestor.attest(for: videoId)
        }
    }

    private func mintWithTimeout(_ minter: PoTokenMinter, videoId: String) async throws -> String {
        try await withStepTimeout(seconds: 5, step: "Langkah 7 (mint)") {
            try await minter.mint(videoId)
        }
    }

    private func release(_ minter: PoTokenMinter?) async {
        if let release = minter?.release {
            await release()
        }
    }
}

/// A live attestation: a mint closure bound to one `WKWebView` plus
/// the instant the minter stops being valid. Dropping the minter
/// (and running `release`) is what frees the web view.
public struct PoTokenMinter: Sendable {
    public let validUntil: Date
    /// The websafe fallback token issued with the integrity token
    /// (nil when none was issued). Used when a mint result is too
    /// long to be a real token.
    public let fallback: String?
    public let mint: @Sendable (String) async throws -> String
    public let release: (@Sendable () async -> Void)?

    public init(
        validUntil: Date,
        mint: @escaping @Sendable (String) async throws -> String,
        fallback: String? = nil,
        release: (@Sendable () async -> Void)? = nil
    ) {
        self.validUntil = validUntil
        self.fallback = fallback
        self.mint = mint
        self.release = release
    }
}

/// Something that can run the full BotGuard attestation and hand back
/// a minter. The live implementation drives a hidden `WKWebView`;
/// tests substitute a stub. The video ID selects the player script
/// the WebPo values are extracted from.
public protocol PoTokenAttesting: Sendable {
    func attest(for videoId: String) async throws -> PoTokenMinter
}

/// Runs one step with a time budget. The loser is cancelled; the
/// winner's result (or error) is returned.
private func withStepTimeout<T: Sendable>(
    seconds: Double,
    step: String,
    operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            throw PoTokenError.timeout(step: step)
        }
        guard let result = try await group.next() else {
            throw PoTokenError.timeout(step: step)
        }
        group.cancelAll()
        return result
    }
}

/// Escapes a string as a JavaScript string literal (double-quoted),
/// so `videoId` and `globalName` can be interpolated into scripts
/// without breaking out of the literal.
func jsStringLiteral(_ value: String) -> String {
    var result = "\""
    for scalar in value.unicodeScalars {
        switch scalar.value {
        case 0x5C: result += "\\\\"
        case 0x22: result += "\\\""
        case 0x0A: result += "\\n"
        case 0x0D: result += "\\r"
        case 0x09: result += "\\t"
        case 0x2028: result += "\\u2028"
        case 0x2029: result += "\\u2029"
        case 0x00...0x1F: result += String(format: "\\u%04x", scalar.value)
        default: result.unicodeScalars.append(scalar)
        }
    }
    result += "\""
    return result
}

// MARK: - Live attestation (WKWebView + Web Anti-Abuse RPC)

/// The production attestor: fetches a challenge, runs the BotGuard
/// interpreter inside a hidden `WKWebView`, trades the snapshot for
/// an integrity token, and builds a minter from it.
public struct LivePoTokenAttestor: PoTokenAttesting {
    public init() {}

    public func attest(for videoId: String) async throws -> PoTokenMinter {
        // Langkah 0: WebPo values from the CURRENT player script
        // (YouTubeKit extracts them while building the decipher
        // Player). Only lengths are logged, never the values.
        let webPo = try await Self.webPoConfiguration(for: videoId)
        MJRLog("[PO] webpo ok apiKeyLen=\(webPo.apiKey.count) requestKeyLen=\(webPo.requestKey.count)")
        let client = WebAntiAbuseClient(apiKey: webPo.apiKey)
        // Langkah 1: challenge (challenge + interpreter script).
        let challenge = try await client.createChallenge(requestKey: webPo.requestKey)
        MJRLog("[PO] challenge ok programLen=\(challenge.program.count) globalNameLen=\(challenge.globalName.count)")
        // Langkah 2-4: runtime, program, snapshot.
        let runner = await PoTokenWebViewRunner()
        try await runner.prepare()
        try await runner.loadInterpreter(challenge)
        try await runner.loadProgram(challenge)
        let botguardResponse = try await runner.snapshot()
        // Langkah 5: integrity token.
        let integrity = try await client.generateIntegrityToken(
            requestKey: webPo.requestKey,
            botguardResponse: botguardResponse
        )
        guard !integrity.token.isEmpty else {
            throw PoTokenError.badResponse(step: "Langkah 5 (GenerateIT)", detail: "integrityToken kosong")
        }
        // Langkah 6: minter.
        try await runner.createMinter(integrityToken: integrity.token)
        let validUntil = PoTokenService.cacheExpiry(estimatedTtlSecs: integrity.estimatedTtlSecs, now: Date())
        MJRLog("[PO] attest ok ttl=\(Int(integrity.estimatedTtlSecs))s")
        return PoTokenMinter(
            validUntil: validUntil,
            mint: { videoId in try await runner.mint(videoId: videoId) },
            fallback: integrity.websafeFallbackToken.isEmpty ? nil : integrity.websafeFallbackToken,
            release: { await runner.dispose() }
        )
    }

    /// The WebPo configuration for the player script YouTube
    /// currently serves for this video. Throws a typed error when
    /// the player fetch fails or the script carries no WebPo values.
    private static func webPoConfiguration(for videoId: String) async throws -> PlayerProcessing.Player.WebPoConfiguration {
        let step = "Langkah 1 (challenge)"
        do {
            let model = YouTubeModel()
            let video = YTVideo(videoId: videoId)
            let pre = try await video.fetchStreamingInfosThrowing(youtubeModel: model, useCookies: nil)
            guard let config = pre.player?.webPoConfiguration else {
                throw PoTokenError.badResponse(step: step, detail: "webPoConfiguration tidak ditemukan di player JS")
            }
            return config
        } catch let error as PoTokenError {
            throw error
        } catch {
            throw PoTokenError.badResponse(step: step, detail: "gagal memuat player JS")
        }
    }
}

/// A hidden `WKWebView` that runs the BotGuard interpreter. It is
/// never added to a view hierarchy, uses a non-persistent data
/// store, and is released (on the main actor) when the minter is
/// dropped or invalidated.
///
/// All JavaScript that returns a promise goes through
/// `callAsyncJavaScript`, never raw `evaluateJavaScript` resolving
/// to a Promise object. No token value is ever logged.
@MainActor
final class PoTokenWebViewRunner {
    private var webView: WKWebView?

    init() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = WKWebsiteDataStore.nonPersistent()
        webView = WKWebView(frame: .zero, configuration: configuration)
    }

    /// Loads a blank page at the YouTube origin so the interpreter
    /// runs with a real DOM, secure context, and Web Crypto.
    func prepare() async throws {
        guard let webView else {
            throw PoTokenError.notAttested(step: "Langkah 2 (runtime)")
        }
        webView.loadHTMLString(
            "<html><body></body></html>",
            baseURL: URL(string: "https://www.youtube.com")
        )
        // Wait until the page is really ready instead of a fixed
        // 300 ms: a WKWebView that never entered a view hierarchy
        // can take longer to spin its web process up, and every
        // later evaluate silently fails until it does.
        var ready = false
        for _ in 0..<25 {
            try await Task.sleep(nanoseconds: 200_000_000)
            if let state = try? await evaluate("document.readyState"),
               (state as? String) == "complete" {
                ready = true
                break
            }
        }
        MJRLog("[PO] runtime siap=\(ready)")
        guard ready else {
            throw PoTokenError.notAttested(step: "Langkah 2 (runtime)")
        }
    }

    /// The global name the interpreter actually registered under.
    /// Usually the challenge's `globalName`; the shape probe below
    /// can find a different one when the challenge's name is stale.
    private var vmGlobalName: String?

    /// Langkah 2: run the interpreter, then verify a VM object with
    /// method `a` is reachable on `window`.
    ///
    /// The interpreter was written to run as a classic `<script>`:
    /// it reads `this`/`self` and `document.currentScript` semantics.
    /// Evaluating it through `callAsyncJavaScript` left
    /// `window[globalName]` undefined on device (no throw, the check
    /// just came back false) even though the same challenge works as
    /// a plain script in a JS runtime, so the script is now injected
    /// as a real `<script>` element first; the direct evaluation is
    /// kept as a second attempt. When the challenge's global name
    /// does not resolve, the page is probed for the VM by shape
    /// instead (an object with a function `a` and a numeric `m`).
    func loadInterpreter(_ challenge: BotGuardChallenge) async throws {
        try await step(.vmUnavailable(step: "Langkah 2 (runtime)")) {
            MJRLog("[PO] interpreter len=\(challenge.interpreterJavascript.count) dariUrl=\(challenge.interpreterUrl != nil)")
            if let found = try await self.probeInterpreter(challenge: challenge) {
                self.vmGlobalName = found
                return
            }
            throw PoTokenError.vmUnavailable(step: "Langkah 2 (runtime)")
        }
    }

    /// Tries, in order: script-tag injection, direct evaluation,
    /// then a shape probe for the VM under any global name. Returns
    /// the global name the VM was found under, or nil. Every attempt
    /// logs only a shape-only verdict — never script content.
    private func probeInterpreter(challenge: BotGuardChallenge) async throws -> String? {
        let global = challenge.globalName
        let globalLit = jsStringLiteral(global)
        // 1) Classic <script> element — the interpreter's native habitat.
        let viaTag = """
        (async () => {
          try {
            const s = document.createElement('script');
            s.textContent = \(jsStringLiteral(challenge.interpreterJavascript));
            document.head.appendChild(s);
            s.remove();
          } catch (e) { return 'inject-threw'; }
          const vm = window[\(globalLit)];
          if (!vm) return 'no-global';
          if (typeof vm.a !== 'function') return 'no-a';
          return 'ok';
        })()
        """
        let tagResult: String
        do {
            tagResult = (try await self.evaluate(viaTag)) as? String ?? "eval-nil"
        } catch {
            let nsError = error as NSError
            MJRLog("[PO] interpreter via script-tag error code=\(nsError.code) domain=\(nsError.domain) desc=\(nsError.localizedDescription)")
            tagResult = "eval-threw"
        }
        MJRLog("[PO] interpreter via script-tag: \(tagResult)")
        if tagResult == "ok" { return global }
        // 2) Direct evaluation, the previous method.
        let viaEval = challenge.interpreterJavascript
            + "\n; (typeof window[\(globalLit)] !== 'undefined' && typeof window[\(globalLit)].a === 'function')"
        do {
            if (try await self.evaluate(viaEval)) as? Bool == true { return global }
        } catch {
            let nsError = error as NSError
            MJRLog("[PO] interpreter via eval error code=\(nsError.code) domain=\(nsError.domain) desc=\(nsError.localizedDescription)")
        }
        MJRLog("[PO] interpreter via eval: gagal")
        // 2b) Same script-tag injection through the classic
        // evaluateJavaScript (synchronous script, no promise):
        // callAsyncJavaScript returned nil for the big script on
        // device, and the classic API may carry it differently.
        let viaTagSync = """
        (() => {
          try {
            const s = document.createElement('script');
            s.textContent = \(jsStringLiteral(challenge.interpreterJavascript));
            document.head.appendChild(s);
            s.remove();
          } catch (e) { return 'inject-threw'; }
          const vm = window[\(globalLit)];
          if (!vm) return 'no-global';
          if (typeof vm.a !== 'function') return 'no-a';
          return 'ok';
        })()
        """
        do {
            if let syncResult = try await self.evaluateSync(viaTagSync) as? String {
                MJRLog("[PO] interpreter via script-tag (sync): \(syncResult)")
                if syncResult == "ok" { return global }
            } else {
                MJRLog("[PO] interpreter via script-tag (sync): eval-nil")
            }
        } catch {
            let nsError = error as NSError
            MJRLog("[PO] interpreter via script-tag (sync) error code=\(nsError.code) domain=\(nsError.domain) desc=\(nsError.localizedDescription)")
        }
        // 3) Shape probe: any window property shaped like the VM
        // ({m: number, a: function}) — covers a stale globalName.
        let shapeProbe = """
        (() => {
          for (const k of Object.keys(window)) {
            try {
              const v = window[k];
              if (v && typeof v === 'object' && typeof v.a === 'function' && typeof v.m === 'number') return k;
            } catch (e) {}
          }
          return '';
        })()
        """
        if let found = (try? await self.evaluate(shapeProbe)) as? String, !found.isEmpty {
            MJRLog("[PO] vm ditemukan di global lain len=\(found.count)")
            return found
        }
        return nil
    }

    /// Langkah 3: `vm.a(program, ...)`; keeps the snapshot function
    /// in `window.__mjrPoSnap`. Prefers `r[0]`; falls back to a
    /// function delivered through the setup callback.
    func loadProgram(_ challenge: BotGuardChallenge) async throws {
        try await step(.vmUnavailable(step: "Langkah 3 (load program)")) {
            let program = jsStringLiteral(challenge.program)
            let global = jsStringLiteral(self.vmGlobalName ?? challenge.globalName)
            let script = """
            (async () => {
              const vm = window[\(global)];
              if (!vm || typeof vm.a !== 'function') return 'missing';
              let delivered = null;
              const setupCb = (...args) => { delivered = args; };
              const noop = () => {};
              let snap = null;
              let source = 'missing';
              try {
                const r = await vm.a(\(program), setupCb, true, undefined, noop, [[], []], undefined, false, undefined);
                if (r && typeof r[0] === 'function') { snap = r[0]; source = 'r0'; }
              } catch (e) { return 'missing'; }
              if (typeof snap !== 'function' && delivered) {
                const scan = (arr) => { for (const v of arr) { if (typeof v === 'function') return v; if (Array.isArray(v)) { const f = scan(v); if (f) return f; } } return null; };
                snap = scan(delivered);
                if (typeof snap === 'function') source = 'callback';
              }
              window.__mjrPoSnap = snap;
              return source;
            })()
            """
            let value = try await self.evaluate(script)
            let source = value as? String ?? "missing"
            MJRLog("[PO] snap source=\(source)")
            guard source != "missing" else {
                throw PoTokenError.vmUnavailable(step: "Langkah 3 (load program)")
            }
        }
    }

    /// Langkah 4: run the snapshot function; the callback receives
    /// the `botguardResponse`, and `window.__out` keeps the minter
    /// factory for Langkah 6.
    func snapshot() async throws -> String {
        try await step(.noSnapshot(step: "Langkah 4 (snapshot)")) {
            let script = """
            new Promise((resolve, reject) => {
              try {
                const out = [];
                const snap = window.__mjrPoSnap;
                if (typeof snap !== 'function') { reject(new Error('no snapshot function')); return; }
                snap((response) => { resolve(typeof response === 'string' ? response : String(response ?? '')); }, [undefined, undefined, out, undefined]);
                window.__out = out;
              } catch (e) { reject(e); }
            })
            """
            let value = try await self.evaluate(script)
            guard let response = value as? String, !response.isEmpty else {
                throw PoTokenError.noSnapshot(step: "Langkah 4 (snapshot)")
            }
            return response
        }
    }

    /// Langkah 6: build the minter from the integrity token bytes
    /// and keep it in `window.__mint`.
    func createMinter(integrityToken: String) async throws {
        try await step(.noMinter(step: "Langkah 6 (minter)")) {
            let tokenLiteral = jsStringLiteral(integrityToken)
            let script = """
            (async () => {
              const factory = window.__out && window.__out[0];
              if (typeof factory !== 'function') return false;
              try {
                const normalized = \(tokenLiteral).split('-').join('+').split('_').join('/');
                const raw = atob(normalized);
                const u8 = new Uint8Array([...raw].map(c => c.charCodeAt(0)));
                const mint = await factory(u8);
                window.__mint = mint;
                return typeof mint === 'function';
              } catch (e) { return false; }
            })()
            """
            let value = try await self.evaluate(script)
            guard (value as? Bool) == true else {
                throw PoTokenError.noMinter(step: "Langkah 6 (minter)")
            }
        }
    }

    /// Langkah 7: mint one video-bound token, returned base64url.
    func mint(videoId: String) async throws -> String {
        try await step(.noMinter(step: "Langkah 7 (mint)")) {
            let id = jsStringLiteral(videoId)
            let script = """
            (async () => {
              const mint = window.__mint;
              if (typeof mint !== 'function') return '';
              const input = new TextEncoder().encode(\(id));
              const r = await mint(input);
              const bytes = r instanceof Uint8Array ? r : new Uint8Array(r);
              let s = '';
              for (let i = 0; i < bytes.length; i++) s += String.fromCharCode(bytes[i]);
              const b64 = btoa(s);
              let out = '';
              for (let i = 0; i < b64.length; i++) { const c = b64[i]; out += c === '+' ? '-' : c === '/' ? '_' : c; }
              while (out.endsWith('=')) out = out.slice(0, -1);
              return out;
            })()
            """
            let value = try await self.evaluate(script)
            guard let token = value as? String, !token.isEmpty else {
                throw PoTokenError.noMinter(step: "Langkah 7 (mint)")
            }
            return token
        }
    }

    /// Stops the web view and releases it on the main actor.
    func dispose() {
        webView?.stopLoading()
        webView = nil
    }

    // MARK: - Private

    /// Classic `evaluateJavaScript` (synchronous script, no promise
    /// awaiting): the fallback when `callAsyncJavaScript` will not
    /// carry a script — e.g. it returned nil for the 64 KB
    /// interpreter on device.
    private func evaluateSync(_ script: String) async throws -> Any {
        guard let webView else {
            throw PoTokenError.notAttested(step: "Langkah 2 (runtime)")
        }
        guard let value = try await webView.evaluateJavaScript(script) else {
            throw PoTokenError.notAttested(step: "Langkah 2 (runtime)")
        }
        return value
    }

    private func evaluate(_ script: String) async throws -> Any {
        guard let webView else {
            throw PoTokenError.notAttested(step: "Langkah 2 (runtime)")
        }
        // SDK Xcode 26: callAsyncJavaScript is async/await only, takes
        // no completion handler, and requires contentWorld explicitly.
        // It awaits a promise returned by the script.
        guard let value = try await webView.callAsyncJavaScript(script, contentWorld: .page) else {
            throw PoTokenError.notAttested(step: "Langkah 2 (runtime)")
        }
        return value
    }

    /// Runs a step, converting untyped failures (WebKit/NSError)
    /// into the step's typed `PoTokenError` after logging the code.
    private func step<T>(_ fallback: PoTokenError, _ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch let error as PoTokenError {
            throw error
        } catch {
            let nsError = error as NSError
            MJRLog("[PO] error langkah code=\(nsError.code) domain=\(nsError.domain) desc=\(nsError.localizedDescription)")
            throw fallback
        }
    }
}

// MARK: - Cold-start token (pure, no WebView)

/// An optional placeholder token used only while
/// `StreamProtectionStatus` is `2` (mint immediately, allowed to
/// run briefly on a cold-start token). Pure functions: no WebView,
/// no network, nothing stored.
///
/// Layout: `[0x22, len, rand, rand, 0x00, 0x01, unixBE(4), videoId]`,
/// where `len` is the packet length minus the 2 header bytes and
/// bytes from index 4 are XORed with the two random key bytes
/// (`packet[2]`, `packet[3]`, alternating). Decoding reverses the
/// XOR and recovers the video ID + timestamp.
public enum PoTokenColdStart {
    public static func make(
        videoId: String,
        timestamp: Date = Date(),
        randomBytes: (UInt8, UInt8)? = nil
    ) -> String {
        let (r0, r1) = randomBytes ?? (UInt8.random(in: 0...255), UInt8.random(in: 0...255))
        var packet: [UInt8] = [0x22, 0, r0, r1, 0x00, 0x01]
        let unix = UInt32(max(0, timestamp.timeIntervalSince1970))
        packet += [
            UInt8((unix >> 24) & 0xFF), UInt8((unix >> 16) & 0xFF),
            UInt8((unix >> 8) & 0xFF), UInt8(unix & 0xFF),
        ]
        packet += Array(videoId.utf8)
        packet[1] = UInt8(truncatingIfNeeded: packet.count - 2)
        for i in 4..<packet.count {
            packet[i] ^= packet[(i - 2) % 2 + 2]
        }
        return Base64URL.encode(Data(packet))
    }

    public static func decode(_ token: String) -> (videoId: String, timestamp: Date)? {
        guard let data = Base64URL.decode(token), data.count >= 10 else { return nil }
        var bytes = [UInt8](data)
        guard bytes[0] == 0x22,
              bytes[1] == UInt8(truncatingIfNeeded: bytes.count - 2) else { return nil }
        for i in 4..<bytes.count {
            bytes[i] ^= bytes[(i - 2) % 2 + 2]
        }
        guard bytes[4] == 0x00, bytes[5] == 0x01 else { return nil }
        let unix = (UInt32(bytes[6]) << 24) | (UInt32(bytes[7]) << 16)
            | (UInt32(bytes[8]) << 8) | UInt32(bytes[9])
        let videoBytes = Array(bytes[10...])
        guard let videoId = String(bytes: videoBytes, encoding: .utf8), !videoId.isEmpty else { return nil }
        return (videoId, Date(timeIntervalSince1970: TimeInterval(unix)))
    }
}

extension URL {
    /// Returns this URL with `pot=<token>` appended, but ONLY for
    /// googlevideo hosts and only when no `pot` is present yet. Every
    /// other host, a missing/empty token, or an existing `pot` returns
    /// the URL unchanged, so non-YouTube downloads are untouched.
    func appendingPoToken(_ token: String?) -> URL {
        guard let token, !token.isEmpty, host?.hasSuffix("googlevideo.com") == true,
              var comps = URLComponents(url: self, resolvingAgainstBaseURL: false) else { return self }
        if comps.queryItems?.contains(where: { $0.name == "pot" }) == true { return self }
        comps.queryItems = (comps.queryItems ?? []) + [URLQueryItem(name: "pot", value: token)]
        return comps.url ?? self
    }
}
