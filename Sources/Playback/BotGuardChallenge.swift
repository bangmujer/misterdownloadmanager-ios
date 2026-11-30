import Foundation

/// A BotGuard attestation challenge, exactly as returned by the
/// Web Anti-Abuse `Create` RPC (both response shapes normalize here).
public struct BotGuardChallenge: Sendable, Equatable {
    public let messageId: String
    /// The interpreter JavaScript. May be empty when only
    /// `interpreterUrl` was supplied; the caller then fetches it.
    public let interpreterJavascript: String
    public let interpreterUrl: String?
    public let interpreterHash: String
    public let program: String
    public let globalName: String

    public init(
        messageId: String,
        interpreterJavascript: String,
        interpreterUrl: String?,
        interpreterHash: String,
        program: String,
        globalName: String
    ) {
        self.messageId = messageId
        self.interpreterJavascript = interpreterJavascript
        self.interpreterUrl = interpreterUrl
        self.interpreterHash = interpreterHash
        self.program = program
        self.globalName = globalName
    }

    func replacingInterpreterJavascript(_ script: String) -> BotGuardChallenge {
        BotGuardChallenge(
            messageId: messageId,
            interpreterJavascript: script,
            interpreterUrl: interpreterUrl,
            interpreterHash: interpreterHash,
            program: program,
            globalName: globalName
        )
    }
}

/// Parses `Create` responses. Pure functions, no networking, so the
/// shapes are unit-testable without a device or a live challenge.
public enum BotGuardChallengeParser {

    /// Parses a `Create` response body. Three shapes are handled:
    /// - `[{...}]`: a plain challenge object, used directly.
    /// - `["<messageId>", "<scrambled base64>"]`: descramble the
    ///   second element (base64-decode, add 97 to every byte with
    ///   wrapping overflow, UTF-8 decode) and parse the resulting
    ///   JSON array positionally.
    /// - `[["<messageId>", "<scrambled base64>", ...]]`: one extra
    ///   array nesting level, unwrapped once before the rules above.
    /// An unrecognized envelope logs a shape-only summary (kinds,
    /// counts, byte length — never values) so a device round can
    /// pin the real shape down.
    public static func parse(data: Data) throws -> BotGuardChallenge {
        let step = "Langkah 1 (challenge)"
        let top: Any
        do {
            top = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw PoTokenError.badResponse(step: step, detail: "body bukan JSON")
        }
        guard var array = top as? [Any], array.count >= 1 else {
            // Shape-only diagnostic: a 200 response with an
            // unrecognized envelope must leave a trace, or the next
            // device round cannot fix the parser. (Device, .200:
            // "bentuk respons tidak dikenal" with no HTTP line — the
            // Create call had returned 200.)
            MDMLog("[PO] \(step) bentuk tak dikenal: \(shapeDescription(of: top, bytes: data.count))")
            throw PoTokenError.badResponse(step: step, detail: "respons bukan array")
        }
        // Unwrap one extra nesting level, then apply the rules above;
        // anything else keeps its shape and falls through to the guards
        // below, whose shape log then tells the next round the truth.
        if array.count == 1, let nested = array.first as? [Any] {
            array = nested
        }
        guard array.count >= 1 else {
            MDMLog("[PO] \(step) bentuk tak dikenal: \(shapeDescription(of: top, bytes: data.count))")
            throw PoTokenError.badResponse(step: step, detail: "respons bukan array")
        }
        if let object = array.first as? [String: Any] {
            return try challengeFromObject(object, step: step)
        }
        guard array.count >= 2,
              let scrambled = array[1] as? String, !scrambled.isEmpty else {
            MDMLog("[PO] \(step) bentuk tak dikenal: \(shapeDescription(of: top, bytes: data.count))")
            throw PoTokenError.badResponse(step: step, detail: "bentuk respons tidak dikenal")
        }
        // The outer first element is the messageId when present, but
        // the server may send null there ([null, "<scrambled>"], seen
        // on device in .202, 108041 bytes): the id then lives at
        // index 0 of the descrambled positional array.
        let outerMessageId = (array[0] as? String) ?? ""
        let json = try descramble(scrambled)
        guard let jsonData = json.data(using: .utf8) else {
            throw PoTokenError.badResponse(step: step, detail: "hasil descramble bukan UTF-8")
        }
        let inner: Any
        do {
            inner = try JSONSerialization.jsonObject(with: jsonData, options: [])
        } catch {
            throw PoTokenError.badResponse(step: step, detail: "hasil descramble bukan JSON")
        }
        guard let fields = inner as? [Any], fields.count >= 6 else {
            throw PoTokenError.badResponse(step: step, detail: "array challenge kurang dari 6 elemen")
        }
        let messageId = outerMessageId.isEmpty ? (firstString(fields[0]) ?? "") : outerMessageId
        guard !messageId.isEmpty else {
            throw PoTokenError.badResponse(step: step, detail: "messageId kosong")
        }
        return try challengeFromPositional(fields, messageId: messageId, step: step)
    }

