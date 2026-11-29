import SwiftUI
import UIKit

@main
struct HiRestoreApp: App {
    @StateObject private var store: RestoreStore
    @StateObject private var models: RestoreModelManager
    @StateObject private var processor: RestoreProcessor

    init() {
        RestoreJournal.installCrashHandlers()
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "-"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "-"
        RestoreJournal.line("App 启动：HiRestore \(version) (\(build))")
        RestoreJournal.line("设备：\(UIDevice.current.model) · \(UIDevice.current.systemName) \(UIDevice.current.systemVersion) · 内存 \(RestoreMath.formatBytes(Int(ProcessInfo.processInfo.physicalMemory)))")
        if #available(iOS 26.0, *) {
            RestoreJournal.line("苹果 AI 超分：\(RestoreNativeSuperResolution.statusSummary)")
        } else {
            RestoreJournal.line("苹果 AI 超分：系统版本低于 iOS 26")
        }
        let store = RestoreStore()
        let models = RestoreModelManager()
        _store = StateObject(wrappedValue: store)
        _models = StateObject(wrappedValue: models)
        _processor = StateObject(wrappedValue: RestoreProcessor(store: store, models: models))
    }

    var body: some Scene {
        WindowGroup {
            RestoreRootView()
                .environmentObject(store)
                .environmentObject(models)
                .environmentObject(processor)
                .preferredColorScheme(.dark)
        }
    }
}
