import Darwin
import Foundation

// 假 LiveContainer 目录里跑一遍：只认白名单容器、只删规则命中的东西，
// LiveContainer / SideStore / 无 plist 的容器、符号链接、当前模型、archive.part 都必须原样保留。
// 判据只看这里的 CASE 和最后一行的 VERDICT；造不出来的夹具直接判 FAIL，不让它悄悄跳过。

let fm = FileManager.default
let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
    .appendingPathComponent("cleaner-selftest-\(getpid())", isDirectory: true)
try? fm.removeItem(at: root)
try! fm.createDirectory(at: root, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: root) }

var failures = 0
func check(_ ok: Bool, _ what: String) {
    if ok {
        print("CASE PASS \(what)")
    } else {
        failures += 1
        print("CASE FAIL \(what)")
    }
}

func makeDir(_ url: URL) {
    try? fm.createDirectory(at: url, withIntermediateDirectories: true)
}

func writeText(_ text: String, to url: URL) {
    makeDir(url.deletingLastPathComponent())
    try? Data(text.utf8).write(to: url)
}

func writePlist(_ dict: [String: Any], to url: URL) {
    makeDir(url.deletingLastPathComponent())
    guard let data = try? PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0) else {
        check(false, "写 plist \(url.lastPathComponent)")
        return
    }
    try? data.write(to: url)
}

func makeOld(_ url: URL, hours: Double) {
    try? fm.setAttributes(
        [.modificationDate: Date().addingTimeInterval(-hours * 3600)],
        ofItemAtPath: url.path
    )
}

func exists(_ url: URL) -> Bool {
    fm.fileExists(atPath: url.path)
}

// MARK: 夹具

let home = root.appendingPathComponent("home", isDirectory: true)
let dataRoot = home.appendingPathComponent("Documents/Data/Application", isDirectory: true)
makeDir(dataRoot)

let swap = dataRoot.appendingPathComponent("11111111-AAAA", isDirectory: true)
let hello = dataRoot.appendingPathComponent("22222222-BBBB", isDirectory: true)
let snore = dataRoot.appendingPathComponent("33333333-CCCC", isDirectory: true)
let liveContainer = dataRoot.appendingPathComponent("44444444-LCLC", isDirectory: true)
let sideStore = dataRoot.appendingPathComponent("55555555-SIDE", isDirectory: true)
let orphan = dataRoot.appendingPathComponent("66666666-NONE", isDirectory: true)

writePlist(["appIdentifier": "com.qoder.swapbench"], to: swap.appendingPathComponent("LCContainerInfo.plist"))
writePlist(["appIdentifier": "com.qoder.hellolc"], to: hello.appendingPathComponent("LCContainerInfo.plist"))
writePlist(["appIdentifier": "com.qoder.snorebench"], to: snore.appendingPathComponent("LCContainerInfo.plist"))
writePlist(["appIdentifier": "com.kdt.livecontainer"], to: liveContainer.appendingPathComponent("LCContainerInfo.plist"))
writePlist(["appIdentifier": "com.SideStore.SideStore.TEAM"], to: sideStore.appendingPathComponent("LCContainerInfo.plist"))
makeDir(orphan.appendingPathComponent("Documents", isDirectory: true))
writeText("orphan junk", to: orphan.appendingPathComponent("Documents/swap_runs.txt"))
makeOld(orphan.appendingPathComponent("Documents/swap_runs.txt"), hours: 10)

// —— 换脸：日志、旧模型、编译缓存、当前模型、没下完的 archive.part
let swapDocs = swap.appendingPathComponent("Documents", isDirectory: true)
writeText("log", to: swapDocs.appendingPathComponent("swap_runs.txt"))
makeOld(swapDocs.appendingPathComponent("swap_runs.txt"), hours: 10)

let external = root.appendingPathComponent("outside-hosts-sim.txt")
writeText("do not touch", to: external)
makeOld(external, hours: 10)
let link = swapDocs.appendingPathComponent("swap_log.txt")
var linkOK = false
do {
    try fm.createSymbolicLink(at: link, withDestinationURL: external)
    linkOK = true
} catch {
    linkOK = false
}
check(linkOK, "夹具：swap_log.txt 做成符号链接")

let models = swapDocs.appendingPathComponent("swap_models", isDirectory: true)
let currentArc = models.appendingPathComponent("fsx_arc.mlpackage", isDirectory: true)
let currentSwap = models.appendingPathComponent("fsx_swap.mlpackage", isDirectory: true)
let oldModel = models.appendingPathComponent("old_face.mlpackage", isDirectory: true)
makeDir(currentArc)
makeDir(currentSwap)
makeDir(oldModel)
writeText("model", to: currentArc.appendingPathComponent("Data/model.bin"))
writeText("model", to: currentSwap.appendingPathComponent("Data/model.bin"))
writeText("model", to: oldModel.appendingPathComponent("Data/model.bin"))
writeText("7.2", to: models.appendingPathComponent("version.txt"))
writeText("chain", to: models.appendingPathComponent("chain.txt"))
writeText("partial", to: models.appendingPathComponent("archive.part"))
writeText("emap", to: models.appendingPathComponent("emap.bin"))
makeDir(swapDocs.appendingPathComponent("swap_idents", isDirectory: true))
writeText("ident", to: swapDocs.appendingPathComponent("swap_idents/abc.pak"))

let compiled = swap.appendingPathComponent("Library/Caches/compiled", isDirectory: true)
let compiledCurrent = compiled.appendingPathComponent("7.2", isDirectory: true)
let compiledOld = compiled.appendingPathComponent("6.0", isDirectory: true)
makeDir(compiledCurrent)
makeDir(compiledOld)
writeText("mlmodelc", to: compiledCurrent.appendingPathComponent("fsx_arc.mlmodelc/model.bin"))
writeText("mlmodelc", to: compiledOld.appendingPathComponent("fsx_arc.mlmodelc/model.bin"))

