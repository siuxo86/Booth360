import AVFoundation
import SwiftUI

extension Notification.Name {
    static let boothCameraReconfigured = Notification.Name("boothCameraReconfigured")
}

extension AVCaptureConnection {
    func setPortrait() {
        if #available(iOS 17.0, *) {
            if isVideoRotationAngleSupported(90) { videoRotationAngle = 90 }
        } else if isVideoOrientationSupported {
            videoOrientation = .portrait
        }
    }
}

/// Gestisce la fotocamera posteriore e la registrazione ad alto frame rate (fino a 240 fps)
final class CameraService: NSObject, ObservableObject, AVCaptureFileOutputRecordingDelegate {
    let session = AVCaptureSession()

    @Published var authorized = false
    @Published var activeFPS = 0
    @Published var isRecording = false
    @Published var errorText: String?

    private let movieOutput = AVCaptureMovieFileOutput()
    private let queue = DispatchQueue(label: "booth.camera")
    private var device: AVCaptureDevice?
    private var completion: ((Result<URL, Error>) -> Void)?

    // MARK: - Avvio

    func requestAndConfigure(targetFPS: Int, front: Bool) {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configure(targetFPS, front: front)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { ok in
                if ok {
                    self.configure(targetFPS, front: front)
                } else {
                    DispatchQueue.main.async { self.errorText = "Permesso fotocamera negato" }
                }
            }
        default:
            DispatchQueue.main.async {
                self.errorText = "Permesso fotocamera negato: abilitalo in Impostazioni > Booth360"
            }
        }
    }

    private var currentPosition: AVCaptureDevice.Position = .unspecified

    private func configure(_ targetFPS: Int, front: Bool) {
        queue.async {
            let position: AVCaptureDevice.Position = front ? .front : .back
            if self.session.inputs.isEmpty || self.currentPosition != position {
                guard let dev = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position),
                      let input = try? AVCaptureDeviceInput(device: dev) else {
                    DispatchQueue.main.async { self.errorText = "Fotocamera non disponibile" }
                    return
                }
                self.session.beginConfiguration()
                for old in self.session.inputs { self.session.removeInput(old) }
                guard self.session.canAddInput(input) else {
                    self.session.commitConfiguration()
                    DispatchQueue.main.async { self.errorText = "Fotocamera non disponibile" }
                    return
                }
                self.session.addInput(input)
                self.device = dev
                self.currentPosition = position
                if self.session.canAddOutput(self.movieOutput) {
                    self.session.addOutput(self.movieOutput)
                }
                self.session.commitConfiguration()
            }
            self.applyFormat(targetFPS)
            if !self.session.isRunning { self.session.startRunning() }
            DispatchQueue.main.async {
                self.authorized = true
                self.errorText = nil
                NotificationCenter.default.post(name: .boothCameraReconfigured, object: nil)
            }
        }
    }

    func setTargetFPS(_ fps: Int) {
        queue.async { self.applyFormat(fps) }
    }

    /// Torcia (solo fotocamera posteriore)
    func setTorch(_ on: Bool) {
        queue.async {
            guard let dev = self.device, dev.hasTorch else { return }
            do {
                try dev.lockForConfiguration()
                dev.torchMode = on ? .on : .off
                dev.unlockForConfiguration()
            } catch {}
        }
    }

    func setZoom(_ factor: Double) {
        queue.async {
            guard let dev = self.device else { return }
            let maxZoom = min(Double(dev.activeFormat.videoMaxZoomFactor), 4)
            let zoom = max(1, min(factor, maxZoom))
            do {
                try dev.lockForConfiguration()
                dev.videoZoomFactor = CGFloat(zoom)
                dev.unlockForConfiguration()
            } catch {}
        }
    }

    /// Sceglie il formato 1080p (o 720p) che supporta i fps richiesti, altrimenti il massimo disponibile
    private func applyFormat(_ target: Int) {
        guard let dev = device else { return }

        func maxFPS(_ f: AVCaptureDevice.Format) -> Double {
            f.videoSupportedFrameRateRanges.map { $0.maxFrameRate }.max() ?? 0
        }
        func width(_ f: AVCaptureDevice.Format) -> Int32 {
            CMVideoFormatDescriptionGetDimensions(f.formatDescription).width
        }
        func is8bit(_ f: AVCaptureDevice.Format) -> Bool {
            CMFormatDescriptionGetMediaSubType(f.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        }

        let usable = dev.formats.filter { width($0) >= 1280 && width($0) <= 1920 }
        let sdr = usable.filter(is8bit)
        let pool = sdr.isEmpty ? usable : sdr
        let supporting = pool.filter { maxFPS($0) >= Double(target) }

        guard let format = supporting.max(by: { width($0) < width($1) })
                ?? pool.max(by: { maxFPS($0) < maxFPS($1) }) else { return }

        let fps = Int(min(Double(target), maxFPS(format)).rounded())

        do {
            try dev.lockForConfiguration()
            dev.activeFormat = format
            dev.videoZoomFactor = 1
            let duration = CMTime(value: 1, timescale: CMTimeScale(fps))
            dev.activeVideoMinFrameDuration = duration
            dev.activeVideoMaxFrameDuration = duration
            dev.unlockForConfiguration()
            DispatchQueue.main.async { self.activeFPS = fps }
        } catch {
            DispatchQueue.main.async { self.errorText = "Impossibile impostare il formato video" }
        }
    }

    // MARK: - Registrazione

    func startRecording(completion: @escaping (Result<URL, Error>) -> Void) {
        queue.async {
            guard !self.movieOutput.isRecording, let conn = self.movieOutput.connection(with: .video) else {
                completion(.failure(NSError(domain: "Booth360", code: 1,
                                            userInfo: [NSLocalizedDescriptionKey: "La fotocamera non è pronta"])))
                return
            }
            if #available(iOS 17.0, *), let dev = self.device {
                let rc = AVCaptureDevice.RotationCoordinator(device: dev, previewLayer: nil)
                let angle = rc.videoRotationAngleForHorizonLevelCapture
                if conn.isVideoRotationAngleSupported(angle) { conn.videoRotationAngle = angle } else { conn.setPortrait() }
            } else {
                conn.setPortrait()
            }
            if conn.isVideoStabilizationSupported {
                conn.preferredVideoStabilizationMode = .off   // telefono fisso sul braccio: niente crop
            }
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("rec-\(UUID().uuidString).mov")
            self.completion = completion
            self.movieOutput.startRecording(to: url, recordingDelegate: self)
            DispatchQueue.main.async { self.isRecording = true }
        }
    }

    func stopRecording() {
        queue.async {
            if self.movieOutput.isRecording { self.movieOutput.stopRecording() }
        }
    }

    func fileOutput(_ output: AVCaptureFileOutput,
                    didFinishRecordingTo outputFileURL: URL,
                    from connections: [AVCaptureConnection],
                    error: Error?) {
        DispatchQueue.main.async { self.isRecording = false }
        // Alcuni "errori" indicano comunque un file valido
        let finishedOK = (error as NSError?)?.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool ?? (error == nil)
        let done = completion
        completion = nil
        if finishedOK {
            done?(.success(outputFileURL))
        } else {
            done?(.failure(error ?? NSError(domain: "Booth360", code: 2)))
        }
    }
}

