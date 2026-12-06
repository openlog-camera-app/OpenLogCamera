import SwiftUI
import AVFoundation
import Photos
import UniformTypeIdentifiers

let teal = Color(red: 0.25, green: 0.78, blue: 0.75)
let graphite = Color(red: 0.09, green: 0.09, blue: 0.10)

final class MetalHostView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }
    var metalLayer: CAMetalLayer { layer as! CAMetalLayer }
    var onLayout: ((UIInterfaceOrientation) -> Void)?
    override func layoutSubviews() {
        super.layoutSubviews()
        let s = window?.screen.scale ?? UIScreen.main.scale
        metalLayer.drawableSize = CGSize(width: bounds.width * s, height: bounds.height * s)
        onLayout?(window?.windowScene?.interfaceOrientation ?? .portrait)
    }
}

struct PreviewView: UIViewRepresentable {
    @EnvironmentObject var engine: CameraEngine
    func makeUIView(context: Context) -> MetalHostView {
        let v = MetalHostView()
        v.backgroundColor = .black
        let l = v.metalLayer
        if let dev = engine.pipeline?.device { l.device = dev }
        l.pixelFormat = .rgba16Float; l.framebufferOnly = false; l.maximumDrawableCount = 3
        engine.previewLayer = l
        v.onLayout = { [weak engine] o in engine?.updateRotation(o) }
        engine.updateLayerColorSpace()
        return v
    }
    func updateUIView(_ uiView: MetalHostView, context: Context) {}
}

struct ContentView: View {
    @EnvironmentObject var engine: CameraEngine
    @State private var sheet: Sheet?
    enum Sheet: String, Identifiable { case controls, settings, luts, media, diag, about; var id: String { rawValue } }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            PreviewView().ignoresSafeArea()
            if engine.grid { GridOverlay().allowsHitTesting(false) }
            VStack(spacing: 0) {
                StatusBar()
                Spacer()
                if engine.showHist || engine.showWave { MonitorPanel().padding(.horizontal) }
                BottomBar(sheet: $sheet)
            }
            if let m = engine.errorMessage {
                VStack { Text(m).font(.footnote).padding(10).background(Color.red.opacity(0.85)).cornerRadius(8)
                    .onTapGesture { engine.errorMessage = nil }; Spacer() }.padding(.top, 70).padding(.horizontal)
            }
        }
        .sheet(item: $sheet) { s in
            NavigationStack {
                Group {
                    switch s {
                    case .controls: ControlsView()
                    case .settings: SettingsView()
                    case .luts: LUTView()
                    case .media: MediaView()
                    case .diag: DiagnosticsView()
                    case .about: AboutView()
                    }
                }.navigationTitle(s.rawValue.capitalized).navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { sheet = nil } } }
            }.environmentObject(engine).environmentObject(engine.lutStore).presentationDetents([.medium, .large])
        }
        .statusBarHidden(true)
    }
}

struct StatusBar: View {
    @EnvironmentObject var e: CameraEngine
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(e.isRecording ? "● REC " + timeString(e.recordSeconds) : "STBY").foregroundColor(e.isRecording ? .red : .white).monospacedDigit().bold()
                Spacer()
                Text("Dropped \(e.dropped)").foregroundColor(e.dropped > 0 ? .orange : .white)
                Text("Thermal \(e.thermal)").foregroundColor(e.thermal == "Nominal" || e.thermal == "Fair" ? .white : .orange)
            }
            Text(e.applied).lineLimit(2).foregroundColor(teal)
            HStack {
                Text("\(e.config.profile.rawValue)"); Text("ISO \(Int(e.iso))"); Text(e.shutterText); Text(e.wbText)
                Spacer()
                Text(String(format: "%.1f GB free ~%d min", e.freeGB, Int(e.remainingMinutes)))
            }
            HStack {
                Text("MIC").foregroundColor(.gray); AudioMeter(db: e.audioAvgDB, peak: e.audioPeakDB).frame(height: 6)
                if e.monitoringSuspended { Text("monitoring reduced").foregroundColor(.orange) }
            }
            ForEach(e.configNotes, id: \.self) { Text($0).foregroundColor(.orange) }
        }
        .font(.system(size: 11, design: .monospaced)).foregroundColor(.white)
        .padding(8).background(Color.black.opacity(0.55)).cornerRadius(8).padding(.horizontal, 8).padding(.top, 4)
    }
    func timeString(_ s: Double) -> String { String(format: "%02d:%02d:%02d", Int(s) / 3600, Int(s) / 60 % 60, Int(s) % 60) }
}