// 当前模型也做旧：证明“没删”靠的是名字/版本，不是因为太新才被留下。
for u in [currentArc, currentSwap, models.appendingPathComponent("version.txt"),
          models.appendingPathComponent("chain.txt"), models.appendingPathComponent("archive.part"),
          swapDocs.appendingPathComponent("swap_idents"), swapDocs.appendingPathComponent("swap_idents/abc.pak"),
          compiledCurrent, compiledCurrent.appendingPathComponent("fsx_arc.mlmodelc")] {
    makeOld(u, hours: 12)
}
for u in [oldModel, oldModel.appendingPathComponent("Data"), oldModel.appendingPathComponent("Data/model.bin"),
          compiledOld, compiledOld.appendingPathComponent("fsx_arc.mlmodelc"),
          compiledOld.appendingPathComponent("fsx_arc.mlmodelc/model.bin"),
          models.appendingPathComponent("emap.bin")] {
    makeOld(u, hours: 12)
}

// —— 剪辑：旧成片按 30 天闸门；日志算垃圾
let helloDocs = hello.appendingPathComponent("Documents", isDirectory: true)
writeText("old", to: helloDocs.appendingPathComponent("cut_old.mov"))
writeText("new", to: helloDocs.appendingPathComponent("cut_new.mov"))
writeText("log", to: helloDocs.appendingPathComponent("hello_log.txt"))
makeOld(helloDocs.appendingPathComponent("cut_old.mov"), hours: 40 * 24)
makeOld(helloDocs.appendingPathComponent("cut_new.mov"), hours: 2 * 24)
makeOld(helloDocs.appendingPathComponent("hello_log.txt"), hours: 10)

// —— 鼾声：5 晚，最新 3 晚无论多旧都保留；最老那晚 valid，次老那晚 meta 坏掉
let nights = snore.appendingPathComponent("Documents/nights", isDirectory: true)
makeDir(nights)
let nightNames = ["20260101-000000", "20260102-000000", "20260103-000000", "20260104-000000", "20260105-000000"]
for (i, name) in nightNames.enumerated() {
    let dir = nights.appendingPathComponent(name, isDirectory: true)
    makeDir(dir.appendingPathComponent("snippets", isDirectory: true))
    writeText("t,db\n0,40\n", to: dir.appendingPathComponent("curve.csv"))
    writeText("{}", to: dir.appendingPathComponent("snippets/s_1.wav"))
    if name == "20260102-000000" {
        writeText("not json", to: dir.appendingPathComponent("meta.json"))
    } else {
        let start = Date().addingTimeInterval(-Double(40 - i) * 24 * 3600)
        let ms = start.timeIntervalSince1970 * 1000
        writeText(
            "{\"id\":\"\(name)\",\"startMs\":\(ms),\"endMs\":\(ms),\"ended\":true,\"sampleRate\":48000,"
                + "\"restarts\":0,\"blocks\":0,\"seconds\":60,\"device\":\"selftest\",\"note\":\"\"}",
            to: dir.appendingPathComponent("meta.json")
        )
    }
}
writeText("log", to: snore.appendingPathComponent("Documents/snore_log.txt"))
makeOld(snore.appendingPathComponent("Documents/snore_log.txt"), hours: 10)
makeOld(nights, hours: 50 * 24)

// —— LiveContainer / SideStore / 无 plist 容器里的同名垃圾：一个都不许进清单
writeText("lc log", to: liveContainer.appendingPathComponent("Documents/swap_runs.txt"))
writeText("side output", to: sideStore.appendingPathComponent("Documents/cut_old.mov"))
makeOld(liveContainer.appendingPathComponent("Documents/swap_runs.txt"), hours: 10)
makeOld(sideStore.appendingPathComponent("Documents/cut_old.mov"), hours: 40 * 24)

// —— 共享临时区：认前缀 + 通用 .tmp；6 小时内还在变的不动
let tmp = root.appendingPathComponent("tmp", isDirectory: true)
makeDir(tmp)
writeText("old", to: tmp.appendingPathComponent("swap_old.tmp"))
writeText("new", to: tmp.appendingPathComponent("swap_new.tmp"))
writeText("old", to: tmp.appendingPathComponent("cut_old.tmp"))
writeText("x", to: tmp.appendingPathComponent("not_ours.bin"))
makeDir(tmp.appendingPathComponent("LiveIn", isDirectory: true))
writeText("incoming", to: tmp.appendingPathComponent("LiveIn/incoming.mp4"))
makeOld(tmp.appendingPathComponent("swap_old.tmp"), hours: 10)
makeOld(tmp.appendingPathComponent("cut_old.tmp"), hours: 10)
makeOld(tmp.appendingPathComponent("not_ours.bin"), hours: 10)
makeOld(tmp.appendingPathComponent("LiveIn"), hours: 10)
makeOld(tmp.appendingPathComponent("LiveIn/incoming.mp4"), hours: 10)

// 共享临时区里的通用 .tmp：旧的中断下载要列，刚生成的、名字带 LC/SideStore 的不列
let staleDownload = tmp.appendingPathComponent("CFNetworkDownload_stale.tmp")
let freshDownload = tmp.appendingPathComponent("CFNetworkDownload_fresh.tmp")
let lcTmpFile = tmp.appendingPathComponent("com.kdt.livecontainer.tmp")
writeText("partial", to: staleDownload)
writeText("partial", to: freshDownload)
writeText("lc", to: lcTmpFile)
makeOld(staleDownload, hours: 10)
makeOld(lcTmpFile, hours: 10)

