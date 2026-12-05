import AVFoundation
import SwiftUI
import UIKit

/// Camera QR scanner for the start page scan button: point the camera
/// at a QR code; a URL opens in the current tab, other text lands in
/// the search field. Camera use is read-only — nothing is uploaded.
struct QRScannerView: View {
    var onCode: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var status: Status = .checking
    @State private var torchOn = false
    @State private var handled = false

    private enum Status { case checking, denied, unavailable, ready }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            switch status {
            case .ready:
                QRScannerPreview(torchOn: $torchOn, onCode: { code in
                    guard !handled else { return }
                    handled = true
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    dismiss()
                    DispatchQueue.main.async { onCode(code) }
                }, onError: {
                    status = .unavailable
                })
                .ignoresSafeArea()
                scanFrame
            case .denied:
                VStack(spacing: 14) {
                    Image(systemName: "camera.fill").font(.largeTitle).foregroundStyle(.white)
                    Text("Akses kamera ditolak.")
                        .font(.headline).foregroundStyle(.white)
                    Text("Aktifkan di Pengaturan → app ini → Kamera untuk memindai kode QR.")
                        .font(.subheadline).foregroundStyle(.white.opacity(0.8))
                        .multilineTextAlignment(.center)
                    Button("Buka Pengaturan") {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(32)
            case .unavailable:
                VStack(spacing: 14) {
                    Image(systemName: "camera.fill").font(.largeTitle).foregroundStyle(.white)
                    Text("Kamera tidak tersedia di perangkat ini.")
                        .font(.headline).foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                }
                .padding(32)
            case .checking:
                ProgressView().tint(.white)
            }
            VStack {
                HStack {
                    Button("Batal") { dismiss() }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(Color.black.opacity(0.45), in: Capsule())
                    Spacer()
                    Text("Pindai Kode QR")
                        .font(.headline).foregroundStyle(.white)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(Color.black.opacity(0.45), in: Capsule())
                    Spacer()
                    Button { torchOn.toggle() } label: {
                        Image(systemName: torchOn ? "bolt.fill" : "bolt.slash.fill")
                            .foregroundStyle(.white)
                            .frame(width: 40, height: 40)
                            .background(Color.black.opacity(0.45), in: Circle())
                    }
                    .opacity(status == .ready ? 1 : 0)
                    .disabled(status != .ready)
                }
                .padding(.horizontal, 16)
                Spacer()
                Text("Arahkan kamera ke kode QR. Link akan dibuka di tab ini.")
                    .font(.subheadline).foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(Color.black.opacity(0.45), in: Capsule())
                    .padding(.bottom, 32)
            }
        }
        .onAppear { checkPermission() }
    }

    /// The aiming frame: a dark scrim with a clear rounded-rect hole
    /// and a white outline, so the user knows where to hold the code.
    private var scanFrame: some View {
        ZStack {
            Color.black.opacity(0.5)
                .mask {
                    Rectangle()
                        .overlay {
                            RoundedRectangle(cornerRadius: 24)
                                .frame(width: 280, height: 280)
                                .blendMode(.destinationOut)
                        }
                        .compositingGroup()
                }
            RoundedRectangle(cornerRadius: 24)
                .stroke(Color.white, lineWidth: 2)
                .frame(width: 280, height: 280)
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }

    private func checkPermission() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            status = .ready
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                Task { @MainActor in status = granted ? .ready : .denied }
            }
        case .denied, .restricted:
            status = .denied
        @unknown default:
            status = .denied
        }
    }
}

/// Live camera preview that reports the first QR code it sees.
/// The session is built on a background queue and torn down when the
/// view leaves, so the camera never stays on after the sheet closes.
private struct QRScannerPreview: UIViewRepresentable {
    @Binding var torchOn: Bool
    var onCode: (String) -> Void
    var onError: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> QRPreviewView {
        let view = QRPreviewView()
        view.previewLayer.videoGravity = .resizeAspectFill
        context.coordinator.onCode = onCode
        view.onError = onError
        view.start(delegate: context.coordinator)
        return view
    }

    func updateUIView(_ view: QRPreviewView, context: Context) {
        view.setTorch(torchOn)
    }

    static func dismantleUIView(_ view: QRPreviewView, coordinator: Coordinator) {
        view.stop()
    }

    final class Coordinator: NSObject, AVCaptureMetadataOutputObjectsDelegate {
        var onCode: ((String) -> Void)?
        private var didHandle = false

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject], from connection: AVCaptureConnection) {
            guard !didHandle else { return }
            guard let obj = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
                  let code = obj.stringValue, !code.isEmpty else { return }
            didHandle = true
            onCode?(code)
        }
    }
}

private final class QRPreviewView: UIView {
    private let session = AVCaptureSession()
    private var device: AVCaptureDevice?
    private var didFail = false
    var onError: (() -> Void)?

    var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }

    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }

    func start(delegate: AVCaptureMetadataOutputObjectsDelegate) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
                  let input = try? AVCaptureDeviceInput(device: device),
                  session.canAddInput(input) else {
                DispatchQueue.main.async { [weak self] in self?.fail() }
                return
            }
            session.beginConfiguration()
            session.addInput(input)
            let output = AVCaptureMetadataOutput()
            guard session.canAddOutput(output) else {
                session.commitConfiguration()
                DispatchQueue.main.async { [weak self] in self?.fail() }
                return
            }
            session.addOutput(output)
            output.setMetadataObjectsDelegate(delegate, queue: .main)
            output.metadataObjectTypes = [.qr]
            session.commitConfiguration()
            self.device = device
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.previewLayer.session = self.session
            }
            session.startRunning()
        }
    }

    func stop() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.session.stopRunning()
        }
    }

    func setTorch(_ on: Bool) {
        guard let device, device.hasTorch else { return }
        do {
            try device.lockForConfiguration()
            device.torchMode = on ? .on : .off
            device.unlockForConfiguration()
        } catch {
            // Torch unavailable on this device; scanning still works.
        }
    }

    private func fail() {
        guard !didFail else { return }
        didFail = true
        onError?()
    }
}