    /// Inverse of the scramble: base64-decode, add 97 to every byte
    /// (wrapping `&+`), decode as UTF-8.
    public static func descramble(_ base64: String) throws -> String {
        let step = "Langkah 1 (challenge descramble)"
        guard let data = Data(base64Encoded: base64, options: []) else {
            throw PoTokenError.badResponse(step: step, detail: "bukan base64 valid")
        }
        let unscrambled = Data(data.map { $0 &+ 97 })
        guard let json = String(data: unscrambled, encoding: .utf8) else {
            throw PoTokenError.badResponse(step: step, detail: "hasil descramble bukan UTF-8")
        }
        return json
    }

    // MARK: - Private parsing

    private static func challengeFromObject(_ object: [String: Any], step: String) throws -> BotGuardChallenge {
        func stringField(_ key: String, required: Bool = true) throws -> String {
            let raw = object[key]
            if let value = firstString(raw), !value.isEmpty { return value }
            if required {
                throw PoTokenError.badResponse(step: step, detail: "field \(key) kosong")
            }
            return ""
        }
        let url = try stringField("interpreterUrl", required: false)
        return BotGuardChallenge(
            messageId: try stringField("messageId"),
            interpreterJavascript: try stringField("interpreterJavascript", required: false),
            interpreterUrl: url.isEmpty ? nil : url,
            interpreterHash: try stringField("interpreterHash", required: false),
            program: try stringField("program"),
            globalName: try stringField("globalName")
        )
    }

    private static func challengeFromPositional(_ fields: [Any], messageId: String, step: String) throws -> BotGuardChallenge {
        func positional(_ index: Int, name: String, required: Bool = true) throws -> String {
            let value = firstString(fields[index])
            if let value, !value.isEmpty { return value }
            if required {
                throw PoTokenError.badResponse(step: step, detail: "elemen [\(index)] (\(name)) kosong")
            }
            return ""
        }
        // [0] messageId, [1] interpreterJavascript, [2] interpreterUrl,
        // [3] interpreterHash, [4] program, [5] globalName.
        let script = try positional(1, name: "interpreterJavascript", required: false)
        let url = try positional(2, name: "interpreterUrl", required: false)
        return BotGuardChallenge(
            messageId: messageId,
            interpreterJavascript: script,
            interpreterUrl: url.isEmpty ? nil : url,
            interpreterHash: try positional(3, name: "interpreterHash", required: false),
            program: try positional(4, name: "program"),
            globalName: try positional(5, name: "globalName")
        )
    }