// —— 容器真实 tmp：LC 默认把它做成符号链接，app 删掉重建后才是真实目录
let swapTmp = swap.appendingPathComponent("tmp", isDirectory: true)
makeDir(swapTmp)
writeText("leftover", to: swapTmp.appendingPathComponent("leftover_export.tmp"))
writeText("frame", to: swapTmp.appendingPathComponent("frame_0001.bin"))
writeText("active", to: swapTmp.appendingPathComponent("active_export.tmp"))
makeOld(swapTmp.appendingPathComponent("leftover_export.tmp"), hours: 10)
makeOld(swapTmp.appendingPathComponent("frame_0001.bin"), hours: 10)

// —— 剪辑的 tmp 是符号链接（指向共享临时区）：只跳过，不能重复列
let helloTmpLink = hello.appendingPathComponent("tmp", isDirectory: true)
var helloLinkOK = false
do {
    try fm.createSymbolicLink(at: helloTmpLink, withDestinationURL: tmp)
    helloLinkOK = true
} catch {
    helloLinkOK = false
}
check(helloLinkOK, "夹具：剪辑 tmp 做成指向共享临时区的符号链接")

// —— Documents / Library/Caches 里散落的 .tmp
writeText("export", to: helloDocs.appendingPathComponent("cut_export.mov.tmp"))
writeText("fresh", to: helloDocs.appendingPathComponent("cut_export_fresh.mov.tmp"))
makeOld(helloDocs.appendingPathComponent("cut_export.mov.tmp"), hours: 10)
let swapCaches = swap.appendingPathComponent("Library/Caches", isDirectory: true)
makeDir(swapCaches)
writeText("download", to: swapCaches.appendingPathComponent("stale-download.tmp"))
makeOld(swapCaches.appendingPathComponent("stale-download.tmp"), hours: 10)

// —— 这些目录里的 .tmp 不该被扫：鼾声 nights、换脸模型包内部、编译缓存内部
let nightTmp = nights.appendingPathComponent("20260101-000000/meta.json.tmp")
writeText("tmp", to: nightTmp)
makeOld(nightTmp, hours: 10)
let modelTmp = currentArc.appendingPathComponent("Data/leftover.tmp")
writeText("tmp", to: modelTmp)
makeOld(modelTmp, hours: 10)
let compiledTmp = compiledCurrent.appendingPathComponent("fsx_arc.mlmodelc/partial.tmp")
writeText("tmp", to: compiledTmp)
makeOld(compiledTmp, hours: 10)

// —— 视频：不管叫什么、放在哪一层、落在真实 tmp / 共享临时区，都要能列出来、删得掉
let nestedDir = helloDocs.appendingPathComponent("extra", isDirectory: true)
let nestedClip = nestedDir.appendingPathComponent("nested_clip.mp4")
let nestedNew = nestedDir.appendingPathComponent("nested_new.mp4")
writeText("clip", to: nestedClip)
writeText("clip", to: nestedNew)
makeOld(nestedClip, hours: 40 * 24)
makeOld(nestedNew, hours: 2 * 24)

let outsideMovie = root.appendingPathComponent("outside-movie.mp4")
writeText("outside video", to: outsideMovie)
makeOld(outsideMovie, hours: 40 * 24)
let linkMovie = helloDocs.appendingPathComponent("link_movie.mp4")
var linkMovieOK = false
do {
    try fm.createSymbolicLink(at: linkMovie, withDestinationURL: outsideMovie)
    linkMovieOK = true
} catch {
    linkMovieOK = false
}
check(linkMovieOK, "夹具：link_movie.mp4 做成符号链接")

let renamedOutput = swapDocs.appendingPathComponent("renamed_output.mp4")
writeText("video", to: renamedOutput)
makeOld(renamedOutput, hours: 40 * 24)

let cacheVideo = swapCaches.appendingPathComponent("cache_video.m4v")
writeText("video", to: cacheVideo)
makeOld(cacheVideo, hours: 40 * 24)

let modelMovie = currentArc.appendingPathComponent("Data/fake_movie.mp4")
writeText("video", to: modelMovie)
makeOld(modelMovie, hours: 40 * 24)

let nightMovie = nights.appendingPathComponent("20260105-000000/clip.mp4")
writeText("video", to: nightMovie)
makeOld(nightMovie, hours: 40 * 24)

let swapDoneVideo = tmp.appendingPathComponent("swap_done.mp4")
let renderOutVideo = tmp.appendingPathComponent("render_out.mp4")
let renderFreshVideo = tmp.appendingPathComponent("render_fresh.mp4")
writeText("video", to: swapDoneVideo)
writeText("video", to: renderOutVideo)
writeText("video", to: renderFreshVideo)
makeOld(swapDoneVideo, hours: 10)
makeOld(renderOutVideo, hours: 10)

let clipInTmp = swapTmp.appendingPathComponent("clip_0002.mp4")
writeText("clip", to: clipInTmp)
makeOld(clipInTmp, hours: 10)

// MARK: 发现

let env = CleanerDiscovery.discover(homeHint: home, tmpDir: tmp)
check(env.insideLC, "发现：认得 LiveContainer 主目录")
let swapTarget = env.targets.first { $0.bundleID == "com.qoder.swapbench" }
let helloTarget = env.targets.first { $0.bundleID == "com.qoder.hellolc" }
check(swapTarget?.containers.count == 1, "发现：换脸只有一个容器")
check(helloTarget?.containers.count == 1, "发现：剪辑只有一个容器")
check(env.containerCount == 3, "发现：只认 3 个白名单容器（换脸/剪辑/鼾声）")
check(swapTarget?.containers.first?.appIdentifier == "com.qoder.swapbench", "发现：容器身份来自 LCContainerInfo.plist")
check(!env.targets.contains { $0.containers.contains { $0.appIdentifier == "com.kdt.livecontainer" } }, "发现：LiveContainer 不在目标里")
check(!env.targets.contains { $0.containers.contains { $0.appIdentifier.hasPrefix("com.SideStore") } }, "发现：SideStore 不在目标里")

