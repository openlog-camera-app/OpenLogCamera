import Foundation
import AVFoundation
import UIKit
import Photos
import QuartzCore

enum Resolution: String, CaseIterable, Identifiable { case uhd = "4K UHD", fhd = "Full HD"
    var id: String { rawValue }
    var size: (Int, Int) { self == .uhd ? (3840, 2160) : (1920, 1080) } }
enum MonitorMode: String, CaseIterable, Identifiable { case flat = "OpenLog flat", rec709 = "Rec.709", hlg = "HLG native", lut = "LUT"
    var id: String { rawValue } }

struct CameraConfig: Equatable {
    var resolution: Resolution = .uhd
    var fps: Int = 25
    var profile: RecordingProfile = .openLog
    var bitrateMbps: Int = 100
    var cameraID: String? = nil
}

final class CameraEngine: NSObject, ObservableObject {
    // MARK: published state (main thread)
    @Published var config = CameraConfig()
    @Published var applied = "Not configured"             // actual applied configuration text
    @Published var configNotes: [String] = []              // explicit reasons for any deviation from requested config
    @Published var available: [String: Bool] = [:]
    @Published var cameras: [AVCaptureDevice] = []
    @Published var authStatus = "Requesting permissions"
    @Published var isRecording = false
    @Published var recordSeconds: Double = 0
    @Published var errorMessage: String?
    @Published var iso: Float = 0
    @Published var shutterText = "-"
    @Published var wbText = "-"
    @Published var lensPos: Float = 0
    @Published var dropped = 0
    @Published var thermal = "Nominal"
    @Published var audioPeakDB: Float = -160
    @Published var audioAvgDB: Float = -160
    @Published var freeGB = 0.0
    @Published var remainingMinutes = 0.0
    @Published var hist: [UInt32] = []
    @Published var wave: [UInt32] = []
    @Published var monitor: MonitorMode = .flat { didSet { updateLayerColorSpace() } }
    @Published var selectedLUT: LUTEntry? { didSet { loadSelectedLUT() } }
    @Published var zebra = false
    @Published var peaking = false
    @Published var falseColor = false
    @Published var showHist = true
    @Published var showWave = false
    @Published var grid = false
    @Published var zebraLevel: Float = 0.90
    @Published var monitoringSuspended = false             // set automatically when overloaded
    @Published var lastFile: URL?
    // manual controls
    @Published var manualExposure = false
    @Published var shutterAngle: Double = 180
    @Published var manualISO: Float = 100
    @Published var expBias: Float = 0
    @Published var aeLock = false
    @Published var manualFocus = false
    @Published var focusLock = false
    @Published var manualLens: Float = 0.5
    @Published var manualWB = false
    @Published var wbTemp: Float = 5600
    @Published var wbTint: Float = 0
    @Published var wbLock = false
    @Published var stabilization = "off"
    @Published var micInputs: [String] = []
    @Published var rawFormatDump = ""

    let session = AVCaptureSession()
    let pipeline = MetalPipeline()
    let recorder = Recorder()
    let lutStore: LUTStore
    weak var previewLayer: CAMetalLayer?
    private let sessionQueue = DispatchQueue(label: "openlog.session")
    private let videoQueue = DispatchQueue(label: "openlog.video", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "openlog.audio")
    private let gpuRecordQueue = DispatchQueue(label: "openlog.gpuRecord", qos: .userInteractive)
    private let previewQueue = DispatchQueue(label: "openlog.preview")
    private let videoOutput = AVCaptureVideoDataOutput()
    private let audioOutput = AVCaptureAudioDataOutput()
    private var device: AVCaptureDevice?
    private var videoInput: AVCaptureDeviceInput?
    private var audioInput: AVCaptureDeviceInput?
    private var recordInflight = DispatchSemaphore(value: 3)
    private var previewInflight = DispatchSemaphore(value: 1)
    private var droppedCount = 0
    private var frameCounter = 0
    private var recording = false   // read on video queue
    private var recProfile: RecordingProfile = .openLog
    private var rot: UInt32 = 1
    private var monParams = PreviewParams()
    private var timer: Timer?
    private var recStart: Date?
    private var lastPublish = CACurrentMediaTime()
    private var bgTask: UIBackgroundTaskIdentifier = .invalid
    private var srcKind: UInt32 = 0