    /// Structural summary of a decoded JSON value for diagnostics:
    /// container kinds, element counts and byte length only — never
    /// values, so no challenge material lands in the log.
    private static func shapeDescription(of value: Any, bytes: Int) -> String {
        func describe(_ v: Any, depth: Int) -> String {
            if depth > 3 { return "…" }
            if let array = v as? [Any] {
                let head = array.prefix(3).map { describe($0, depth: depth + 1) }.joined(separator: ",")
                return "array(\(array.count))[\(head)]"
            }
            if v is [String: Any] { return "object" }
            if v is String { return "string" }
            if v is NSNumber { return "number" }
            if v is NSNull { return "null" }
            return "?"
        }
        return "\(describe(value, depth: 0)) bytes=\(bytes)"
    }

    /// A script field may arrive as a plain string or as an array
    /// whose first non-null string element is the value.
    private static func firstString(_ value: Any?) -> String? {
        if let string = value as? String { return string }
        if let array = value as? [Any] {
            for element in array {
                if let string = element as? String { return string }
            }
        }
        return nil
    }
}

/// The integrity-token response from the `GenerateIT` RPC.
public struct IntegrityToken: Sendable, Equatable {
    public let token: String
    public let estimatedTtlSecs: Double
    public let mintRefreshThreshold: Double
    public let websafeFallbackToken: String

    public init(token: String, estimatedTtlSecs: Double, mintRefreshThreshold: Double, websafeFallbackToken: String) {
        self.token = token
        self.estimatedTtlSecs = estimatedTtlSecs
        self.mintRefreshThreshold = mintRefreshThreshold
        self.websafeFallbackToken = websafeFallbackToken
    }
}

/// Minimal client for the Web Anti-Abuse RPC used by the PO-token
/// flow. Requests go through a private ephemeral session with its
/// own timeouts (no shared session, no cookies persisted); no token
/// is ever written to disk, and nothing here touches JSContext.
public struct WebAntiAbuseClient: Sendable {
    static let rpcBase = "https://jnn-pa.googleapis.com/$rpc/google.internal.waa.v1.Waa"

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    /// The API key specified for this flow. If WAA starts rejecting
    /// it, extract the current key from the player JavaScript
    /// instead of reusing a captured value.
    private static let apiKey = "AIzaSyDyT5W0Jh49F30Pqqtyfdf7pDLFKLJoAnw"

    /// An API key extracted from the current player script, when
    /// available. Nil falls back to the specified key below.
    private let apiKeyOverride: String?

    public init(apiKey: String? = nil) {
        self.apiKeyOverride = apiKey
    }

    /// The key actually sent: the extracted one when present, else
    /// the specified fallback.
    private var resolvedApiKey: String { apiKeyOverride ?? Self.apiKey }

    /// Langkah 1: fetch a BotGuard challenge. When the challenge
    /// carries no inline interpreter script but has an
    /// `interpreterUrl`, the script is fetched and filled in.
    /// The `Create` body is `[requestKey]` — the WebPo request key
    /// from the current player script. Sending the `/att/get`
    /// engagement type here made the server answer INVALID_ARGUMENT.
    public func createChallenge(requestKey: String) async throws -> BotGuardChallenge {
        let step = "Langkah 1 (challenge)"
        let data = try await post(path: "Create", body: [requestKey], step: step)
        var challenge = try BotGuardChallengeParser.parse(data: data)
        if challenge.interpreterJavascript.isEmpty, let urlString = challenge.interpreterUrl {
            let script = try await fetchInterpreterScript(urlString: urlString, step: step)
            challenge = challenge.replacingInterpreterJavascript(script)
        }
        return challenge
    }

    /// Langkah 5: trade a `botguardResponse` for an integrity token.
    /// `requestKey` is the WebPo request key from the current player
    /// script (the same value sent to `Create`).
    public func generateIntegrityToken(requestKey: String, botguardResponse: String) async throws -> IntegrityToken {
        let step = "Langkah 5 (GenerateIT)"
        let data = try await post(path: "GenerateIT", body: [requestKey, botguardResponse], step: step)
        let top: Any
        do {
            top = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw PoTokenError.badResponse(step: step, detail: "body bukan JSON")
        }
        guard let fields = top as? [Any], fields.count >= 4 else {
            throw PoTokenError.badResponse(step: step, detail: "respons bukan array 4 elemen")
        }
        guard let token = fields[0] as? String, !token.isEmpty else {
            throw PoTokenError.badResponse(step: step, detail: "integrityToken kosong")
        }
        func number(_ index: Int) -> Double {
            (fields[index] as? NSNumber)?.doubleValue ?? 0
        }
        return IntegrityToken(
            token: token,
            estimatedTtlSecs: number(1),
            mintRefreshThreshold: number(2),
            websafeFallbackToken: fields[3] as? String ?? ""
        )
    }