// MARK: 扫描垃圾 + 模型

let cleaner = Cleaner(env: env)
let junkAndModel = cleaner.scan(categories: [.junk, .model], historyDays: 30)
let paths = Set(junkAndModel.items.map { $0.url.standardizedFileURL.path })
let names = Set(junkAndModel.items.map { $0.url.lastPathComponent })

check(paths.contains(swapDocs.appendingPathComponent("swap_runs.txt").path), "扫描：换脸日志在清单里")
check(paths.contains(helloDocs.appendingPathComponent("hello_log.txt").path), "扫描：剪辑日志在清单里")
check(paths.contains(snore.appendingPathComponent("Documents/snore_log.txt").path), "扫描：鼾声日志在清单里")
check(!paths.contains(swapDocs.appendingPathComponent("swap_log.txt").path), "扫描：符号链接 swap_log.txt 不进清单")
check(names.contains("old_face.mlpackage"), "扫描：旧 mlpackage 在清单里")
check(names.contains("emap.bin"), "扫描：emap.bin 在清单里")
check(paths.contains(compiledOld.path), "扫描：旧编译缓存 6.0 在清单里")
check(!names.contains("fsx_arc.mlpackage"), "扫描：当前 fsx_arc 不在清单里")
check(!names.contains("fsx_swap.mlpackage"), "扫描：当前 fsx_swap 不在清单里")
check(!names.contains("archive.part"), "扫描：archive.part 不在清单里")
check(!names.contains("version.txt"), "扫描：version.txt 不在清单里")
check(!paths.contains(compiledCurrent.path), "扫描：当前编译缓存 7.2 不在清单里")
check(!paths.contains(swapDocs.appendingPathComponent("swap_idents").path), "扫描：swap_idents 身份存档不在清单里")

check(paths.contains(tmp.appendingPathComponent("swap_old.tmp").path), "扫描：旧的 swap_ 临时文件在清单里")
check(paths.contains(tmp.appendingPathComponent("cut_old.tmp").path), "扫描：旧的 cut_ 临时文件在清单里")
check(paths.contains(tmp.appendingPathComponent("LiveIn").path), "扫描：旧的 LiveIn 目录在清单里")
check(!paths.contains(tmp.appendingPathComponent("swap_new.tmp").path), "扫描：6 小时内改过的 swap_ 文件不动")
check(!paths.contains(tmp.appendingPathComponent("not_ours.bin").path), "扫描：不认识的临时文件不列")

check(paths.contains(staleDownload.path), "扫描：共享临时区里旧的通用 .tmp 在清单里")
check(junkAndModel.items.first { $0.url.standardizedFileURL.path == staleDownload.path }?.needsConfirm == true, "扫描：判不出归属的共享 .tmp 默认不勾选")
check(junkAndModel.items.first { $0.url.standardizedFileURL.path == tmp.appendingPathComponent("swap_old.tmp").path }?.needsConfirm == false, "扫描：认识前缀的临时文件可默认勾选")
check(!paths.contains(freshDownload.path), "扫描：共享临时区里刚写的 .tmp 不动")
check(!paths.contains(lcTmpFile.path), "扫描：名字带 livecontainer 的 .tmp 不列")
check(paths.contains(swapTmp.appendingPathComponent("leftover_export.tmp").path), "扫描：容器真实 tmp 里的旧 .tmp 在清单里")
check(paths.contains(swapTmp.appendingPathComponent("frame_0001.bin").path), "扫描：容器真实 tmp 里的旧文件在清单里")
check(!paths.contains(swapTmp.appendingPathComponent("active_export.tmp").path), "扫描：容器真实 tmp 里刚写的文件不动")
check(!junkAndModel.items.contains { $0.url.path.hasPrefix(helloTmpLink.path + "/") }, "扫描：符号链接 tmp 只跳过、不跟随")
check(junkAndModel.items.filter { $0.url.lastPathComponent == "swap_old.tmp" }.count == 1, "扫描：共享 tmp 同一文件只列一次")
check(paths.contains(helloDocs.appendingPathComponent("cut_export.mov.tmp").path), "扫描：Documents 里旧的 .tmp 在清单里")
check(!paths.contains(helloDocs.appendingPathComponent("cut_export_fresh.mov.tmp").path), "扫描：Documents 里刚写的 .tmp 不动")
check(paths.contains(swapCaches.appendingPathComponent("stale-download.tmp").path), "扫描：Library/Caches 里旧的 .tmp 在清单里")
check(paths.contains(swapDoneVideo.path), "扫描：共享临时区的 swap_ 成片在清单里")
check(junkAndModel.items.first { $0.url.standardizedFileURL.path == swapDoneVideo.path }?.needsConfirm == false, "扫描：认识前缀的共享视频可默认勾选")
check(paths.contains(renderOutVideo.path), "扫描：共享临时区判不出归属的视频在清单里")
check(junkAndModel.items.first { $0.url.standardizedFileURL.path == renderOutVideo.path }?.needsConfirm == true, "扫描：判不出归属的共享视频默认不勾选")
check(!paths.contains(renderFreshVideo.path), "扫描：共享临时区刚写的视频不动")
check(paths.contains(clipInTmp.path), "扫描：容器真实 tmp 里的视频在清单里")
check(!paths.contains(nightTmp.path), "扫描：鼾声 nights 里的 .tmp 不列")
check(!paths.contains(modelTmp.path), "扫描：模型包内部的 .tmp 不列")
check(!paths.contains(compiledTmp.path), "扫描：编译缓存内部的 .tmp 不列")