    init(lutStore: LUTStore) {
        self.lutStore = lutStore
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(thermalChanged), name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(memoryWarning), name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(sessionInterrupted(_:)), name: AVCaptureSession.wasInterruptedNotification, object: session)
        NotificationCenter.default.addObserver(self, selector: #selector(sessionRuntimeError(_:)), name: AVCaptureSession.runtimeErrorNotification, object: session)
        NotificationCenter.default.addObserver(self, selector: #selector(audioInterrupted(_:)), name: AVAudioSession.interruptionNotification, object: nil)
        recorder.onFailure = { [weak self] msg in DispatchQueue.main.async { self?.recordingFailed(msg) } }
        thermalChanged()
    }

    // MARK: permissions + setup
    func start() {
        requestAccess(.video) { [weak self] camOK in
            guard let self else { return }
            guard camOK else { DispatchQueue.main.async { self.authStatus = "Camera access denied. Enable it in Settings > OpenLog Camera." }; return }
            self.requestAccess(.audio) { micOK in
                DispatchQueue.main.async { self.authStatus = micOK ? "Ready" : "Microphone denied: recording video without audio." }
                self.sessionQueue.async { self.configureSession(audio: micOK) }
            }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in self?.tick() }
    }
    private func requestAccess(_ t: AVMediaType, _ done: @escaping (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: t) {
        case .authorized: done(true)
        case .notDetermined: AVCaptureDevice.requestAccess(for: t, completionHandler: done)
        default: done(false)
        }
    }

    private func configureSession(audio: Bool) {
        let disc = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .builtInUltraWideCamera, .builtInTelephotoCamera], mediaType: .video, position: .back)
        var devs = disc.devices
        if let front = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front) { devs.append(front) }
        let main = devs.first(where: { $0.deviceType == .builtInWideAngleCamera && $0.position == .back }) ?? devs.first
        DispatchQueue.main.async { self.cameras = devs; if self.config.cameraID == nil { self.config.cameraID = main?.uniqueID } }
        session.beginConfiguration()
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.setSampleBufferDelegate(self, queue: videoQueue)
        if session.canAddOutput(videoOutput) { session.addOutput(videoOutput) }
        if audio, let mic = AVCaptureDevice.default(for: .audio), let mi = try? AVCaptureDeviceInput(device: mic), session.canAddInput(mi) {
            session.addInput(mi); audioInput = mi
            audioOutput.setSampleBufferDelegate(self, queue: audioQueue)
            if session.canAddOutput(audioOutput) { session.addOutput(audioOutput) }
        }
        session.commitConfiguration()
        let inputs = AVAudioSession.sharedInstance().availableInputs?.map { $0.portName } ?? []
        DispatchQueue.main.async { self.micInputs = inputs }
        if let main { applyConfiguration(cameraID: main.uniqueID, requested: config) }
        session.startRunning()
        DispatchQueue.main.async { self.dumpFormats(devs) }
    }

    // MARK: configuration (no silent downgrade: every deviation is reported in configNotes)
    func apply(_ new: CameraConfig) {
        guard !isRecording else { errorMessage = "Stop recording before changing the configuration."; return }
        sessionQueue.async { self.applyConfiguration(cameraID: new.cameraID ?? self.device?.uniqueID ?? "", requested: new) }
    }

    private func findFormat(_ dev: AVCaptureDevice, _ c: CameraConfig) -> (AVCaptureDevice.Format?, String?) {
        let (w, h) = c.resolution.size
        var reasons: [String] = []
        let wantTen = c.profile.isTenBit
        let cands = dev.formats.filter { f in
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            guard Int(d.width) == w, Int(d.height) == h else { return false }
            guard f.videoSupportedFrameRateRanges.contains(where: { Double(c.fps) >= $0.minFrameRate && Double(c.fps) <= $0.maxFrameRate }) else { return false }
            let sub = CMFormatDescriptionGetMediaSubType(f.formatDescription)
            let ten = sub == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || sub == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
            if wantTen && !ten { return false }
            if !wantTen && ten { return false }
            switch c.profile {
            case .openLog, .nativeHLG: return f.supportedColorSpaces.contains(.HLG_BT2020)
            case .appleLog: return f.supportedColorSpaces.contains(.appleLog)
            case .sdr: return f.supportedColorSpaces.contains(.sRGB)
            }
        }
        if cands.isEmpty { reasons.append("No \(c.resolution.rawValue) \(c.fps) fps format with \(c.profile.rawValue) support on this camera") }
        // prefer binned/non-HDR-video-unneeded formats with max stabilization support and highest max ISO range stability: pick the first by max resolution of photo too
        let best = cands.sorted { ($0.isVideoBinned ? 0 : 1, $0.maxISO) > ($1.isVideoBinned ? 0 : 1, $1.maxISO) }.first
        return (best, reasons.first)
    }

    private func applyConfiguration(cameraID: String, requested: CameraConfig) {
        guard let dev = AVCaptureDevice(uniqueID: cameraID) else { return }
        var notes: [String] = []
        var cfg = requested; cfg.cameraID = cameraID
        var (fmt, why) = findFormat(dev, cfg)
        if fmt == nil {
            // Highest-quality stable alternative, reported explicitly (never silent).
            let order: [(Resolution, Int, RecordingProfile)] = [(.uhd, 25, cfg.profile), (.uhd, 24, cfg.profile), (.uhd, 30, cfg.profile), (.fhd, cfg.fps, cfg.profile), (.fhd, 25, cfg.profile),
                                                                (.uhd, 25, .nativeHLG), (.uhd, 25, .sdr), (.fhd, 25, .sdr)]
            for o in order {
                var alt = cfg; alt.resolution = o.0; alt.fps = o.1; alt.profile = o.2
                if let f = findFormat(dev, alt).0 { notes.append("Requested \(requested.resolution.rawValue) \(requested.fps) fps \(requested.profile.rawValue) is unavailable: \(why ?? "unsupported"). Using \(alt.resolution.rawValue) \(alt.fps) fps \(alt.profile.rawValue) instead."); cfg = alt; fmt = f; break }
            }
        }
        guard let f = fmt else { DispatchQueue.main.async { self.errorMessage = "No supported capture format for this camera: \(why ?? "")" }; return }
        session.beginConfiguration()
        if let old = videoInput { session.removeInput(old) }
        do {
            let input = try AVCaptureDeviceInput(device: dev)
            guard session.canAddInput(input) else { throw NSError(domain: "OpenLog", code: 3, userInfo: [NSLocalizedDescriptionKey: "Session rejected camera input"]) }
            session.addInput(input); videoInput = input; device = dev
            try dev.lockForConfiguration()
            dev.activeFormat = f
            switch cfg.profile {
            case .openLog, .nativeHLG: dev.activeColorSpace = .HLG_BT2020
            case .appleLog: dev.activeColorSpace = .appleLog
            case .sdr: dev.activeColorSpace = .sRGB
            }
            let dur = CMTime(value: 1, timescale: CMTimeScale(cfg.fps))
            dev.activeVideoMinFrameDuration = dur; dev.activeVideoMaxFrameDuration = dur
            dev.unlockForConfiguration()
        } catch { session.commitConfiguration(); DispatchQueue.main.async { self.errorMessage = "Camera configuration failed: \(error.localizedDescription)" }; return }
        let pf = cfg.profile.isTenBit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: pf]
        session.commitConfiguration()
        srcKind = cfg.profile == .sdr ? 1 : (cfg.profile == .appleLog ? 2 : 0)
        let ad = dev.activeFormat; let d = CMVideoFormatDescriptionGetDimensions(ad.formatDescription)
        let actualFPS = 1.0 / CMTimeGetSeconds(dev.activeVideoMinFrameDuration)
        let text = "\(d.width)x\(d.height) @ \(String(format: "%.2f", actualFPS)) fps, \(cfg.profile.isTenBit ? "10-bit" : "8-bit") 4:2:0, HEVC \(cfg.profile.isTenBit ? "Main10" : "Main"), \(cfg.bitrateMbps) Mbps target, \(dev.activeColorSpace == .HLG_BT2020 ? "HLG BT.2020" : dev.activeColorSpace == .appleLog ? "Apple Log" : "sRGB/BT.709") capture"
        let stab = ad.isVideoStabilizationModeSupported(.cinematicExtended) ? "cinematic extended" : ad.isVideoStabilizationModeSupported(.cinematic) ? "cinematic" : ad.isVideoStabilizationModeSupported(.standard) ? "standard" : "none"
        DispatchQueue.main.async {
            self.config = cfg; self.applied = text; self.configNotes = notes
            self.stabilization = stab
            self.available = ["appleLog": dev.formats.contains { $0.supportedColorSpaces.contains(.appleLog) },
                              "hlg": dev.formats.contains { $0.supportedColorSpaces.contains(.HLG_BT2020) }]
            self.updateLayerColorSpace()
        }
        applyManualControls()
    }

    // MARK: manual controls (applied values read back from the device and displayed)
    func applyManualControls() {
        sessionQueue.async { [self] in
            guard let d = device else { return }
            do {
                try d.lockForConfiguration(); defer { d.unlockForConfiguration() }
                let fps = Double(config.fps)
                if manualExposure {
                    var dur = CMTime(seconds: (shutterAngle / 360.0) / fps, preferredTimescale: 1_000_000)
                    dur = CMTimeMaximum(d.activeFormat.minExposureDuration, CMTimeMinimum(d.activeFormat.maxExposureDuration, dur))
                    let isoV = min(max(manualISO, d.activeFormat.minISO), d.activeFormat.maxISO)
                    d.setExposureModeCustom(duration: dur, iso: isoV, completionHandler: nil)
                } else if aeLock, d.isExposureModeSupported(.locked) { d.exposureMode = .locked }
                else if d.isExposureModeSupported(.continuousAutoExposure) {
                    d.exposureMode = .continuousAutoExposure
                    d.setExposureTargetBias(min(max(expBias, d.minExposureTargetBias), d.maxExposureTargetBias), completionHandler: nil)
                }
                if manualFocus, d.isLockingFocusWithCustomLensPositionSupported { d.setFocusModeLocked(lensPosition: manualLens, completionHandler: nil) }
                else if focusLock, d.isFocusModeSupported(.locked) { d.focusMode = .locked }
                else if d.isFocusModeSupported(.continuousAutoFocus) { d.focusMode = .continuousAutoFocus }
                if manualWB {
                    let tt = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(temperature: wbTemp, tint: wbTint)
                    var g = d.deviceWhiteBalanceGains(for: tt)
                    let mx = d.maxWhiteBalanceGain
                    g.redGain = min(max(g.redGain, 1), mx); g.greenGain = min(max(g.greenGain, 1), mx); g.blueGain = min(max(g.blueGain, 1), mx)
                    d.setWhiteBalanceModeLocked(with: g, completionHandler: nil)
                } else if wbLock, d.isWhiteBalanceModeSupported(.locked) { d.whiteBalanceMode = .locked }
                else if d.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { d.whiteBalanceMode = .continuousAutoWhiteBalance }
            } catch { DispatchQueue.main.async { self.errorMessage = "Control error: \(error.localizedDescription)" } }
        }
    }
    var isoRange: ClosedRange<Float> { let f = device?.activeFormat; return (f?.minISO ?? 50)...max(f?.maxISO ?? 50, (f?.minISO ?? 50) + 1) }
    var hasManualFocus: Bool { device?.isLockingFocusWithCustomLensPositionSupported ?? false }
    var hasManualExposure: Bool { device?.isExposureModeSupported(.custom) ?? false }

    // MARK: recording
    func toggleRecording() { isRecording ? stopRecording() : startRecording() }

    func startRecording() {
        guard authStatus != "Requesting permissions" else { return }
        guard Storage.freeBytes() > 2_000_000_000 else { errorMessage = "Not enough free storage to start recording (need at least 2 GB)."; return }
        guard let dev = device else { errorMessage = "Camera not ready."; return }
        let d = CMVideoFormatDescriptionGetDimensions(dev.activeFormat.formatDescription)
        let prof = config.profile
        let url = Storage.newFileURL(profile: prof)
        let audioSettings = audioInput != nil ? audioOutput.recommendedAudioSettingsForAssetWriter(writingTo: .mov) as? [String: Any] : nil
        let o = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.interfaceOrientation }.first ?? .portrait
        let transform: CGAffineTransform = { switch o { case .portrait: return CGAffineTransform(rotationAngle: .pi / 2)
            case .portraitUpsideDown: return CGAffineTransform(rotationAngle: -.pi / 2)
            case .landscapeLeft: return CGAffineTransform(rotationAngle: .pi); default: return .identity } }()
        do {
            try recorder.start(RecorderSettings(url: url, width: Int(d.width), height: Int(d.height), fps: config.fps, bitrate: config.bitrateMbps * 1_000_000,
                                                profile: prof, transform: transform, audioSettings: audioSettings))
        } catch { errorMessage = "Cannot start recording: \(error.localizedDescription)"; return }
        droppedCount = 0; dropped = 0; recProfile = prof
        bgTask = UIApplication.shared.beginBackgroundTask { }
        videoQueue.async { self.recording = true }
        recStart = Date(); isRecording = true; recordSeconds = 0
    }

    func stopRecording(reason: String? = nil) {
        guard isRecording else { return }
        isRecording = false
        videoQueue.async { self.recording = false }
        let rejected = recorder.framesRejected
        recorder.stop { [weak self] url, err in
            DispatchQueue.main.async {
                guard let self else { return }
                if let err { self.errorMessage = err } else if let url { self.lastFile = url }
                if let reason { self.errorMessage = (self.errorMessage.map { $0 + " " } ?? "") + reason }
                if rejected > 0 { self.droppedCount += rejected }
                if self.bgTask != .invalid { UIApplication.shared.endBackgroundTask(self.bgTask); self.bgTask = .invalid }
            }
        }
    }
    private func recordingFailed(_ msg: String) { errorMessage = "Recording failed: \(msg)"; stopRecording() }

    // MARK: system events
    @objc private func thermalChanged() {
        let s = ProcessInfo.processInfo.thermalState
        DispatchQueue.main.async {
            self.thermal = ["Nominal", "Fair", "Serious", "Critical"][s.rawValue]
            if s.rawValue >= 2 { self.monitoringSuspended = true }          // reduce optional monitoring first
            if s == .critical, self.isRecording { self.stopRecording(reason: "Stopped at critical thermal state to protect the file.") }
        }
    }
    @objc private func memoryWarning() { DispatchQueue.main.async { self.monitoringSuspended = true; self.errorMessage = "Memory pressure: monitoring tools disabled to protect recording." } }
    @objc private func sessionInterrupted(_ n: Notification) { DispatchQueue.main.async { if self.isRecording { self.stopRecording(reason: "Capture was interrupted by the system; the recording was finalized.") } } }
    @objc private func sessionRuntimeError(_ n: Notification) {
        let e = (n.userInfo?[AVCaptureSessionErrorKey] as? NSError)?.localizedDescription ?? "unknown"
        DispatchQueue.main.async { self.errorMessage = "Capture session error: \(e)"; if self.isRecording { self.stopRecording() } }
        sessionQueue.async { self.session.startRunning() }
    }
    @objc private func audioInterrupted(_ n: Notification) {
        guard (n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) == AVAudioSession.InterruptionType.began.rawValue else { return }
        DispatchQueue.main.async { if self.isRecording { self.errorMessage = "Audio was interrupted; video continues, audio may have a gap." } }
    }

    func updateRotation(_ o: UIInterfaceOrientation) {
        rot = { switch o { case .portrait: return 1; case .landscapeRight: return 0; case .portraitUpsideDown: return 3; default: return 2 } }()
    }
    func updateLayerColorSpace() {
        let name: CFString
        if srcKind == 1 { name = CGColorSpace.itur_709 }
        else {
            switch monitor {
            case .flat: name = CGColorSpace.itur_2020
            case .rec709: name = CGColorSpace.itur_709
            case .hlg: name = CGColorSpace.itur_2100_HLG
            case .lut: name = (selectedLUT?.name.contains("HLG") ?? false) ? CGColorSpace.itur_2100_HLG : (selectedLUT?.name.contains("Linear") ?? false) ? CGColorSpace.itur_2020 : CGColorSpace.itur_709
            }
        }
        previewLayer?.colorspace = CGColorSpace(name: name)
        previewLayer?.wantsExtendedDynamicRangeContent = (name == CGColorSpace.itur_2100_HLG)
    }
    private func loadSelectedLUT() {
        guard let e = selectedLUT else { pipeline?.setLUT(nil); return }
        DispatchQueue.global().async {
            do { let lut = try LUTParser.parse(data: Data(contentsOf: e.url), fallbackTitle: e.name); self.pipeline?.setLUT(lut) }
            catch { DispatchQueue.main.async { self.errorMessage = "LUT failed to load: \(error.localizedDescription)"; self.selectedLUT = nil } }
        }
    }

    // MARK: 5 Hz UI refresh from real device/system state
    private func tick() {
        if isRecording, let s = recStart {
            recordSeconds = Date().timeIntervalSince(s)
            let free = Storage.freeBytes()
            if free < 300_000_000 { stopRecording(reason: "Stopped: storage nearly full.") }
        }
        let free = Storage.freeBytes(); freeGB = Double(free) / 1e9
        let bps = Double(config.bitrateMbps) * 1e6 / 8 + 24_000
        remainingMinutes = Double(free) / bps / 60
        dropped = droppedCount
        if let d = device {
            iso = d.iso
            let s = CMTimeGetSeconds(d.exposureDuration)
            shutterText = s > 0 ? "1/\(Int((1 / s).rounded())) (\(Int((s * Double(config.fps) * 360).rounded()))°)" : "-"
            let tt = d.temperatureAndTintValues(for: d.deviceWhiteBalanceGains)
            wbText = "\(Int(tt.temperature))K \(Int(tt.tint)>=0 ? "+" : "")\(Int(tt.tint))"
            lensPos = d.lensPosition
        }
        if let ch = audioOutput.connection(with: .audio)?.audioChannels, !ch.isEmpty {
            audioAvgDB = ch.map { $0.averagePowerLevel }.max() ?? -160; audioPeakDB = ch.map { $0.peakHoldLevel }.max() ?? -160
        }
        // Overload policy: drop optional monitoring before touching the recording.
        if isRecording, droppedCount > 3, !monitoringSuspended { monitoringSuspended = true; errorMessage = "Frames were dropped: optional monitoring was disabled. If drops continue, this configuration cannot be sustained on this device." }
    }

    private func dumpFormats(_ devs: [AVCaptureDevice]) { rawFormatDump = Diagnostics.report(devices: devs, engine: self) }
}