struct AudioMeter: View {
    let db: Float, peak: Float
    var body: some View {
        GeometryReader { g in
            let f = { (v: Float) -> CGFloat in CGFloat(max(0, min(1, (v + 60) / 60))) * g.size.width }
            ZStack(alignment: .leading) {
                Rectangle().fill(Color.white.opacity(0.15))
                Rectangle().fill(db > -6 ? Color.red : teal).frame(width: f(db))
                Rectangle().fill(Color.white).frame(width: 2).offset(x: f(peak))
            }
        }
    }
}

struct MonitorPanel: View {
    @EnvironmentObject var e: CameraEngine
    var label: String { e.config.profile == .openLog ? "ENCODED SIGNAL (OpenLog V1)" : "SOURCE SIGNAL (\(e.config.profile.rawValue))" }
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label + (e.monitoringSuspended ? " - paused" : "")).font(.system(size: 9, design: .monospaced)).foregroundColor(.gray)
            HStack(spacing: 6) {
                if e.showHist { Canvas { ctx, size in
                    guard e.hist.count >= 256 else { return }
                    let m = max(1, e.hist[0..<256].max() ?? 1)
                    for i in 0..<256 { let h = size.height * CGFloat(e.hist[i]) / CGFloat(m); ctx.fill(Path(CGRect(x: CGFloat(i) / 256 * size.width, y: size.height - h, width: size.width / 256 + 0.5, height: h)), with: .color(.white.opacity(0.8))) }
                }.frame(height: 60).background(Color.black.opacity(0.5)) }
                if e.showWave { Canvas { ctx, size in
                    guard e.wave.count == 256 * 128 else { return }
                    let m = Double(max(1, e.wave.max() ?? 1))
                    for r in 0..<128 { for c in 0..<256 { let v = e.wave[r * 256 + c]; if v == 0 { continue }
                        let a = min(1, 0.15 + 3 * Double(v) / m)
                        ctx.fill(Path(CGRect(x: CGFloat(c) / 256 * size.width, y: size.height - CGFloat(r) / 127 * size.height, width: size.width / 256 + 0.5, height: 1.2)), with: .color(.green.opacity(a))) } }
                }.frame(height: 60).background(Color.black.opacity(0.5)) }
            }
        }
    }
}

struct GridOverlay: View {
    var body: some View { GeometryReader { g in Path { p in
        for i in 1...2 { let x = g.size.width * CGFloat(i) / 3, y = g.size.height * CGFloat(i) / 3
            p.move(to: CGPoint(x: x, y: 0)); p.addLine(to: CGPoint(x: x, y: g.size.height)); p.move(to: CGPoint(x: 0, y: y)); p.addLine(to: CGPoint(x: g.size.width, y: y)) }
    }.stroke(Color.white.opacity(0.35), lineWidth: 0.5) } }
}