check(!paths.contains(liveContainer.appendingPathComponent("Documents/swap_runs.txt").path), "扫描：LiveContainer 里的同名日志不进清单")
check(!paths.contains(sideStore.appendingPathComponent("Documents/cut_old.mov").path), "扫描：SideStore 里的文件不进清单")
check(!paths.contains(orphan.appendingPathComponent("Documents/swap_runs.txt").path), "扫描：没有 LCContainerInfo.plist 的容器不进清单")
check(junkAndModel.items.allSatisfy { !$0.url.path.contains(liveContainer.lastPathComponent) }, "扫描：清单里没有任何 LiveContainer 路径")
check(junkAndModel.items.allSatisfy { !$0.url.path.contains(sideStore.lastPathComponent) }, "扫描：清单里没有任何 SideStore 路径")
check(junkAndModel.notes.contains { $0.contains("archive.part") }, "扫描：说明里交代 archive.part 要保留")
check(junkAndModel.notes.contains { $0.contains("视频文件") }, "扫描：说明里交代共享临时区的视频")
check(junkAndModel.items.count == 17, "扫描：垃圾+模型正好 17 项（实际 \(junkAndModel.items.count)）")

// —— 历史选「全部」：不限天数，任何位置的视频都要列出来
let historyAll = cleaner.scan(categories: [.history], historyDays: 0)
let allPaths = Set(historyAll.items.map { $0.url.standardizedFileURL.path })
check(allPaths.contains(nestedClip.path), "历史全部：子目录里的视频也能列")
check(allPaths.contains(nestedNew.path), "历史全部：2 天前的视频也列（不限天数）")
check(allPaths.contains(renamedOutput.path), "历史全部：改了名的视频也能列")
check(allPaths.contains(cacheVideo.path), "历史全部：Library/Caches 里的视频也能列")
check(allPaths.contains(clipInTmp.path), "历史全部：容器真实 tmp 里的视频也能列")
check(allPaths.contains(swapDoneVideo.path), "历史全部：共享临时区的视频也能列")
check(allPaths.contains(renderOutVideo.path), "历史全部：共享临时区判不出归属的视频也能列")
check(allPaths.contains(renderFreshVideo.path), "历史全部：刚生成的视频也列（全部=不限天数）")
check(allPaths.contains(helloDocs.appendingPathComponent("cut_new.mov").path), "历史全部：不限天数时新成片也会列")
check(historyAll.items.first { $0.url.standardizedFileURL.path == swapDoneVideo.path }?.needsConfirm == true, "历史全部：共享临时区的视频默认不勾选")
check(!allPaths.contains(linkMovie.path), "历史全部：符号链接视频不列")
check(!allPaths.contains(modelMovie.path), "历史全部：模型包里的视频不列")
check(!allPaths.contains(nightMovie.path), "历史全部：鼾声 nights 里的视频不列")
check(historyAll.items.count == 11, "历史全部：正好 11 项（实际 \(historyAll.items.count)）")

// MARK: 删除垃圾 + 模型

let junkDelete = Array(junkAndModel.items)
let outcome = cleaner.delete(items: junkDelete, categories: [.junk, .model], historyDays: 30)
check(outcome.deleted == 17, "删除：垃圾+模型删掉 17 项（实际 \(outcome.deleted)）")
check(outcome.failed == 0, "删除：没有失败（实际 \(outcome.failed)）")
check(outcome.skipped == 0, "删除：没有跳过（实际 \(outcome.skipped)）")
check(!exists(swapDocs.appendingPathComponent("swap_runs.txt")), "删除：换脸日志没了")
check(!exists(helloDocs.appendingPathComponent("hello_log.txt")), "删除：剪辑日志没了")
check(!exists(snore.appendingPathComponent("Documents/snore_log.txt")), "删除：鼾声日志没了")
check(!exists(oldModel), "删除：旧模型包没了")
check(!exists(models.appendingPathComponent("emap.bin")), "删除：emap.bin 没了")
check(!exists(compiledOld), "删除：旧编译缓存 6.0 没了")
check(!exists(tmp.appendingPathComponent("swap_old.tmp")), "删除：旧 swap_ 临时文件没了")
check(!exists(tmp.appendingPathComponent("cut_old.tmp")), "删除：旧 cut_ 临时文件没了")
check(!exists(tmp.appendingPathComponent("LiveIn")), "删除：旧 LiveIn 目录没了")
check(!exists(staleDownload), "删除：共享临时区旧的通用 .tmp 没了")
check(!exists(swapTmp.appendingPathComponent("leftover_export.tmp")), "删除：容器真实 tmp 旧 .tmp 没了")
check(!exists(swapTmp.appendingPathComponent("frame_0001.bin")), "删除：容器真实 tmp 旧文件没了")
check(!exists(helloDocs.appendingPathComponent("cut_export.mov.tmp")), "删除：Documents 旧 .tmp 没了")
check(!exists(swapCaches.appendingPathComponent("stale-download.tmp")), "删除：Caches 旧 .tmp 没了")
check(!exists(swapDoneVideo), "删除：共享临时区的 swap_ 成片没了")
check(!exists(renderOutVideo), "删除：共享临时区判不出归属的视频没了")
check(!exists(clipInTmp), "删除：容器真实 tmp 里的视频没了")

