import SwiftUI

@main
struct OpenLogCameraApp: App {
    @StateObject private var luts: LUTStore
    @StateObject private var engine: CameraEngine
    init() {
        let l = LUTStore()
        _luts = StateObject(wrappedValue: l)
        _engine = StateObject(wrappedValue: CameraEngine(lutStore: l))
    }
    var body: some Scene {
        WindowGroup {
            ContentView().environmentObject(engine).environmentObject(luts).preferredColorScheme(.dark)
                .onAppear { UIApplication.shared.isIdleTimerDisabled = true; engine.start() }
        }
    }
}
