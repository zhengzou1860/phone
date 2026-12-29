import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 选 .gguf 模型文件。和 DocumentPickerHost 一样自己包 UIDocumentPickerViewController（fileImporter 老坑）。
/// asCopy=true 和 DocumentPickerHost 一致：LiveContainer 里 startAccessingSecurityScopedResource
/// 本来就是半残的，asCopy=false 选完文件常常没回调/读不到。系统先拷进 App 临时区后，
/// 我们把这份临时副本直接 move 到 Documents（同容器同一卷，瞬间完成，不多占空间）；
/// 只有源不在自己临时区时才走分块拷贝并检查剩余空间、报进度。
struct ModelImportPickerHost: UIViewControllerRepresentable {
    let onPick: (URL) -> Void
    let onCancel: (String) -> Void
    let onDismiss: () -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let vc = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        vc.allowsMultipleSelection = false
        vc.delegate = context.coordinator
        VoiceJournal.line("模型选择器已呈现（asCopy=true，选 .gguf）")
        return vc
    }

    func updateUIViewController(_ vc: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let parent: ModelImportPickerHost
        init(_ parent: ModelImportPickerHost) { self.parent = parent }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            VoiceJournal.line("模型选择器回调：\(urls.count) 个 URL \(urls.first?.path ?? "-")")
            if let u = urls.first {
                parent.onPick(u)
            } else {
                parent.onCancel("回调给了空列表（0 个 URL）")
            }
            parent.onDismiss()
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            parent.onCancel("用户自己取消")
            parent.onDismiss()
        }
    }
}

enum LocalModelImport {
    struct Failure: Error {
        let message: String
    }

    static func availableBytes(_ url: URL) -> Int64 {
        if let v = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let cap = v.volumeAvailableCapacityForImportantUsage, cap > 0 {
            return Int64(cap)
        }
        if let a = try? FileManager.default.attributesOfFileSystem(forPath: url.path),
           let n = a[.systemFreeSize] as? NSNumber {
            return n.int64Value
        }
        return 0
    }