check(exists(currentArc) && exists(currentSwap), "保留：当前换脸模型两个都还在")
check(exists(models.appendingPathComponent("version.txt")), "保留：version.txt")
check(exists(models.appendingPathComponent("chain.txt")), "保留：chain.txt")
check(exists(models.appendingPathComponent("archive.part")), "保留：没下完的 archive.part")
check(exists(swapDocs.appendingPathComponent("swap_idents/abc.pak")), "保留：身份存档")
check(exists(compiledCurrent), "保留：当前编译缓存 7.2")
check(exists(tmp.appendingPathComponent("swap_new.tmp")), "保留：6 小时内改过的临时文件")
check(exists(tmp.appendingPathComponent("not_ours.bin")), "保留：不认识的临时文件")
check(exists(freshDownload), "保留：共享临时区刚写的 .tmp")
check(exists(renderFreshVideo), "保留：共享临时区刚写的视频")
check(exists(linkMovie), "保留：符号链接视频本身不动")
check(exists(outsideMovie), "保留：符号链接视频指向的文件不动")
check(exists(lcTmpFile), "保留：名字带 livecontainer 的 .tmp")
check(exists(swapTmp) && exists(swapTmp.appendingPathComponent("active_export.tmp")), "保留：容器真实 tmp 目录本身和刚写的文件")
check(exists(helloDocs.appendingPathComponent("cut_export_fresh.mov.tmp")), "保留：Documents 刚写的 .tmp")
check(exists(nightTmp), "保留：nights 里的 .tmp")
check(exists(modelTmp), "保留：模型包内部的 .tmp")
check(exists(compiledTmp), "保留：编译缓存内部的 .tmp")
check(exists(helloTmpLink), "保留：容器 tmp 符号链接本身不动")
check(exists(link), "保留：符号链接本身不动")
check(exists(external), "保留：符号链接指向的文件不动")
check(exists(liveContainer.appendingPathComponent("Documents/swap_runs.txt")), "保留：LiveContainer 里的同名日志")
check(exists(sideStore.appendingPathComponent("Documents/cut_old.mov")), "保留：SideStore 里的文件")
check(exists(orphan.appendingPathComponent("Documents/swap_runs.txt")), "保留：无 plist 容器的文件")

// 手工构造一条指向 LiveContainer 的“清单项”，delete 也必须拒绝。
let evilURL = liveContainer.appendingPathComponent("Documents/swap_runs.txt")
let evil = CleanItem(
    category: .junk, appName: "LiveContainer", bundleID: "com.kdt.livecontainer",
    containerName: "44444444-LCLC", url: evilURL, displayPath: "evil", bytes: 1,
    note: "evil", isDirectory: false, minAgeHours: 0, inSharedTmp: false, containerRoot: liveContainer
)
let evilOutcome = cleaner.delete(items: [evil], categories: [.junk, .model], historyDays: 30)
check(evilOutcome.deleted == 0, "安全：伪造的 LiveContainer 项删不掉")
check(evilOutcome.skipped == 1, "安全：伪造项被重扫闸门拦下（skipped=1）")
check(exists(evilURL), "安全：LiveContainer 文件原样在")

// MARK: 历史

let history = cleaner.scan(categories: [.history], historyDays: 30)
let historyPaths = Set(history.items.map { $0.url.standardizedFileURL.path })
check(historyPaths.contains(helloDocs.appendingPathComponent("cut_old.mov").path), "历史：40 天前的剪辑成片在清单里")
check(!historyPaths.contains(helloDocs.appendingPathComponent("cut_new.mov").path), "历史：2 天前的成片不动")
check(historyPaths.contains(nights.appendingPathComponent("20260101-000000").path), "历史：最老的一晚进清单")
check(!historyPaths.contains(nights.appendingPathComponent("20260102-000000").path), "历史：meta.json 坏掉的一晚不列")
check(!historyPaths.contains(nights.appendingPathComponent("20260103-000000").path), "历史：最新 3 晚不列（03）")
check(!historyPaths.contains(nights.appendingPathComponent("20260104-000000").path), "历史：最新 3 晚不列（04）")
check(!historyPaths.contains(nights.appendingPathComponent("20260105-000000").path), "历史：最新 3 晚不列（05）")
check(history.notes.contains { $0.contains("读不出来") }, "历史：坏 meta 有说明")
check(historyPaths.contains(nestedClip.path), "历史：子目录里 40 天前的视频在清单里")
check(!historyPaths.contains(nestedNew.path), "历史：子目录里 2 天前的视频不动")
check(historyPaths.contains(renamedOutput.path), "历史：改了名的 40 天前视频在清单里")
check(historyPaths.contains(cacheVideo.path), "历史：Library/Caches 里 40 天前的视频在清单里")
check(!historyPaths.contains(linkMovie.path), "历史：符号链接视频不进清单")
check(!historyPaths.contains(modelMovie.path), "历史：模型包里的视频不进清单")
check(!historyPaths.contains(nightMovie.path), "历史：nights 里的视频不进清单")
check(history.items.count == 5, "历史：正好 5 项（实际 \(history.items.count)）")

let historyOutcome = cleaner.delete(items: history.items, categories: [.history], historyDays: 30)
check(historyOutcome.deleted == 5, "历史删除：5 项都删掉（实际 \(historyOutcome.deleted)）")
check(!exists(helloDocs.appendingPathComponent("cut_old.mov")), "历史删除：旧成片没了")
check(exists(helloDocs.appendingPathComponent("cut_new.mov")), "历史删除：新成片还在")
check(!exists(nestedClip), "历史删除：子目录里的旧视频没了")
check(exists(nestedNew), "历史删除：子目录里的新视频还在")
check(!exists(renamedOutput), "历史删除：改了名的旧视频没了")
check(!exists(cacheVideo), "历史删除：Caches 里的旧视频没了")
check(exists(linkMovie) && exists(outsideMovie), "历史删除：符号链接视频和它指向的文件都还在")
check(exists(modelMovie), "历史删除：模型包里的视频还在")
check(exists(nightMovie), "历史删除：nights 里的视频还在")
check(!exists(nights.appendingPathComponent("20260101-000000")), "历史删除：最老一晚没了")
check(exists(nights.appendingPathComponent("20260102-000000")), "历史删除：坏 meta 那一晚保留")
check(exists(nights.appendingPathComponent("20260103-000000")), "历史删除：最新 3 晚保留（03）")
check(exists(nights.appendingPathComponent("20260104-000000")), "历史删除：最新 3 晚保留（04）")
check(exists(nights.appendingPathComponent("20260105-000000")), "历史删除：最新 3 晚保留（05）")

