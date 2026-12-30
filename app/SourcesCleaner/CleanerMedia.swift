import Foundation

// 把 LiveContainer 下所有容器里的图片／视频列出来，交给人手动勾了删。
// 容器仍要求带 LCContainerInfo.plist（能认到 appIdentifier 才算 LC 容器），但不再要求包名在白名单里，
// 这样客人 app 落在容器里的成片能清掉；删除闸门见 Cleaner.unsafeReason 的 .media 分支。

struct LCContainerInfo: Sendable, Hashable {
    let url: URL
    let name: String
    let appName: String
    let bundleID: String
}

enum LCContainerEnumerator {
    private static let fm = FileManager.default
    private static let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]

    // env.dataRoots 已经是 .../Data/Application 这一层，容器就是它的直接子目录，不往下找。
    static func all(env: CleanerEnv) -> [LCContainerInfo] {
        var known: [String: (appName: String, bundleID: String)] = [:]
        for target in env.targets {
            for container in target.containers {
                known[container.url.standardizedFileURL.path] = (target.name, target.bundleID)
            }
        }

        // 同一容器可能被两个写法认到，按标准化路径去重。
        var out: [String: LCContainerInfo] = [:]
        for root in env.dataRoots {
            guard let kids = try? fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: Array(keys),
                options: []
            ) else { continue }
            for url in kids {
                guard let v = try? url.resourceValues(forKeys: keys) else { continue }
                guard v.isDirectory == true, v.isSymbolicLink != true else { continue }
                // 容器身份只认 LCContainerInfo.plist；没有的、或 LiveContainer / SideStore 本体的，一律不收。
                guard let id = CleanerDiscovery.containerIdentifier(url) else { continue }
                if CleanerDiscovery.isForbidden(id) { continue }
                let dirName = url.lastPathComponent
                let path = url.standardizedFileURL.path
                if let hit = known[path] {
                    out[path] = LCContainerInfo(url: url, name: dirName, appName: hit.appName, bundleID: hit.bundleID)
                } else {
                    out[path] = LCContainerInfo(url: url, name: dirName, appName: "白名单外 · \(id)", bundleID: "")
                }
            }
        }
        return out.values.sorted { $0.url.path < $1.url.path }
    }
}

extension Cleaner {
    private static let mediaImageExts: Set<String> = [
        "jpg", "jpeg", "png", "heic", "heif", "gif", "webp", "bmp", "tiff", "tif", "raw", "cr2", "dng",
    ]
    private static let mediaVideoExts: Set<String> = [
        "mp4", "mov", "m4v", "avi", "mkv", "webm", "flv", "3gp", "mts",
    ]
    // 进去只会浪费时间或读到别人的运行期数据。容器自己的 tmp 不跳过：成片经常先落那儿。
    private static let mediaSkipDirs: Set<String> = [
        "Frameworks", "venv", "node_modules", ".git", "CloudKit", "Mail", "XCPDDocumentLocation",
    ]

    // 给删除复核用：只有真是图片／视频后缀的条目才允许按 media 删。
    static func isMediaName(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return mediaImageExts.contains(ext) || mediaVideoExts.contains(ext)
    }

    func scanMedia() -> RuleResult {
        let containers = LCContainerEnumerator.all(env: env)
        var out = RuleResult()
        guard !containers.isEmpty else {
            out.notes.append("没找到 LiveContainer 的容器目录，图片视频列不出来")
            return out
        }

        let keys: Set<URLResourceKey> = [
            .isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey,
        ]
        let maxFiles = 5000
        let maxEntries = 200000
        var entries = 0
        var truncated = false

        for container in containers {
            guard let e = FileManager.default.enumerator(
                at: container.url,
                includingPropertiesForKeys: Array(keys),
                options: [],
                errorHandler: { _, _ in true }
            ) else { continue }
            for case let url as URL in e {
                entries += 1
                if entries > maxEntries { truncated = true; break }
                guard let v = try? url.resourceValues(forKeys: keys) else { continue }
                if v.isSymbolicLink == true {
                    e.skipDescendants()
                    continue
                }
                if v.isDirectory == true {
                    let name = url.lastPathComponent
                    if Self.mediaSkipDirs.contains(name)
                        || name.hasSuffix(".mlpackage")
                        || name.hasSuffix(".mlmodelc")
                        || name.hasSuffix(".app") {
                        e.skipDescendants()
                    }
                    continue
                }
                guard v.isRegularFile == true else { continue }
                let ext = url.pathExtension.lowercased()
                let isImage = Self.mediaImageExts.contains(ext)
                guard isImage || Self.mediaVideoExts.contains(ext) else { continue }
                if out.items.count >= maxFiles {
                    truncated = true
                    break
                }
                let rel = mediaRelative(url, in: container.url)
                out.items.append(CleanItem(
                    category: .media,
                    appName: container.appName,
                    bundleID: container.bundleID,
                    containerName: container.name,
                    url: url,
                    displayPath: "[\(String(container.name.prefix(8)))] \(rel)",
                    bytes: Int64(v.fileSize ?? 0),
                    note: isImage ? "图片" : "视频",
                    isDirectory: false,
                    minAgeHours: 0,
                    inSharedTmp: false,
                    containerRoot: container.url
                ))
            }
            if truncated { break }
        }

        out.notes.append("图片视频共 \(out.items.count) 项，来自 \(containers.count) 个容器；一律不默认勾选，要你手动勾")
        if truncated {
            out.notes.append("扫到上限就停了（遍历 \(maxEntries) 条／列出 \(maxFiles) 个），后面还有没列出来的")
        }
        return out
    }

    private func mediaRelative(_ url: URL, in root: URL) -> String {
        let base = root.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        if path.hasPrefix(base + "/") { return String(path.dropFirst(base.count + 1)) }
        return url.lastPathComponent
    }
}
