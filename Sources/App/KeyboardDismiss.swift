import UIKit
import WebKit

/// App-wide "tap empty space hides the keyboard".
///
/// One tap recognizer on the key window covers every tab AND every
/// sheet — a SwiftUI ancestor gesture cannot see inside a sheet, so
/// per-screen gestures alone could never be app-wide. The recognizer
/// never swallows touches (`cancelsTouchesInView = false`) and never
/// fires for taps on controls, text inputs, or web pages (those keep
/// their own behaviour; the browser's page layer clears its address
/// focus with its own scoped gesture instead). Taps anywhere else —
/// empty list space, blank page areas, card backgrounds — resign the
/// first responder, which also drops every SwiftUI @FocusState.
final class KeyboardDismissTap: NSObject, UIGestureRecognizerDelegate {
    private static var installed = false
    private static let shared = KeyboardDismissTap()

    static func installOnce() {
        guard !installed else { return }
        guard let window = UIApplication.shared.connectedScenes
            .compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first else { return }
        installed = true
        let tap = UITapGestureRecognizer(target: shared, action: #selector(handleTap))
        tap.cancelsTouchesInView = false
        tap.delegate = shared
        window.addGestureRecognizer(tap)
    }

    @objc private func handleTap() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        // Taps on anything the user interacts with keep their own
        // behaviour: buttons and switches (UIControl), text inputs
        // (UITextField is a UIControl; UITextView is not), and the
        // whole web page (WKWebView handles its own form fields).
        var view: UIView? = touch.view
        while let current = view {
            if current is UIControl || current is UITextView || current is WKWebView { return false }
            view = current.superview
        }
        return true
    }
}