// MARK: 图片与视频

// 现场再补一个「装了但不在白名单」的客人容器：媒体这一类要能覆盖它。
let guest = dataRoot.appendingPathComponent("77777777-GUEST", isDirectory: true)
writePlist(["appIdentifier": "com.example.guest"], to: guest.appendingPathComponent("LCContainerInfo.plist"))
let guestDocs = guest.appendingPathComponent("Documents", isDirectory: true)
let guestShot = guestDocs.appendingPathComponent("shot.PNG")
let guestClip = guestDocs.appendingPathComponent("take.mov")
let guestFresh = guestDocs.appendingPathComponent("fresh.jpg")
let guestDeep = guestDocs.appendingPathComponent("sub/deep.heic")
let guestMemo = guestDocs.appendingPathComponent("memo.txt")
writeText("x", to: guestShot)
writeText("x", to: guestClip)
writeText("x", to: guestFresh)   // 不做旧：媒体不限时间，刚出的片子也要列
writeText("x", to: guestDeep)
writeText("x", to: guestMemo)
makeOld(guestShot, hours: 1)
makeOld(guestClip, hours: 1)

let orphanShot = orphan.appendingPathComponent("Documents/orphan.png")
let lcShot = liveContainer.appendingPathComponent("Documents/lc_shot.png")
let sideShot = sideStore.appendingPathComponent("Documents/side_shot.png")
let appIcon = guestDocs.appendingPathComponent("Tool.app/icon.png")
let modelShot = currentArc.appendingPathComponent("Data/inside.png")
writeText("x", to: orphanShot)
writeText("x", to: lcShot)
writeText("x", to: sideShot)
writeText("x", to: appIcon)
writeText("x", to: modelShot)

let mediaScan = cleaner.scan(categories: [.media], historyDays: 30)
let mediaPaths = Set(mediaScan.items.map { $0.url.standardizedFileURL.path })
check(mediaPaths.contains(guestShot.path), "媒体：白名单外容器的图片进清单（大写后缀也认）")
check(mediaPaths.contains(guestClip.path), "媒体：白名单外容器的视频进清单")
check(mediaPaths.contains(guestFresh.path), "媒体：刚生成的图片也列，不限时间")
check(mediaPaths.contains(guestDeep.path), "媒体：子目录里的图片进清单")
check(!mediaPaths.contains(guestMemo.path), "媒体：文本文件不进清单")
check(!mediaPaths.contains(orphanShot.path), "媒体：无 plist 容器的图片不列")
check(!mediaPaths.contains(lcShot.path), "安全：LiveContainer 自己的图片不列")
check(!mediaPaths.contains(sideShot.path), "安全：SideStore 自己的图片不列")
check(!mediaPaths.contains(appIcon.path), "媒体：.app 内部的图片不进清单")
check(!mediaPaths.contains(modelShot.path), "媒体：模型包内部的图片不进清单")
check(mediaScan.items.allSatisfy { $0.needsConfirm }, "媒体：一律要手动确认，不默认勾选")
check(mediaScan.items.allSatisfy { $0.category == .media }, "媒体：类别都是图片与视频")
let withoutMedia = cleaner.scan(categories: [.junk, .model, .history], historyDays: 30)
check(!withoutMedia.items.contains { $0.category == .media }, "媒体：没勾这一类时一条都不列")

// 只勾图片和截图，不勾 take.mov：验证「勾了才删」。
let chosenMedia = mediaScan.items.filter {
    $0.url.standardizedFileURL.path.hasPrefix(guest.standardizedFileURL.path)
        && $0.url.lastPathComponent != "take.mov"
}
check(chosenMedia.count >= 3, "媒体：夹具里至少列出截图三项（实际 \(chosenMedia.count)）")
let mediaOutcome = cleaner.delete(items: chosenMedia, categories: [.media], historyDays: 30)
check(mediaOutcome.deleted == chosenMedia.count, "媒体删除：勾了的都删掉（\(mediaOutcome.deleted)/\(chosenMedia.count)）")
check(mediaOutcome.failed == 0, "媒体删除：白名单外容器没有被安全闸门误挡")
check(!exists(guestShot) && !exists(guestFresh) && !exists(guestDeep), "媒体删除：勾了的图片没了")
check(exists(guestClip), "媒体删除：没勾的视频还在")
check(exists(guestMemo), "媒体删除：文本文件还在")

// 伪造三条 media 项：主体容器、无 plist 容器、文本文件冒充图片。重扫闸门必须挡下。
func fakeMedia(_ url: URL, _ root: URL, _ container: String) -> CleanItem {
    CleanItem(
        category: .media, appName: "伪造", bundleID: "", containerName: container,
        url: url, displayPath: "fake", bytes: 1, note: "fake",
        isDirectory: false, minAgeHours: 0, inSharedTmp: false, containerRoot: root
    )
}
let fakeOutcome = cleaner.delete(
    items: [fakeMedia(lcShot, liveContainer, "44444444-LCLC"),
            fakeMedia(orphanShot, orphan, "66666666-NONE"),
            fakeMedia(guestMemo, guest, "77777777-GUEST")],
    categories: [.junk, .model, .media], historyDays: 30
)
check(fakeOutcome.deleted == 0, "安全：伪造的媒体项一条都没删")
check(fakeOutcome.skipped == 3, "安全：伪造项都被重扫闸门拦下（skipped=\(fakeOutcome.skipped)）")
check(exists(lcShot) && exists(orphanShot) && exists(guestMemo), "安全：主体／无 plist／文本文件都还在")