struct BottomBar: View {
    @EnvironmentObject var e: CameraEngine
    @Binding var sheet: ContentView.Sheet?
    var body: some View {
        VStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) { HStack {
                ForEach(MonitorMode.allCases) { m in chip(m.rawValue + (m == .lut ? (e.selectedLUT.map { ": " + $0.name.prefix(14) } ?? "") : ""), e.monitor == m) { e.monitor = m } }
                chip("Zebra", e.zebra) { e.zebra.toggle() }; chip("Peak", e.peaking) { e.peaking.toggle() }; chip("False", e.falseColor) { e.falseColor.toggle() }
                chip("Hist", e.showHist) { e.showHist.toggle() }; chip("Wave", e.showWave) { e.showWave.toggle() }; chip("Grid", e.grid) { e.grid.toggle() }
            } }.padding(.horizontal)
            HStack {
                ScrollView(.horizontal, showsIndicators: false) { HStack { ForEach(e.cameras, id: \.uniqueID) { c in
                    chip(lensName(c), e.config.cameraID == c.uniqueID) { var n = e.config; n.cameraID = c.uniqueID; e.apply(n) } } } }
                Button { e.toggleRecording() } label: {
                    ZStack { Circle().stroke(.white, lineWidth: 3).frame(width: 64, height: 64)
                        RoundedRectangle(cornerRadius: e.isRecording ? 6 : 28).fill(.red).frame(width: e.isRecording ? 28 : 52, height: e.isRecording ? 28 : 52) }
                }.padding(.horizontal, 8)
                HStack(spacing: 14) {
                    icon("slider.horizontal.3") { sheet = .controls }; icon("gearshape") { sheet = .settings }; icon("cube") { sheet = .luts }
                    icon("film.stack") { sheet = .media }; icon("stethoscope") { sheet = .diag }; icon("info.circle") { sheet = .about }
                }
            }.padding(.horizontal)
        }.padding(.vertical, 8).background(Color.black.opacity(0.55))
    }
    func lensName(_ c: AVCaptureDevice) -> String {
        if c.position == .front { return "Front" }
        switch c.deviceType { case .builtInUltraWideCamera: return "0.5x"; case .builtInTelephotoCamera: return "Tele"; default: return "1x" }
    }
    func chip(_ t: String, _ on: Bool, _ a: @escaping () -> Void) -> some View {
        Button(action: a) { Text(t).font(.system(size: 12, weight: .semibold)).padding(.horizontal, 10).padding(.vertical, 6)
            .background(on ? teal.opacity(0.9) : Color.white.opacity(0.12)).foregroundColor(on ? .black : .white).cornerRadius(14) }
    }
    func icon(_ n: String, _ a: @escaping () -> Void) -> some View { Button(action: a) { Image(systemName: n).font(.system(size: 18)).foregroundColor(.white) } }
}

struct ControlsView: View {
    @EnvironmentObject var e: CameraEngine
    var body: some View {
        Form {
            Section("Exposure") {
                Toggle("Manual exposure", isOn: $e.manualExposure).disabled(!e.hasManualExposure)
                if e.manualExposure {
                    Picker("Shutter angle", selection: $e.shutterAngle) { ForEach([90.0, 180, 270, 360], id: \.self) { Text("\(Int($0))°").tag($0) } }.pickerStyle(.segmented)
                    Text("Duration: 1/\(Int((Double(e.config.fps) * 360 / e.shutterAngle).rounded())) s (clamped to hardware limits)").font(.footnote)
                    VStack(alignment: .leading) { Text("ISO \(Int(e.manualISO))"); Slider(value: $e.manualISO, in: e.isoRange) }
                } else {
                    VStack(alignment: .leading) { Text("Exposure compensation \(String(format: "%+.1f", e.expBias)) EV"); Slider(value: $e.expBias, in: -3...3, step: 0.1) }
                    Toggle("Exposure lock", isOn: $e.aeLock)
                }
            }
            Section("Focus") {
                Toggle("Manual focus", isOn: $e.manualFocus).disabled(!e.hasManualFocus)
                if e.manualFocus { Slider(value: $e.manualLens, in: 0...1) }
                else { Toggle("Focus lock (otherwise continuous AF)", isOn: $e.focusLock) }
                Text("Lens position (actual): \(String(format: "%.2f", e.lensPos))").font(.footnote)
            }
            Section("White balance") {
                Toggle("Manual white balance", isOn: $e.manualWB)
                if e.manualWB {
                    VStack(alignment: .leading) { Text("Temperature \(Int(e.wbTemp)) K"); Slider(value: $e.wbTemp, in: 2500...10000, step: 50) }
                    VStack(alignment: .leading) { Text("Tint \(Int(e.wbTint))"); Slider(value: $e.wbTint, in: -150...150, step: 1) }
                } else { Toggle("White balance lock", isOn: $e.wbLock) }
                Text("Actual: \(e.wbText)").font(.footnote)
            }
            Section("Stabilization") { Text("Best supported mode on this format: \(e.stabilization)").font(.footnote) }
        }
        .onChange(of: e.manualExposure) { _ in e.applyManualControls() }.onChange(of: e.shutterAngle) { _ in e.applyManualControls() }
        .onChange(of: e.manualISO) { _ in e.applyManualControls() }.onChange(of: e.expBias) { _ in e.applyManualControls() }.onChange(of: e.aeLock) { _ in e.applyManualControls() }
        .onChange(of: e.manualFocus) { _ in e.applyManualControls() }.onChange(of: e.manualLens) { _ in e.applyManualControls() }.onChange(of: e.focusLock) { _ in e.applyManualControls() }
        .onChange(of: e.manualWB) { _ in e.applyManualControls() }.onChange(of: e.wbTemp) { _ in e.applyManualControls() }.onChange(of: e.wbTint) { _ in e.applyManualControls() }.onChange(of: e.wbLock) { _ in e.applyManualControls() }
    }
}