extension CameraEngine: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === audioOutput { if recording { recorder.appendAudio(sb) }; return }
        guard let pb = CMSampleBufferGetImageBuffer(sb), let pipeline else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sb)
        frameCounter += 1
        // 1) recording path has priority
        if recording {
            if recProfile == .openLog {
                guard recordInflight.wait(timeout: .now()) == .success else { droppedCount += 1; return }
                let prof = recProfile
                gpuRecordQueue.async { [self] in
                    defer { recordInflight.signal() }
                    guard prof == .openLog, let out = recorder.makeBuffer() else { droppedCount += 1; return }
                    guard let (cb, holders) = pipeline.encodeRecord(src: pb, dst: out) else { DispatchQueue.main.async { self.recordingFailed("GPU pipeline error") }; return }
                    cb.waitUntilCompleted()
                    _ = holders
                    if cb.status != .completed { DispatchQueue.main.async { self.recordingFailed("GPU error: \(cb.error?.localizedDescription ?? "unknown")") }; return }
                    // Explicit tags on the output buffer: BT.2020 primaries + matrix; transfer function deliberately NOT tagged.
                    CVBufferSetAttachment(out, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
                    CVBufferSetAttachment(out, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
                    CVBufferRemoveAttachment(out, kCVImageBufferTransferFunctionKey)
                    if !recorder.appendVideo(out, pts: pts) { droppedCount += 1 }
                }
            } else {
                if !recorder.appendVideo(pb, pts: pts) { droppedCount += 1 }
            }
        }
        // 2) preview/monitoring: lowest priority, skipped when busy or suspended
        guard let layer = previewLayer, previewInflight.wait(timeout: .now()) == .success else { return }
        if monitoringSuspended && frameCounter % 4 != 0 { previewInflight.signal(); return }
        guard let drawable = layer.nextDrawable() else { previewInflight.signal(); return }
        var p = PreviewParams()
        p.srcKind = srcKind; p.rot = rot
        p.displayMode = { switch self.monitor { case .flat: return 0; case .rec709: return 1; case .hlg: return 2; case .lut: return 3 } }()
        let susp = monitoringSuspended
        p.zebraOn = (zebra && !susp) ? 1 : 0; p.zebraLevel = zebraLevel; p.peakOn = (peaking && !susp) ? 1 : 0; p.falseColorOn = (falseColor && !susp) ? 1 : 0
        p.monitorEncoded = (config.profile == .openLog) ? 1 : 0
        let analyze = (showHist || showWave) && !susp && frameCounter % 6 == 0
        let ok = pipeline.encodePreview(src: pb, drawable: drawable, params: p, analyze: analyze) { [weak self] h, w in
            self?.previewInflight.signal()
            if !h.isEmpty { DispatchQueue.main.async { self?.hist = h; self?.wave = w } }
        }
        if !ok { previewInflight.signal() }
    }
    func captureOutput(_ output: AVCaptureOutput, didDrop sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === videoOutput && recording { droppedCount += 1 }
    }
}