// MARK: 敏感词

let secretNote = guestDocs.appendingPathComponent("secret.txt")
writeText("抬头\n我的身份证号是 110101\n尾巴", to: secretNote)
let cleanNote = guestDocs.appendingPathComponent("clean.txt")
writeText("今天天气不错\n没有敏感词", to: cleanNote)
let idLog = swapDocs.appendingPathComponent("ids.log")
writeText("email: bob@example.com\nuserid 42\nyour id is 7", to: idLog)
let blob = guestDocs.appendingPathComponent("blob")
try? Data([0, 1, 2, 0, 3]).write(to: blob)

let textResult = TextScanner(env: env).scan(words: ["身份证", "id"])
let secretHit = textResult.hits.first { $0.url.lastPathComponent == "secret.txt" }
check(secretHit != nil, "敏感词：命中的文件被指出来")
check(secretHit?.word == "身份证", "敏感词：报出中的词")
check(secretHit?.line == 2, "敏感词：报出行号")
check(secretHit?.snippet.contains("【身份证】") == true, "敏感词：上下文里把词圈出来")
check(!textResult.hits.contains { $0.url.lastPathComponent == "clean.txt" }, "敏感词：没命中的文件不进结果")
let idHits = textResult.hits.filter { $0.url.lastPathComponent == "ids.log" }
check(idHits.count == 1 && idHits.first?.line == 3, "敏感词：纯英文按整词，userid 不算命中")
check(!textResult.hits.contains { $0.url.lastPathComponent == "blob" }, "敏感词：带空字节的文件不搜")
check(textResult.filesScanned >= 3, "敏感词：统计扫过的文件数（\(textResult.filesScanned)）")
check(textResult.notes.contains { $0.contains("命中") }, "敏感词：说明里带命中数")
let emptyWords = TextScanner(env: env).scan(words: ["  ", ""])
check(emptyWords.hits.isEmpty && emptyWords.notes.contains { $0.contains("空") }, "敏感词：词表为空时给提示不乱扫")

let normalized = SensitiveWordStore.normalized(["a", "A", " a ", "", "b"])
check(normalized == ["a", "b"], "词表：去空白、按小写去重")
check(SensitiveWordStore.isDefault(SensitiveWordStore.builtin), "词表：默认表认得出是默认")
if let suite = UserDefaults(suiteName: "cleaner.selftest.\(getpid())") {
    suite.removeObject(forKey: SensitiveWordStore.defaultsKey)
    check(SensitiveWordStore.load(suite) == SensitiveWordStore.builtin, "词表：没存过时回默认")
    SensitiveWordStore.save(["银行卡", " 银行卡 ", "门禁"], suite)
    check(SensitiveWordStore.load(suite) == ["银行卡", "门禁"], "词表：存过之后能读回来")
    SensitiveWordStore.save(SensitiveWordStore.builtin, suite)
    check(suite.dictionaryRepresentation()[SensitiveWordStore.defaultsKey] == nil, "词表：改回默认时清掉存档")
} else {
    check(false, "词表：拿得到独立 UserDefaults")
}

// MARK: 发电脑 / 取回结论

let reportItem = CleanItem(
    category: .history, appName: "剪辑", bundleID: "com.qoder.hellolc",
    containerName: "22222222-BBBB", url: helloDocs.appendingPathComponent("cut_new.mov"),
    displayPath: "剪辑｜Documents/cut_new.mov", bytes: 3, note: "test",
    isDirectory: false, minAgeHours: 720, inSharedTmp: false, containerRoot: hello
)
let reportText = CleanerReportBuilder.make(
    items: [reportItem], notes: ["说明"], categories: [.junk, .history],
    historyDays: 0, lcHome: "/lc"
)
check(reportText.contains("\"kind\" : \"cleaner-scan\""), "发电脑：清单带格式标记")
check(reportText.contains("\"historyDays\" : 0"), "发电脑：清单带扫描范围")
check(reportText.contains(helloDocs.appendingPathComponent("cut_new.mov").path), "发电脑：清单带完整路径")
check(reportText.contains("\"app\" : \"剪辑\""), "发电脑：清单带 app 名")

let verdictJSON = """
{"generatedAt":"2026-11-05T09:00:00Z","items":[
 {"path":"\(helloDocs.appendingPathComponent("cut_new.mov").path)","verdict":"keep","reason":"最新成片"},
 {"path":"\(nights.appendingPathComponent("20260105-000000").path)","verdict":"delete","reason":"旧一晚"}
]}
"""
let verdictFile = verdictJSON.data(using: .utf8)
    .flatMap { try? JSONDecoder().decode(CleanerVerdictFile.self, from: $0) }
check(verdictFile?.items.count == 2, "取结论：能解出两条")
let verdictMap = CleanerVerdictMap(file: verdictFile ?? CleanerVerdictFile(generatedAt: "", items: []))
check(verdictMap[helloDocs.appendingPathComponent("cut_new.mov").path]?.kind == .keep, "取结论：按完整路径对上「保留」")
check(verdictMap[nights.appendingPathComponent("20260105-000000").path]?.kind == .delete, "取结论：按完整路径对上「可删」")
check(verdictMap["/nonexistent"] == nil, "取结论：清单外的路径不认")

// MARK: 判决

if failures == 0 {
    print("CLEANER-VERDICT PASS")
    exit(0)
} else {
    print("CLEANER-VERDICT FAIL \(failures) 条")
    exit(1)
}