// MARK: - Anteprima

struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.attach(session)
        view.previewLayer.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {
        uiView.applyRotation()
    }
}

final class PreviewView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    private var observers: [NSObjectProtocol] = []

    func attach(_ session: AVCaptureSession) {
        previewLayer.session = session
        // Ogni volta che la camera cambia (frontale/posteriore) la connessione viene ricreata: riapplica il verticale
        for name in [Notification.Name.boothCameraReconfigured, .AVCaptureSessionDidStartRunning] {
            let o = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.applyRotation()
            }
            observers.append(o)
        }
        // Ricontrolla l'orientamento ogni mezzo secondo (la connessione cambia con la camera frontale/posteriore)
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.applyRotation()
        }
    }

    private var timer: Timer?
    private var coordinator: AnyObject?
    private weak var coordinatorDevice: AVCaptureDevice?

    func applyRotation() {
        guard let conn = previewLayer.connection else { return }
        if #available(iOS 17.0, *) {
            guard let dev = (previewLayer.session?.inputs.first as? AVCaptureDeviceInput)?.device else {
                conn.setPortrait()
                return
            }
            if coordinatorDevice !== dev {
                coordinator = AVCaptureDevice.RotationCoordinator(device: dev, previewLayer: previewLayer)
                coordinatorDevice = dev
            }
            if let rc = coordinator as? AVCaptureDevice.RotationCoordinator {
                let angle = rc.videoRotationAngleForHorizonLevelPreview
                if conn.isVideoRotationAngleSupported(angle) { conn.videoRotationAngle = angle }
            }
        } else {
            conn.setPortrait()
        }
    }

    deinit {
        timer?.invalidate()
        observers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        applyRotation()
    }
}