    /// 同步阻塞，调用方放到后台线程跑；progress 可能在后台线程回调（调用方自己跳主线程）。
    static func copyIntoDocuments(from source: URL, progress: @escaping (String, Double?) -> Void) -> Result<String, Failure> {
        let fm = FileManager.default
        let docs = LocalChatNet.documentsDir()
        let name = source.lastPathComponent
        guard name.lowercased().hasSuffix(".gguf") else {
            return .failure(Failure(message: "只能导入 .gguf 模型文件（你选的是「\(name)」）。"))
        }

        let vals = try? source.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey, .fileSizeKey, .isDirectoryKey])
        if vals?.isDirectory == true {
            return .failure(Failure(message: "选中的是文件夹，不是 .gguf 文件。"))
        }

        let tmpA = FileManager.default.temporaryDirectory.standardizedFileURL.path + "/"
        let tmpB = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("tmp").standardizedFileURL.path + "/"
        let srcP = source.standardizedFileURL.path
        let isTempCopy = srcP.hasPrefix(tmpA) || srcP.hasPrefix(tmpB)
        defer { if isTempCopy { try? fm.removeItem(at: source) } }

        if !isTempCopy, vals?.isUbiquitousItem == true, let st = vals?.ubiquitousItemDownloadingStatus, st != .current, st != .downloaded {
            progress("正在从 iCloud 下载模型（下载完才能拷，可能要几分钟）…", nil)
            VoiceJournal.line("模型导入：\(name) 是 iCloud 占位（状态 \(st.rawValue)），开始下载")
            do {
                try fm.startDownloadingUbiquitousItem(at: source)
            } catch {
                return .failure(Failure(message: "触发 iCloud 下载失败：\(error.localizedDescription)。先在「文件」App 把那个 .gguf 下载到本机，再回来导入。"))
            }
            var waited = 0
            var ready = false
            while waited < 1200 {
                let v = try? source.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey, .ubiquitousItemDownloadingErrorKey])
                if v?.ubiquitousItemDownloadingStatus == .current || v?.ubiquitousItemDownloadingStatus == .downloaded {
                    ready = true
                    break
                }
                if let e = v?.ubiquitousItemDownloadingError {
                    return .failure(Failure(message: "iCloud 下载模型失败：\(e.localizedDescription)"))
                }
                if waited % 4 == 0 {
                    progress("正在从 iCloud 下载模型…（已等 \(waited / 2) s）", nil)
                }
                Thread.sleep(forTimeInterval: 0.5)
                waited += 1
            }
            if !ready {
                return .failure(Failure(message: "等 iCloud 下载模型超时（10 分钟）。先在「文件」App 里把那个 .gguf 下载到本机，再回来导入。"))
            }
            progress("iCloud 下载完成，准备拷贝…", nil)
        }

        var readURL = source
        if !isTempCopy {
            var coordErr: NSError?
            var coordinated: URL?
            NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: source, options: [], error: &coordErr) { u in
                coordinated = u
            }
            if let ce = coordErr {
                VoiceJournal.line("模型导入：NSFileCoordinator 提示 \(ce.localizedDescription)，按原 URL 继续试")
            }
            if let c = coordinated { readURL = c }
        }

        let target = docs.appendingPathComponent(name)
        if readURL.standardizedFileURL.path == target.standardizedFileURL.path {
            return .success(name)
        }

        let attrs: [FileAttributeKey: Any]
        do {
            attrs = try fm.attributesOfItem(atPath: readURL.path)
        } catch {
            return .failure(Failure(message: "读不到模型文件「\(name)」：\(error.localizedDescription)。如果它在 iCloud 里，先在「文件」App 下载到本机再选。"))
        }
        let total = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        guard total > 0 else {
            return .failure(Failure(message: "「\(name)」是空文件（0 字节）。"))
        }

        // asCopy=true 时系统已把文件拷进 App 临时区（同一容器同一卷），直接 move 进 Documents：
        // 不重复占一份空间，也没有第二次拷贝。失败才退回下面的分块拷贝。
        if isTempCopy {
            progress("正在把模型「\(name)」（\(LocalChatNet.fmtSize(total))）放进 Documents…", nil)
            do {
                if fm.fileExists(atPath: target.path) {
                    try fm.removeItem(at: target)
                }
                try fm.moveItem(at: readURL, to: target)
                VoiceJournal.line("模型导入完成（临时副本移入）：\(name) \(LocalChatNet.fmtSize(total)) → Documents/\(name)")
                progress("模型已导入", 1.0)
                return .success(name)
            } catch {
                VoiceJournal.line("模型导入：临时副本 move 失败（\(error.localizedDescription)），改走分块拷贝")
            }
        }

        let avail = availableBytes(docs)
        let margin: Int64 = 128 * 1024 * 1024
        let need = total + margin
        if avail > 0 && avail < need {
            return .failure(Failure(message: String(format: "剩余空间不够：需要约 %.2f GB（模型 %.2f GB + 余量），现在只有 %.2f GB。先清一些空间再导入。",
                                                   Double(need) / 1_073_741_824.0,
                                                   Double(total) / 1_073_741_824.0,
                                                   Double(avail) / 1_073_741_824.0)))
        }
        VoiceJournal.line("模型导入：\(name) \(LocalChatNet.fmtSize(total))，可用 \(LocalChatNet.fmtSize(avail))，开始分块拷贝 → Documents")

        let tmp = docs.appendingPathComponent(".\(name).importing")
        try? fm.removeItem(at: tmp)
        guard fm.createFile(atPath: tmp.path, contents: nil) else {
            return .failure(Failure(message: "在 Documents 里建不了临时文件（空间不足或权限问题）。"))
        }

        var inFH: FileHandle?
        var outFH: FileHandle?
        do {
            inFH = try FileHandle(forReadingFrom: readURL)
            outFH = try FileHandle(forWritingTo: tmp)
            let chunkSize = 4 * 1024 * 1024
            var written: Int64 = 0
            var lastPct = -1
            while true {
                let data = try inFH!.read(upToCount: chunkSize) ?? Data()
                if data.isEmpty { break }
                try outFH!.write(contentsOf: data)
                written += Int64(data.count)
                let frac = total > 0 ? min(1.0, Double(written) / Double(total)) : 0
                let pct = Int(frac * 100)
                if pct != lastPct {
                    lastPct = pct
                    progress(String(format: "拷贝中 %d%%（%@ → Documents/%@）", pct, LocalChatNet.fmtSize(written), name), frac)
                }
            }
            try outFH!.synchronize()
            try outFH!.close()
            outFH = nil
            try inFH!.close()
            inFH = nil
            if written != total {
                try? fm.removeItem(at: tmp)
                return .failure(Failure(message: "拷贝没拷完：只写了 \(written) / \(total) 字节。重试一次；还不行检查剩余空间/文件是否被 iCloud 回收。"))
            }
            progress("拷贝完成，正在放到 Documents 根目录…", 1.0)
            if fm.fileExists(atPath: target.path) {
                try fm.removeItem(at: target)
            }
            try fm.moveItem(at: tmp, to: target)
            VoiceJournal.line("模型导入完成：\(name) \(LocalChatNet.fmtSize(total)) → Documents/\(name)")
            return .success(name)
        } catch {
            try? outFH?.close()
            try? inFH?.close()
            try? fm.removeItem(at: tmp)
            return .failure(Failure(message: "拷贝模型失败：\(error.localizedDescription)。请确认「文件」App 里那份文件已下载到本机、手机剩余空间足够后再试。"))
        }
    }
}