    // MARK: - Private transport

    private func post(path: String, body: [String], step: String) async throws -> Data {
        guard let url = URL(string: "\(Self.rpcBase)/\(path)") else {
            throw PoTokenError.badResponse(step: step, detail: "URL RPC tidak valid")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json+protobuf", forHTTPHeaderField: "content-type")
        request.setValue(resolvedApiKey, forHTTPHeaderField: "x-goog-api-key")
        request.setValue("grpc-web-javascript/0.1", forHTTPHeaderField: "x-user-agent")
        request.setValue("https://www.youtube.com", forHTTPHeaderField: "origin")
        request.setValue("https://www.youtube.com/", forHTTPHeaderField: "referer")
        do {
            request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [])
        } catch {
            throw PoTokenError.badResponse(step: step, detail: "body request tidak bisa di-encode")
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await Self.session.data(for: request)
        } catch let error as URLError {
            let host = url.host ?? "-"
            switch error.code {
            case .cannotFindHost, .dnsLookupFailed, .notConnectedToInternet,
                 .cannotConnectToHost, .networkConnectionLost, .timedOut:
                MDMLog("[PO] \(step) unreachable host=\(host) code=\(error.code.rawValue)")
                throw PoTokenError.unreachable(step: step, host: host)
            default:
                MDMLog("[PO] \(step) transport code=\(error.code.rawValue) host=\(host)")
                throw PoTokenError.badResponse(step: step, detail: "transport \(error.code.rawValue)")
            }
        }
        let httpResponse = response as? HTTPURLResponse
        guard httpResponse?.statusCode == 200 else {
            // Diagnostic only: Google error bodies name the rejection reason
            // (e.g. key validity). Non-200 responses only, truncated to 300
            // chars, newlines flattened — never logs tokens or request data.
            let raw = String(data: data.prefix(300), encoding: .utf8) ?? ""
            let snippet = raw
                .replacingOccurrences(of: "\r", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
            let status = httpResponse?.statusCode ?? -1
            MDMLog("[PO] \(step) HTTP \(status) body=\(snippet)")
            throw PoTokenError.badResponse(step: step, detail: "HTTP \(status) body=\(snippet)")
        }
        return data
    }

    private func fetchInterpreterScript(urlString: String, step: String) async throws -> String {
        var urlString = urlString
        if urlString.hasPrefix("//") { urlString = "https:" + urlString }
        guard let url = URL(string: urlString) else {
            throw PoTokenError.badResponse(step: step, detail: "interpreterUrl tidak valid")
        }
        let (data, response) = try await URLSession.shared.data(from: url)
        let httpResponse = response as? HTTPURLResponse
        guard httpResponse?.statusCode == 200 else {
            throw PoTokenError.badResponse(step: step, detail: "fetch interpreter HTTP \(httpResponse?.statusCode ?? -1)")
        }
        guard let script = String(data: data, encoding: .utf8), !script.isEmpty else {
            throw PoTokenError.badResponse(step: step, detail: "interpreter kosong")
        }
        return script
    }
}

/// Base64url helpers shared by the minter (standard base64 with
/// `+`/`/` replaced and padding stripped) and the cold-start token.
enum Base64URL {
    static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func decode(_ string: String) -> Data? {
        var base64 = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder != 0 { base64 += String(repeating: "=", count: 4 - remainder) }
        return Data(base64Encoded: base64, options: [])
    }
}
