import Foundation

/// Errors from the YouTube PO-token (Proof of Origin) flow.
///
/// Every case names the step that failed, so a failure in the
/// diagnostic log always says where the protocol broke. Errors are
/// never swallowed: a failed mint or attestation surfaces as one of
/// these cases (after being recorded in the diagnostic log).
public enum PoTokenError: LocalizedError, Equatable {
    /// The BotGuard VM object (`window[globalName]`) was missing, or
    /// it has no `a` method, after the interpreter script was run.
    case vmUnavailable(step: String)
    /// The snapshot step did not return a usable `botguardResponse`.
    case noSnapshot(step: String)
    /// The minter factory did not produce a mint function.
    case noMinter(step: String)
    /// An RPC or mint response did not match the expected shape.
    case badResponse(step: String, detail: String)
    /// An attestation or mint step exceeded its time budget.
    case timeout(step: String)
    /// No valid attestation exists (yet) for the requested step.
    case notAttested(step: String)
    /// Host RPC tidak bisa dijangkau (DNS, filter, offline).
    case unreachable(step: String, host: String)

    /// Nama langkah mentah tanpa detail, untuk log dan cooldown.
    var stepName: String {
        switch self {
        case .vmUnavailable(let step), .noSnapshot(let step), .noMinter(let step),
             .timeout(let step), .notAttested(let step):
            return step
        case .badResponse(let step, _):
            return step
        case .unreachable(let step, _):
            return step
        }
    }

    public var errorDescription: String? {
        switch self {
        case .vmUnavailable(let step):
            return "PO token gagal di \(step): runtime BotGuard (window[globalName].a) tidak tersedia setelah interpreter dimuat."
        case .noSnapshot(let step):
            return "PO token gagal di \(step): snapshot BotGuard tidak mengembalikan botguardResponse."
        case .noMinter(let step):
            return "PO token gagal di \(step): factory minter tidak menghasilkan fungsi mint."
        case .badResponse(let step, let detail):
            return "PO token gagal di \(step): respons tidak sesuai protokol (\(detail))."
        case .timeout(let step):
            return "PO token gagal di \(step): waktu habis."
        case .notAttested(let step):
            return "PO token gagal di \(step): belum ada attestation yang valid."
        case .unreachable(let step, let host):
            return "PO token gagal di \(step): host \(host) tidak terjangkau (DNS/jaringan)."
        }
    }
}