struct SettingsView: View {
    @EnvironmentObject var e: CameraEngine
    @State private var draft = CameraConfig()
    var body: some View {
        Form {
            Section("Recording configuration") {
                Picker("Resolution", selection: $draft.resolution) { ForEach(Resolution.allCases) { Text($0.rawValue).tag($0) } }
                Picker("Frame rate", selection: $draft.fps) { ForEach([24, 25, 30, 60], id: \.self) { Text("\($0) fps").tag($0) } }
                Picker("Profile", selection: $draft.profile) {
                    ForEach(RecordingProfile.allCases) { p in if p != .appleLog || e.available["appleLog"] == true { Text(p.rawValue).tag(p) } } }
                Picker("Bitrate target", selection: $draft.bitrateMbps) { ForEach([50, 75, 100, 150, 200], id: \.self) { Text("\($0) Mbps").tag($0) } }
                Button("Apply") { e.apply(draft) }.disabled(e.isRecording)
            }
            Section("Currently applied") { Text(e.applied).font(.footnote); ForEach(e.configNotes, id: \.self) { Text($0).font(.footnote).foregroundColor(.orange) } }
            Section("Microphone inputs available") { ForEach(e.micInputs, id: \.self) { Text($0) } }
            Section("Monitoring") {
                Slider(value: Binding(get: { Double(e.zebraLevel) }, set: { e.zebraLevel = Float($0) }), in: 0.5...1.0)
                Text("Zebra level \(Int(e.zebraLevel * 100))% of the monitored signal").font(.footnote)
                Toggle("Monitoring suspended (auto when overloaded)", isOn: $e.monitoringSuspended)
            }
            Section("Recording profile notes") {
                Text("OpenLog V1 is a custom log curve. Footage is tagged BT.2020 primaries and matrix with an unspecified transfer function. Use the supplied OpenLog V1 LUTs or the Resolve/Premiere/FCP interpretation steps under About.").font(.footnote)
            }
        }.onAppear { draft = e.config }
    }
}

struct LUTView: View {
    @EnvironmentObject var luts: LUTStore
    @EnvironmentObject var e: CameraEngine
    @State private var importing = false
    @State private var shareURL: URL?
    var body: some View {
        List {
            Section { Button("Import .cube from Files") { importing = true }; if !luts.lastImportMessage.isEmpty { Text(luts.lastImportMessage).font(.footnote) } }
            Section("LUTs (technical = conversion, creative = look, never baked in unless explicitly enabled)") {
                ForEach(luts.entries) { l in
                    HStack {
                        VStack(alignment: .leading) { Text(l.name).font(.subheadline); Text(l.kind).font(.caption).foregroundColor(.gray) }
                        Spacer()
                        if e.selectedLUT == l { Image(systemName: "checkmark").foregroundColor(teal) }
                        ShareLink(item: l.url) { Image(systemName: "square.and.arrow.up") }
                    }.contentShape(Rectangle()).onTapGesture { e.selectedLUT = l; e.monitor = .lut }
                    .swipeActions { if !l.isBuiltIn { Button("Delete", role: .destructive) { if e.selectedLUT == l { e.selectedLUT = nil }; luts.delete(l) } } }
                }
            }
            Section { Text("Preview LUTs only affect the monitor. Recorded footage keeps the selected recording profile. Built-in LUTs expect OpenLog V1 input; imported LUTs are applied to the OpenLog V1 signal derived from the live HLG camera feed.").font(.footnote) }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [UTType(filenameExtension: "cube") ?? .data, .plainText, .data]) { r in
            if case .success(let u) = r { luts.importLUT(from: u) } else { luts.lastImportMessage = "Import cancelled or failed." }
        }
    }
}

struct MediaView: View {
    @State private var files: [URL] = []
    @State private var info: String = ""
    @State private var message = ""
    var body: some View {
        List {
            if !message.isEmpty { Text(message).font(.footnote) }
            ForEach(files, id: \.self) { u in
                VStack(alignment: .leading, spacing: 4) {
                    Text(u.lastPathComponent).font(.footnote)
                    Text(sizeString(u)).font(.caption).foregroundColor(.gray)
                    HStack(spacing: 16) {
                        ShareLink(item: u) { Label("Share", systemImage: "square.and.arrow.up") }
                        Button { savePhotos(u) } label: { Label("Photos", systemImage: "photo") }
                        Button { Task { info = await Diagnostics.inspect(url: u) } } label: { Label("Inspect", systemImage: "magnifyingglass") }
                        Button(role: .destructive) { try? FileManager.default.removeItem(at: u); reload() } label: { Label("Delete", systemImage: "trash") }
                    }.buttonStyle(.borderless).font(.caption)
                }
            }
            if !info.isEmpty { Section("File inspection (read from the file itself)") { Text(info).font(.system(size: 11, design: .monospaced)) } }
        }.onAppear(perform: reload)
    }
    func reload() { files = ((try? FileManager.default.contentsOfDirectory(at: Storage.recordingsDir, includingPropertiesForKeys: [.creationDateKey])) ?? []).filter { $0.pathExtension == "mov" }.sorted { $0.lastPathComponent > $1.lastPathComponent } }
    func sizeString(_ u: URL) -> String { ByteCountFormatter.string(fromByteCount: Int64((try? u.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0), countStyle: .file) }
    func savePhotos(_ u: URL) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { st in
            guard st == .authorized || st == .limited else { DispatchQueue.main.async { message = "Photos permission denied." }; return }
            PHPhotoLibrary.shared().performChanges({ _ = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: u) }) { ok, err in
                DispatchQueue.main.async { message = ok ? "Saved to Photos (note: Photos may not preserve custom log interpretation)." : "Save failed: \(err?.localizedDescription ?? "")" } }
        }
    }
}

struct DiagnosticsView: View {
    @EnvironmentObject var e: CameraEngine
    var body: some View {
        VStack {
            ScrollView { Text(e.rawFormatDump.isEmpty ? "Waiting for camera discovery..." : e.rawFormatDump).font(.system(size: 10, design: .monospaced)).frame(maxWidth: .infinity, alignment: .leading).padding() }
            if let u = Diagnostics.export(e.rawFormatDump) { ShareLink(item: u) { Label("Export report (.txt)", systemImage: "square.and.arrow.up") }.padding() }
        }
    }
}

struct AboutView: View {
    var body: some View {
        ScrollView { VStack(alignment: .leading, spacing: 10) {
            Text("OpenLog Camera 1.0").font(.headline)
            Text("OpenLog V1 is an original logarithmic encoding: a mathematically defined curve applied to scene-linear light decoded from the camera's HLG BT.2020 output. It is not Apple Log, S-Log3, LogC or any manufacturer profile, and it cannot recover detail the Apple ISP already clipped or discarded. Input is not sensor RAW.")
            Text("Curve").font(.subheadline).bold()
            Text("L = scene linear, 1.0 = HLG reference white (HLG 75%). s = 0.01 + K*log2((L+0.02)/0.02) for L >= 0, linear toe below 0 (C1-continuous). K = 0.98/log2((Lmax+0.02)/0.02), Lmax = 3.774 (HLG 100%). Signal range: 10-bit video range, code = 64 + 876*s. Middle gray (L=0.18) = 0.440, reference white = 0.745.")
            Text("Post-production").font(.subheadline).bold()
            Text("Files are HEVC Main10 in MOV, BT.2020 primaries and matrix, transfer function unspecified, video range. Automatic interpretation by Resolve, Premiere and Final Cut has NOT been verified. Manual workflow: Resolve - apply an OpenLogV1 LUT in a node (or as an input LUT in Project Settings > Color Management > Lookup Tables) with clip Data Levels = Video. Premiere - Lumetri Creative > Look or Basic Correction > Input LUT, Sequence in Rec.2020 HLG or Rec.709. Final Cut Pro - Inspector > Info > Custom LUT. Use OpenLogV1_to_Rec709_Technical for SDR, _to_HLG_BT2020_Technical for HDR timelines, _to_Linear_Rec2020_Technical for linear workflows. Gotham Teal Noir is a creative look.")
            Text("Privacy").font(.subheadline).bold()
            Text("No network access, accounts, analytics or tracking. Everything is processed on device.")
        }.padding() }
    }
}
