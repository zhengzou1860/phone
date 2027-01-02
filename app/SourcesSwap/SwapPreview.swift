import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreML
import CoreVideo
import Foundation
import UIKit
import Vision

/// 预览档：按目标表把画面里的 1–3 张目标脸各换成各自的替换脸。只看、不导出，手机侧一个字节的文件都不写。
///
/// 这一条为什么能一帧一帧地过：身份全在 ② 那一步归一化后的 512 维向量里、与帧无关，
/// 换一个人只要把 latent 换一下（几百字节，不读盘），所以一帧都不必缓存
/// ⇒ 长度上没有「超过 3 分钟就不行」那道墙。
///
/// 多人：检测本来就是一次出所有脸；身份只在一条轨迹开头算一次（新轨迹＝换人、出画再回来、切镜头），
/// 之后按上一格的框 IoU／中心距离接着认。一帧里有几张目标脸就各跑一次换脸网。
///
/// 每一帧的钱几乎全在那一张 30 GMAC 的换脸网上：其余各步（检测、裁 256、贴回）合起来只有几毫秒，
/// 而这一张按 CPU 跑是一秒到几秒一格 ⇒ 这一条链路的算力单元默认跟界面那格（0.40 起钉 CPU，可以手动换）。
/// 进链仍钉在 640 那一档：取样与回贴都按像素数走，小窗比成片便宜的就是这一截。
///
/// 减帧口径：解码不跳，只有每 1/16 秒挑最贴近的那一帧真换，其余帧沿用上一格画面。
/// 这一条是当场检测、没有整片对称平滑：边上会比成片抖。
final class SwapPreview {

    struct Cfg {
        var units: MLComputeUnits = .cpuOnly
        var unitsTxt = "CPU(cpuOnly)"
        var fpsTarget: Double = 16
        var longEdge = 640
    }

    /// 界面挂的口子：出画、点这一下的那句答案（只在被挡／开跑／停下时递，跑动中的逐秒实况不往这里走）、
    /// 进流水、停下来的那一句（连带这条素材的秒数＝滑杆的范围）
    var render: ((UIImage) -> Void)?
    var log: ((String) -> Void)?
    var onFinish: ((String, Double) -> Void)?
    /// 滑杆用的数字口径：（现在播到第几秒, 这条素材共几秒）。界面不许去解析上面那行字。
    var onProgress: ((Double, Double) -> Void)?
    /// 这一趟目标表装成什么样：只有整张表都验过、真开跑才回话
    var onPerson: ((String) -> Void)?

    private enum Outcome { case stop, ended, seek(Double) }

    private static let ci = CIContext(options: [.cacheIntermediates: false])

    private let q = DispatchQueue(label: "swap.preview")
    private let lock = NSLock()
    private var stopping = false
    private var seekTo: Double?
    /// 全屏那一档要不要左右眼（nil＝不要：小窗预览永远单眼，只有 cover 挂着时界面才给非 nil）
    private var sbs: SwapSbs.Cfg?
    private var pendingCast: [SwapCastMember] = []
    private var cfg = Cfg()
    private var busy = false

    // 下面这些只在 q 那条线程上读写，界面不许碰
    private var engine: FsxEngine?
    private var engineUnits: MLComputeUnits?
    private var usedMember = -1
    private var rep: [String] = []
    private var work: CVPixelBuffer?
    private var held: CVPixelBuffer?
    /// 左右眼那一块上屏缓冲（2 倍宽），攒着重复用；尺寸变了才重造
    private var sbsBuf: CVPixelBuffer?
    private var sbsW = 0, sbsH = 0, sbsFail = 0
    private var frameW = 0, frameH = 0
    private var att = [Float](), face = [Float]()
    private var c112 = [Float](repeating: 0, count: 3 * FsxGeo.side112 * FsxGeo.side112)
    private var pasteScratch = FsxGeo.PasteScratch()
    private var decodeMs: [Double] = [], detectMs: [Double] = [], warpMs: [Double] = []
    private var frameMs: [Double] = [], pasteMs: [Double] = [], swapMs: [Double] = []
    private var nSwap = 0, nPub = 0, nFaces = 0, nDecode = 0, noFace = 0, unmatched = 0
    private var smallFace = 0, mirror = 0, fitFail = 0, netFail = 0, nTracks = 0
    /// 多人镜头的三笔账：一格见到 ≥2 张脸／其中认到 ≥2 张目标脸／真只画上 1 张
    private var nMultiDet = 0, nMultiSwap = 0, nMultiHalf = 0
    /// 被手性闸门挡下的帧分两拨：点是从 Vision 五官来的、还是只按脸框猜的
    private var mirrorReal = 0, mirrorGuess = 0
    /// 画面停住（这一格没换新东西）的最长一段素材秒数、和超过 0.25 s 的次数：卡顿先量出来再说话
    private var gapN = 0, gapMax = 0.0
    private var pointSrc = "—"
    private var duration = 0.0
    /// 预览的那一条声音：素材副本里的音轨交给 AVPlayer 只放音频（不吃 mp4 里的 lpcm 那档见 audioStart），
    /// 画面这条钟慢下来就由它等一等
    private var audio: AVPlayer?
    /// ②那一条是从链接边下边读来的才有值（nil＝本地副本，读到尾就是片尾）。
    /// 它只回答一件事：这份文件的末尾此刻是真的末尾，还是字节还没到。
    private var stream: SwapStore.Streamer?

    private struct PTrack {
        var id: Int
        var member: Int
        var cos: Double
        var lastBox: CGRect
        var lastSec: Double
        var samples: Int
        var sampleAt: Double
    }

    private struct PFace {
        var pl: FsxGeo.Placed
        var member: Int
    }

    // MARK: - 界面进来的三条口

    /// 起一趟预览。返回 ""＝已经开跑；否则是当场拒绝的理由。
    /// 目标表就是这一刻定下来的，一整趟不换：要改是「停预览」→改表→再「开始预览」。
    func start(video: URL, members: [SwapCastMember], cfg newCfg: Cfg,
               stream newStream: SwapStore.Streamer? = nil) -> String {
        lock.lock()
        if busy { lock.unlock(); return "预览正跑着，先点「停预览」" }
        guard FileManager.default.fileExists(atPath: video.path) else {
            lock.unlock()
            return "②那份视频副本上一趟已经还掉了，重新点②选一条"
        }
        guard !members.isEmpty else {
            lock.unlock()
            return "目标表是空的：先上传目标人脸图片，再给它选一张替换脸"
        }
        for (i, m) in members.enumerated() {
            let tn = FsxEngine.norm(m.targetEmb), sn = FsxEngine.norm(m.sourceEmb)
            if m.targetEmb.count != FsxNets.embDim || tn <= 0.5 {
                lock.unlock()
                return "目标\(i + 1) 的特征用不了（\(m.targetEmb.count) 维／模长 \(String(format: "%.3f", tn))），重新选那张目标照片"
            }
            if m.sourceEmb.count != FsxNets.embDim || sn <= 0.5 {
                lock.unlock()
                return "目标\(i + 1) 的替换脸「\(m.sourceLabel)」用不了（\(m.sourceEmb.count) 维／模长 \(String(format: "%.3f", sn))），重新选一个替换脸"
            }
        }
        cfg = newCfg
        stream = newStream
        stopping = false
        seekTo = nil
        pendingCast = members
        busy = true
        lock.unlock()
        q.async { [weak self] in self?.drive(video: video) }
        return ""
    }

    func stop() { lock.lock(); stopping = true; lock.unlock() }

    /// 拖滑杆：重开 reader 跳到那一秒（预览不缓存画面，拖回去就是把那一秒重算一遍）。
    /// 边下边读那一条多夹一刀：拖到字节还没到的那一秒，reader 只看得到盘上那一段、会起不来，
    /// 所以夹到「已下到的比例 × 时长」再留 2 %（拖过头就是弹回这一秒）。
    /// 对面不报 Content-Length 时 frac 是 -1，夹不住——那种链接拖过头靠 pass 里重开那一跳接回来。
    func seek(_ sec: Double) {
        lock.lock()
        var s = max(0, sec)
        if let st = stream, st.growing, st.frac > 0 {
            s = min(s, max(0, duration * st.frac * 0.98))
        }
        seekTo = s
        lock.unlock()
    }

    /// 全屏那一档要不要左右眼：nil＝单眼（小窗预览一直是）。滑杆松手时把三个数换进来，
    /// 拖着不许连续发——每一格都要重算一遍 0.46 Mpx 的重采样（VR3D 那边也是松手才落地）。
    func setStereo(_ cfg: SwapSbs.Cfg?) { lock.lock(); sbs = cfg; lock.unlock() }

    var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return busy
    }

    private func snapCfg() -> Cfg {
        lock.lock()
        defer { lock.unlock() }
        return cfg
    }

    private func snapCast() -> [SwapCastMember] {
        lock.lock()
        defer { lock.unlock() }
        return pendingCast
    }

    // MARK: - 跑

    /// 只有拖进度条要重开一趟 pass（换 reader 跳到那一秒）
    private func drive(video: URL) {
        rep = []      // 一趟一份报告：不清就会把上一趟的整份日志背在身上，越跑越长
        let cast = snapCast()
        var sec = 0.0
        while true {
            let r = pass(video: video, fromSec: sec, cast: cast)
            var again = true
            switch r {
            case .stop, .ended:
                again = false
            case .seek(let s):
                sec = s
            }
            if !again {
                finishRun(r)
                return
            }
        }
    }

    private func finishRun(_ r: Outcome) {
        lock.lock(); busy = false; pendingCast = []; lock.unlock()
        // 停下来的那一刻把两张网和两块整幅缓冲交回去：出片那条自己还要装一份引擎，
        // 预览留着不放就是把下一次「开始换脸」顶到它自己的足迹闸门上
        engine = nil
        engineUnits = nil
        usedMember = -1
        work = nil
        held = nil
        let tail: String
        switch r {
        case .stop: tail = "预览停了"
        case .ended: tail = "预览跑到这条素材末尾"
        case .seek: tail = ""
        }
        if !tail.isEmpty { say(tail) }
        // 链接还没下完就把这一趟收了（点停／走到我们认的末尾）：掐掉，别让下载在后台白跑。
        // 临时件留在盘上——重开预览还能接着用，旧那批由界面那条清扫一起还。
        if let st = stream {
            if st.growing {
                st.cancel()
                say("预览 收尾：这条链接没下完就停了 \(st.line())｜临时件留在 \(st.dst.lastPathComponent)")
            } else if !st.note.isEmpty {
                say("预览 收尾：\(st.note)｜\(st.line())｜临时件留在 \(st.dst.lastPathComponent)")
            }
            lock.lock(); stream = nil; lock.unlock()
        }
        let txt = rep.joined(separator: "\n")
        let d = duration
        DispatchQueue.main.async { [weak self] in
            self?.onFinish?(tail.isEmpty ? txt : tail + "\n" + txt, d)
        }
    }

    /// 等这份还在长的临时件「读得出轨道」。返回 false＝等崩了，原因已经写进流水。
    /// 判据就是 SwapSource 自己要的那一样东西：视频轨在不在。轨道一出来，尺寸／时长／变换跟着就有。
    ///
    /// 两种收尾差很远，得分开说：faststart（索引在头）一两秒就过；索引压在文件尾的那种
    /// mp4 要等整份下完才读得出轨道，这不算失败，只是白等——过了 6 s 就把这句话递出去，
    /// 不然界面上只看得到「没反应」。
    private func waitReadable(_ st: SwapStore.Streamer, _ video: URL) -> Bool {
        let t0 = seconds()
        var lastSay = -10.0
        while true {
            if pollStop() { say("预览 等轨道时点了停预览"); return false }
            if !AVURLAsset(url: video).tracks(withMediaType: .video).isEmpty {
                say("预览 这条链接读得出轨道了 \(st.line())｜等了 \(String(format: "%.1f", seconds() - t0)) s")
                return true
            }
            if !st.growing {
                say("预览 这条链接读不出轨道｜\(st.line())｜\(st.note.isEmpty ? "字节到齐了还不是片子（多半贴成了网页或别的格式）" : st.note)")
                return false
            }
            let waited = seconds() - t0
            if waited > 600 { say("预览 等这条链接等了 \(Int(waited)) s 还没轨道，不等了"); return false }
            if seconds() - lastSay > 4 {
                lastSay = seconds()
                let hint = waited > 6
                    ? "｜过了 6 s 还没轨道：这条多半把索引压在文件尾（非 faststart），得等整份下完才读得出" : ""
                say("预览 等这条链接读出轨道 已等 \(String(format: "%.0f", waited)) s \(st.line())\(hint)")
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
    }

    /// 取下一格。本地副本＝拿不到就是到尾了；边下边读那份还在长时，空一格多半只是字节没到，
    /// 等 3 s 再试（比看门狗短一档：真断了由 close 把 growing 落下来，这里不会白等）
    private func pull(_ vOut: AVAssetReaderVideoCompositionOutput) -> CMSampleBuffer? {
        guard let st = stream, st.growing else { return vOut.copyNextSampleBuffer() }
        let until = seconds() + 3.0
        while true {
            if let sb = vOut.copyNextSampleBuffer() { return sb }
            if !st.growing { return nil }
            if seconds() > until { return nil }
            Thread.sleep(forTimeInterval: 0.2)
        }
    }

    private func pass(video: URL, fromSec: Double, cast: [SwapCastMember]) -> Outcome {
        let c = snapCfg()
        if engine == nil || engineUnits != c.units {
            say("预览装两张网 units=\(c.unitsTxt)｜足迹 \(SwapFacts.footprintMB()) MB")
            let got = FsxEngine.load(units: c.units) { self.say($0) }
            guard let e = got.engine else {
                say("预览装网失败：\(got.note)")
                return .stop
            }
            engine = e
            engineUnits = c.units
            // 新装的那份引擎身上没带身份：不清零的话同一位会以为 latent 还在，每帧都画不出
            usedMember = -1
        }
        guard let engine = engine else { return .stop }
        // 贴链接那一条：这份文件还在长。先等它「读得出轨道」，再交给 SwapSource——
        // 那边是同步读 tracks 的，轨道没到就只会回一句「没有视频轨」，那句在这儿看得见原因
        if let st = stream, !waitReadable(st, video) { return .stop }
        guard let src = SwapSource(url: video, longEdge: c.longEdge, onLine: { self.say($0) }) else {
            say("预览 这条片子读不出（见上面几行）")
            return .stop
        }
        duration = src.duration
        let dur = src.duration
        progress(min(max(0, fromSec), dur), dur)
        frameW = src.outW
        frameH = src.outH
        let side = FsxGeo.sideSwap
        guard let dst = SwapTech.pixelBuffer(src.outW, src.outH).pb,
              let hd = SwapTech.pixelBuffer(src.outW, src.outH).pb else {
            say("预览 建不出 \(src.outW)x\(src.outH) 的小窗缓冲")
            return .stop
        }
        work = dst
        held = hd
        att = [Float](repeating: 0, count: 3 * side * side)
        face = [Float](repeating: 0, count: 3 * side * side)
        decodeMs = []; detectMs = []; warpMs = []; frameMs = []
        pasteMs = []; swapMs = []
        nSwap = 0; nPub = 0; nFaces = 0; nDecode = 0; noFace = 0; unmatched = 0
        smallFace = 0; mirror = 0; fitFail = 0; netFail = 0; nTracks = 0
        nMultiDet = 0; nMultiSwap = 0; nMultiHalf = 0
        mirrorReal = 0; mirrorGuess = 0; gapN = 0; gapMax = 0

        guard let reader = try? AVAssetReader(asset: src.asset) else { say("预览 reader 建不起来"); return .stop }
        // 不读 asset.start：这一版 SDK 里 AVURLAsset 没有 start 这个成员（出片那条也一直按 0 起算），
        // 而这里的秒数本来就是拿头一块 PTS 当原点算的，timeRange 只要圈住「从这一秒到末尾」就够
        let from = CMTimeMakeWithSeconds(min(max(0, fromSec), max(0, src.duration - 0.05)), preferredTimescale: 600)
        let to = CMTimeMakeWithSeconds(src.duration, preferredTimescale: 600)
        if CMTimeCompare(to, from) > 0 { reader.timeRange = CMTimeRange(start: from, end: to) }
        let vOut = AVAssetReaderVideoCompositionOutput(
            videoTracks: [src.track],
            videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        vOut.videoComposition = src.vc
        reader.add(vOut)
        guard reader.startReading() else {
            say("预览 reader 起不来：\(reader.error?.localizedDescription ?? "-")")
            return .stop
        }
        let req = VNDetectFaceLandmarksRequest()
        audioStart(video, at: fromSec)
        // 格距从 1/16 s 起，算不过来按实测单价放稀（见每格末尾）：一张换脸网 128 ms，
        // 16 格/秒要 2.4 s 算 1 s 素材，A13 的 CPU 给不出这个数。硬按 16 格跑就是 11-05 那一趟：
        // 素材每 1 s 只走 0.56 s，看着又慢又顿。
        let baseTick = 1.0 / max(1.0, c.fpsTarget)
        var tick = baseTick
        var cellAvg = 0.0
        let fps = max(1.0, src.fps)
        say("预览开跑 进链 \(src.outW)x\(src.outH)｜从 \(String(format: "%.2f", fromSec)) s"
            + "｜格距 1/\(String(format: "%.0f", c.fpsTarget)) s 起，按实测单价自动放稀（目标：素材 1 s 走 1 s）"
            + "｜目标表 " + castLabel(cast))
        confirm(castLabel(cast))

        var nextCellSec = fromSec
        var tracks: [PTrack] = []
        var nextTrack = 0
        var basePTS: CMTime = .zero
        var haveBase = false
        var anchorWall = 0.0, anchorSec = fromSec
        var started = false
        var lastStat = -10.0
        var lastSec = fromSec
        let wall0 = seconds()
        var lastPub = fromSec
        var outcome = Outcome.ended
        /// 边下边读时「读到过尾」重开 reader 接回去的次数：一次打嗝一跳，20 次够跨过十几秒的断流，
        /// 再多就是这条链接真的不行了，别在重开里绕圈
        var resumes = 0

        while true {
            var done = false
            var sleepTo = 0.0
            autoreleasepool {
                if pollStop() { outcome = .stop; done = true; return }
                if let s = pollSeek() { outcome = .seek(s); done = true; return }

                let td = ns()
                guard let sb = pull(vOut) else {
                    // 字节还在长却拿不到帧＝reader 自己先撞过一回报「到尾」，它把那次 EOF 记在心里了，
                    // 光等不会活过来：重开一趟从这一秒接上。本地副本（stream 为 nil）不走这一条，照旧收尾。
                    if let st = stream, st.growing, resumes < 20 {
                        resumes += 1
                        say("预览 这条链接读到过尾 \(st.line())⇒ 重开 reader 从 "
                            + String(format: "%.2f", lastSec) + " s 接上（第 \(resumes) 次）")
                        outcome = .seek(lastSec + 0.05)
                        done = true
                        return
                    }
                    outcome = .ended
                    done = true
                    return
                }
                defer { CMSampleBufferInvalidate(sb) }
                guard reader.status == .reading, let pb = CMSampleBufferGetImageBuffer(sb) else {
                    if let st = stream, st.growing, reader.status != .reading, resumes < 20 {
                        resumes += 1
                        say("预览 reader 断了（\(reader.error?.localizedDescription ?? "-")）而字节还在长 "
                            + st.line() + "⇒ 重开接上（第 \(resumes) 次）")
                        outcome = .seek(lastSec + 0.05)
                        done = true
                        return
                    }
                    outcome = .ended
                    done = true
                    return
                }
                nDecode += 1
                decodeMs.append(msFrom(td))
                let pts = CMSampleBufferGetPresentationTimeStamp(sb)
                if !haveBase { basePTS = pts; haveBase = true }
                let sec = CMTimeGetSeconds(CMTimeSubtract(pts, basePTS)) + fromSec
                lastSec = sec
                if !started { anchorWall = seconds(); anchorSec = sec; started = true }

                if sec + 0.001 >= nextCellSec {
                    nextCellSec = sec + tick
                    let ts = ns()
                    let t1 = ns()
                    let (obs, derr) = SwapVision.faces(pb, req)
                    if !derr.isEmpty { say("预览检测抛错：\(derr)") }
                    detectMs.append(msFrom(t1))
                    // 连着 0.3 s 素材没再见到才当归档：Vision 偶尔漏一格，丢早了同一个人会被切成
                    // 两条轨迹、每条都重认一次，轨迹边界上还会来回换人。出画再回来仍会另起一条、重新认一次。
                    // 按素材秒数而不是格数：格距现在会跟着单价放稀（16 格/秒 → 最稀 2.5 格/秒），
                    // 按格数算的话格距一变，归档窗口就跟着从 0.25 s 漂到 1.6 s。
                    tracks.removeAll { sec - $0.lastSec > 0.30 }
                    if SwapVision.yTopLeftOrigin == nil,
                       let l = SwapVision.largest(obs, w: frameW, h: frameH),
                       let line = SwapVision.settleOriginStrict(face: obs[l.index]) {
                        say("预览 y 原点靠第 \(nDecode) 帧这一帧判出来：\(line)")
                    }

                    var used = Set<Int>()
                    var faces: [PFace] = []
                    var seen = 0
                    // 量身份的门槛：一条定死的绝对线，和整片那趟同一个数，不按预览小窗折算
                    let idFloor = SwapCast.identMinPx
                    for o in obs {
                        let box = SwapVision.pixelBox(o.boundingBox, frameW, frameH)
                        let sd = Double(min(box.width, box.height))
                        if sd < 12 { continue }
                        seen += 1
                        let (p, pn) = SwapVision.sendPoints(face: o, w: frameW, h: frameH)
                        guard p.count == 5, let pl = FsxGeo.place(pts: p, src: pn, shortSide: sd) else {
                            fitFail += 1
                            continue
                        }
                        pointSrc = pl.src
                        if pl.mirrored {
                            mirror += 1
                            if pl.src == "框猜" { mirrorGuess += 1 } else { mirrorReal += 1 }
                            // 这一格挡掉的到底是些什么点：把原值写进报告，下一轮判镜像这条闸门就不用再猜
                            if mirror <= 5 {
                                let ptTxt = pl.pts.map { String(format: "%.0f,%.0f", $0.x, $0.y) }.joined(separator: " ")
                                say("预览 \(String(format: "%.2f", sec)) s 这帧手性与模板相反（y 口径判反）"
                                    + "｜叉 \(String(format: "%.0f", pl.chir.nose))／\(String(format: "%.0f", pl.chir.mouth))"
                                    + "｜点位 \(pl.src)｜短边 \(String(format: "%.0f", pl.shortSide)) px"
                                    + "｜小窗 \(frameW)x\(frameH)｜5 点 \(ptTxt)→这格不换")
                            }
                            continue
                        }
                        var best = -1
                        var bestIoU = 0.0
                        for (ti, t) in tracks.enumerated()
                        where !used.contains(t.id) && SwapVision.sameScale(box, t.lastBox) {
                            let v = iou(box, t.lastBox)
                            if v > bestIoU { bestIoU = v; best = ti }
                        }
                        // 框跳得快时 IoU 会掉到 0.25 以下：再按中心距离捞一次，同一个人别被切成好几条轨迹
                        if best < 0 || bestIoU < 0.25 {
                            var near = -1
                            var nearD = Double.greatestFiniteMagnitude
                            for (ti, t) in tracks.enumerated()
                            where !used.contains(t.id) && SwapVision.sameScale(box, t.lastBox) {
                                let dx = Double(box.midX - t.lastBox.midX)
                                let dy = Double(box.midY - t.lastBox.midY)
                                let d = (dx * dx + dy * dy).squareRoot()
                                let lim = 0.6 * max(Double(box.width), Double(box.height), Double(t.lastBox.width))
                                if d <= lim, d < nearD { nearD = d; near = ti }
                            }
                            if near >= 0 { best = near; bestIoU = 0.25 }
                        }
                        var member = -1
                        if best >= 0, bestIoU >= 0.25 {
                            used.insert(tracks[best].id)
                            var t = tracks[best]
                            t.lastBox = box
                            t.lastSec = sec
                            // 轨迹开头那一格可能是运动糊的：隔 0.6 s 素材再认一次，余弦更高的那次说了算。
                            // 够不到 idFloor 的框多半不是脸：隔 0.6 s 素材再采一次身份，余弦更高的那次说了算
                            if t.samples < 2, sec >= t.sampleAt, sd >= idFloor {
                                let got = identify(pb, pl: pl, engine: engine, cast: cast, sd: sd)
                                if got.member >= 0, got.cos > t.cos {
                                    t.member = got.member
                                    t.cos = got.cos
                                    if got.cos > -8 {
                                        say("预览 轨迹 \(t.id) 第 \(nDecode) 帧复采 → "
                                            + "\(cast[got.member].sourceLabel) 余弦 \(String(format: "%.3f", got.cos))")
                                    }
                                }
                                t.samples += 1
                                t.sampleAt = sec + 0.6
                            }
                            member = t.member
                            tracks[best] = t
                        } else {
                            // 够不到 idFloor 的框不认：这一格不量身份，轨迹先留着，等它长到门槛再采
                            let canId = sd >= idFloor
                            let got = canId ? identify(pb, pl: pl, engine: engine, cast: cast, sd: sd)
                                            : (member: -1, best: -1, cos: -9.0, second: -9.0)
                            member = got.member
                            tracks.append(PTrack(id: nextTrack, member: member, cos: got.cos,
                                                 lastBox: box, lastSec: sec,
                                                 samples: canId ? 1 : 0,
                                                 sampleAt: canId ? sec + 0.6 : sec))
                            nextTrack += 1
                            if !canId {
                                say("预览 新轨迹 \(nextTrack - 1) 第 \(nDecode) 帧（\(String(format: "%.2f", sec)) s）短边 "
                                    + String(format: "%.0f", sd) + " px｜不是脸，先不认（要 "
                                    + String(format: "%.0f", idFloor) + " px）→ 不动")
                            } else if got.cos > -8 {
                                // 糊的那一档（短边够不到 blurPx）把第二名一起写出来：判它的就是界面那道＋领先次近，
                                // 印出来才有真值可核对（0.44 那份是被 0.45 闸门切出来的，环形论证不算数）
                                say("预览 新轨迹 \(nextTrack - 1) 第 \(nDecode) 帧（\(String(format: "%.2f", sec)) s）短边 "
                                    + String(format: "%.0f", sd) + " px｜最近 \(got.best >= 0 ? cast[got.best].targetLabel : "—")"
                                    + " 余弦 \(String(format: "%.3f", got.cos))"
                                    + (sd < SwapCast.blurPx
                                       ? "｜次近 \(String(format: "%.3f", got.second))（糊档还要领先 "
                                         + String(format: "%.2f", SwapCast.matchMargin) + "）" : "")
                                    + (member >= 0 ? " → 换成「\(cast[member].sourceLabel)」" : " → 目标表外、不动"))
                            }
                        }
                        // 两笔账分开：太小＝补丁贴出来也没用；表外＝量过、跟目标表都不像。
                        // 先前这两条顺序反了，「没量」全记进「表外」，报告看不出挡下来的到底是哪一道门。
                        if sd < SwapCast.identMinPx {
                            smallFace += 1
                            continue
                        }
                        if member < 0 {
                            unmatched += 1
                            continue
                        }
                        faces.append(PFace(pl: pl, member: member))
                    }
                    var painted = 0
                    // 多人镜头这笔账要单独留：下一趟报告得说清「一张格里有几张脸」和「真换了几张」，
                    // 不然又只能靠猜——这一版之前的毛病正是把没量的和认不出的记在同一笔里。
                    if seen >= 2 { nMultiDet += 1 }
                    if faces.count >= 2 { nMultiSwap += 1 }
                    if !faces.isEmpty {
                        if SwapTech.copyRows(from: pb, to: hd) {
                            painted = compose(engine, faces: faces, cast: cast)
                            if painted > 0 { nSwap += 1 } else { netFail += 1 }
                            if seen >= 2 && painted == 1 { nMultiHalf += 1 }
                        } else {
                            netFail += 1
                        }
                    } else if obs.isEmpty {
                        noFace += 1
                    }
                    // 没换到脸也把这一格原片递出去。以前只递换过的格：目标不在画面的那几秒
                    // 界面一直摆着上一张带补丁的旧图（上机 11-05 最长 9.18 s），看着既卡，
                    // 又像那块补丁自己在画面上飘——其实画面根本没往前走。
                    publish(painted > 0 ? dst : pb)
                    nPub += 1
                    // 格距放稀到 0.4 s 是故意的（算不过来就跳帧保速度），不算卡住：
                    // 这里只记超过 0.5 s 的停顿，那才是真被什么事挡住了。
                    let hold = sec - lastPub
                    if hold > 0.5 { gapN += 1; gapMax = max(gapMax, hold) }
                    lastPub = sec
                    audioSync(sec)
                    nTracks = max(nTracks, tracks.count)
                    let cellWall = msFrom(ts)
                    swapMs.append(cellWall)
                    // 这一格真换过脸 ⇒ 用它的墙钟给下一格定格距：算得比 1/16 s 慢就放稀，
                    // 放到「1 s 素材≈1 s 墙钟」为止（×1.08 补上跳帧本身要读的那几格）。
                    // 没换脸的格只有检测＋递画面，便宜，格距立刻收回 1/16 s，画面就不会白白变稀。
                    if painted > 0 {
                        cellAvg = cellAvg <= 0 ? cellWall : cellAvg * 0.8 + cellWall * 0.2
                        tick = min(0.4, max(baseTick, cellAvg / 1000 * 1.08))
                    } else {
                        cellAvg *= 0.85
                        tick = baseTick
                    }
                }
                sleepTo = anchorWall + (sec - anchorSec)
                if sec - lastStat >= 1.0 {
                    lastStat = sec
                    progress(sec, src.duration)
                }
            }
            if done { break }
            let now = seconds()
            if sleepTo > now { Thread.sleep(forTimeInterval: min(0.2, sleepTo - now)) }
        }
        reader.cancelReading()
        audioStop()
        reportPrice(c: c, wall: seconds() - wall0, play: lastSec - fromSec, fps: fps)
        return outcome
    }

    /// 开声音：读的就是 ②那一条副本的音轨（选片时是整份文件原样拷进临时目录，音轨跟着一起进来），不另找文件。
    /// 类别钉 .playback：静音拨片压不住它——全屏横屏里要的就是这个，拨片在下面也能只靠音量键调大小。
    ///
    /// 为什么不用 AVAudioPlayer：它不吃 mp4 里的 lpcm。STS 那条换声线真机上 AAC 编码每次都
    /// `Cannot Encode Media`（-11861），四组口径退到 mp4+PCM（16 kHz 单声道 16 bit）才出得来片，
    /// 于是相册（AVPlayer）有声、我们这边一句「读不出音轨」就没声了。换成 AVPlayer 只放音轨：
    /// 把音轨插进一条只含音频的 composition，画面一帧都不解，钟还是我们自己这条。
    private func audioStart(_ url: URL, at sec: Double) {
        audioStop()
        var note = ""
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            note = "｜会话没开成：\(error.localizedDescription)"
        }
        // 先把音轨自己的数写进报告：条数、子类型、采样率声道、起点。没声音时靠这一行分清
        // 「这条片子压根没音轨」和「有音轨但这一档播放器不收」。整份文件是字节级拷进来的，不是我们丢了音轨。
        let asset = AVURLAsset(url: url)
        say("预览 声音查档 \(url.lastPathComponent) \(asset.audioTrackNote())\(note)")
        guard let at = asset.tracks(withMediaType: .audio).first else {
            say("预览 没声音：这条片子没有音轨")
            return
        }
        let comp = AVMutableComposition()
        guard let ct = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            say("预览 没声音：只含音轨的 composition 建不出来")
            return
        }
        do {
            // 起点归到 0：画面这条一直按 0 起算（见上面 reader 那段），音轨自带的偏移不跟着搬
            try ct.insertTimeRange(at.timeRange, of: at, at: .zero)
        } catch {
            let e = error as NSError
            say("预览 没声音：音轨插不进 composition \(e.domain) #\(e.code)｜\(e.localizedDescription)")
            return
        }
        let item = AVPlayerItem(asset: comp)
        let p = AVPlayer(playerItem: item)
        // 画面算不过来时由 audioSync 按住它，别让播放器自己再等一轮缓冲
        p.automaticallyWaitsToMinimizeStalling = false
        p.seek(to: CMTime(seconds: max(0, sec), preferredTimescale: 600),
               toleranceBefore: .zero, toleranceAfter: .zero)
        p.play()
        audio = p
        let dur = CMTimeGetSeconds(at.timeRange.duration)
        say("预览 声音开成（AVPlayer 只放音轨）音轨长 \(String(format: "%.2f", dur)) s"
            + "｜这格从 \(String(format: "%.2f", sec)) s 起播｜起播状态 \(p.timeControlStatus.rawValue)"
            + (item.error.map { "｜item 报错 \($0.localizedDescription)" } ?? ""))
    }

    private func audioStop() {
        audio?.pause()
        audio = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// 每一格对一次表：声音超前＝画面算不过来，把它按住等画面（声音跑到画面前面比静音难看得多）；
    /// 画面反过来超前 0.6 s 以上（拖完滑杆重开 reader 那一阵）才把声音拽回画面那一秒。
    private func audioSync(_ sec: Double) {
        guard let p = audio else { return }
        let cur = CMTimeGetSeconds(p.currentTime())
        guard cur.isFinite else { return }
        let d = cur - sec
        if p.rate <= 0 {
            if d < 0.10 { p.play() }
        } else if d > 0.30 {
            p.pause()
        } else if d < -0.60 {
            p.seek(to: CMTime(seconds: max(0, sec), preferredTimescale: 600),
                   toleranceBefore: .zero, toleranceAfter: .zero)
        }
    }

    /// 新轨迹认人：这一帧的 5 点裁 112 过向量网，跟目标表比一次余弦。
    /// `sd` 是这张脸在进链小窗里的短边：够清楚的按绝对余弦定，糊过一档的还要领先第二名（SwapCast.accept）。
    private func identify(_ pb: CVPixelBuffer, pl: FsxGeo.Placed, engine: FsxEngine,
                          cast: [SwapCastMember], sd: Double)
        -> (member: Int, best: Int, cos: Double, second: Double) {
        let ok = SwapTech.withPixels(pb) { base, bpr -> Bool in
            FsxGeo.warpCrop(UnsafeRawPointer(base), bytesPerRow: bpr, w: frameW, h: frameH,
                            fwd: pl.fwd112, size: FsxGeo.side112, out: &c112)
        }
        guard ok == true else { return (-1, -1, -9, -9) }
        let e = engine.embedding(crop112_01: c112)
        guard !e.emb.isEmpty else { return (-1, -1, -9, -9) }
        let m = SwapCast.nearest(e.emb, members: cast)
        return (SwapCast.accept(cos: m.cos, second: m.second, shortSide: sd) ? m.index : -1,
                m.index, m.cos, m.second)
    }

    /// 一格画面里的所有目标脸：画布先从原帧重铺一次，然后一张一张 裁 256 → 前向 → 贴回。
    /// 与成片同一条链路、同一组数：预览只是进链尺寸小，没有另配一档算法。返回贴上去了几张。
    private func compose(_ engine: FsxEngine, faces: [PFace], cast: [SwapCastMember]) -> Int {
        guard let dst = work, let hd = held else { return 0 }
        let side = FsxGeo.sideSwap
        // 画布先从原帧重铺：不铺就只有脸框那一片有像素、其余整幅是空的，界面上看着＝黑底上一小块脸
        guard SwapTech.copyRows(from: hd, to: dst) else {
            if netFail < 2 { say("预览 画布重铺失败：\(frameW)x\(frameH) 两张缓冲对不上") }
            return 0
        }
        var painted = 0
        for f in faces {
            let t0 = ns()
            if CVPixelBufferLockBaseAddress(hd, .readOnly) != kCVReturnSuccess { continue }
            var got = true
            if let base = CVPixelBufferGetBaseAddress(hd) {
                got = FsxGeo.warpCrop(UnsafeRawPointer(base), bytesPerRow: CVPixelBufferGetBytesPerRow(hd),
                                      w: frameW, h: frameH, fwd: f.pl.fwdSwap, size: side, out: &att)
            } else { got = false }
            CVPixelBufferUnlockBaseAddress(hd, .readOnly)
            if !got { continue }
            warpMs.append(msFrom(t0))

            let t1 = ns()
            // 一格里有几张目标脸：换到谁就把谁的 latent 装上（几百字节，不是重新读盘）
            if usedMember != f.member {
                guard engine.useIdentity(emb: cast[f.member].sourceEmb) else {
                    netFail += 1
                    if netFail <= 2 { say("预览 目标表第 \(f.member + 1) 位的替换脸装不上→这张不动") }
                    continue
                }
                usedMember = f.member
            }
            let r = engine.swap(cropSwap_01: att)
            frameMs.append(msFrom(t1))
            if r.face.count != 3 * side * side {
                netFail += 1
                if netFail <= 2 { say("预览 网没回话：\(r.note)") }
                continue
            }
            face = r.face

            let t4 = ns()
            if CVPixelBufferLockBaseAddress(dst, []) != kCVReturnSuccess { continue }
            var pasted = false
            if let base = CVPixelBufferGetBaseAddress(dst) {
                pasted = FsxGeo.pasteBack(base, bytesPerRow: CVPixelBufferGetBytesPerRow(dst),
                                          w: frameW, h: frameH, face: face, fwd: f.pl.fwdSwap,
                                          scratch: &pasteScratch)
            }
            CVPixelBufferUnlockBaseAddress(dst, [])
            pasteMs.append(msFrom(t4))
            if pasted {
                painted += 1
                nFaces += 1
            }
        }
        return painted
    }

    private func castLabel(_ cast: [SwapCastMember]) -> String {
        cast.enumerated().map { "目标\($0.offset + 1)→「\($0.element.sourceLabel)」" }.joined(separator: "、")
    }

    private func publish(_ pb: CVPixelBuffer) {
        // 全屏那一档开了左右眼：先把这一格展成两倍宽再递出去（换算见 SwapSbs，和 VR3D 那条同源）。
        // 展不出就照原样递单眼那一幅——画面宁可不像镜片里那个样子，也不许停在这格不画。
        lock.lock()
        let cfg = sbs
        lock.unlock()
        var shown = pb
        if let cfg = cfg {
            let w = CVPixelBufferGetWidth(pb) * 2, h = CVPixelBufferGetHeight(pb)
            if sbsW != w || sbsH != h || sbsBuf == nil {
                sbsBuf = SwapTech.pixelBuffer(w, h).pb
                sbsW = w
                sbsH = h
            }
            var why = "左右眼缓冲 \(w)x\(h) 造不出"
            if let out = sbsBuf {
                let note = SwapSbs.expand(pb, cfg, into: out)
                if note.isEmpty {
                    shown = out
                    why = ""
                } else {
                    why = note
                }
            }
            if !why.isEmpty, sbsFail < 2 {
                sbsFail += 1
                say("预览 左右眼展不出（\(why)）→ 这一格仍递单眼")
            }
        }
        let im = CIImage(cvPixelBuffer: shown)
        guard let cg = SwapPreview.ci.createCGImage(im, from: im.extent) else {
            if nSwap < 2 { say("预览 画面转不成图（CoreImage 没给 CGImage）") }
            return
        }
        let img = UIImage(cgImage: cg)
        DispatchQueue.main.async { [weak self] in self?.render?(img) }
    }

    private func reportPrice(c: Cfg, wall: Double, play: Double, fps: Double) {
        let unit = avg(detectMs) + avg(warpMs) + avg(frameMs) + avg(pasteMs)
        let need = unit * c.fpsTarget + avg(decodeMs) * fps
        let rate = wall > 0.1 ? Double(nSwap) / wall : 0
        let advance = play / max(wall, 0.01)
        let verdict = advance >= 0.9 ? "格距已按单价放稀，素材按真实速度走（16 格/秒给不出）"
            : (need <= 1000 ? "算着够、这一趟没跑到（素材短或停在开头）" : "还不够 1×")
        say("预览单价 每换一格 \(String(format: "%.2f", unit)) ms＝检测 \(SwapUtil.stat(detectMs))"
            + "＋裁 256 \(SwapUtil.stat(warpMs))＋换脸网整次 \(SwapUtil.stat(frameMs))"
            + "＋画布重铺＋贴回 \(SwapUtil.stat(pasteMs))")
        say("      \(engine?.statsLine() ?? "网没装上（这一趟没跑到）")")
        say("      解码 \(SwapUtil.stat(decodeMs))×\(String(format: "%.1f", fps)) 帧/秒"
            + "｜整帧含节奏 \(SwapUtil.stat(swapMs))")
        say("      这一趟 换出 \(nSwap) 格／共换 \(nFaces) 张脸／递出 \(nPub) 格／读掉 \(nDecode) 格｜轨迹最多 \(nTracks) 条"
            + "｜没脸 \(noFace)｜太小 \(smallFace)｜目标表外 \(unmatched)｜拟合没过 \(fitFail)"
            + "｜镜像 \(mirror)（真点位 \(mirrorReal)／框猜 \(mirrorGuess)）｜画不出 \(netFail)｜点位 \(pointSrc)")
        say("      多人镜头 见到 ≥2 张脸的格 \(nMultiDet)｜其中认到 ≥2 张 \(nMultiSwap)｜真只画上 1 张 \(nMultiHalf)")
        say("      认人用的：界面那道余弦闸门 \(String(format: "%.2f", SwapCast.matchCos))"
            + "｜量身份的短边门槛 " + String(format: "%.0f", SwapCast.identMinPx)
            + " px（定死在量出来的最小能换值，与整片同一道，不按预览小窗折算）"
            + "｜糊档（短边 <\(String(format: "%.0f", SwapCast.blurPx)) px）另要领先次近 "
            + String(format: "%.2f", SwapCast.matchMargin))
        say("      画面停住 超过 0.5 s 素材 \(gapN) 次｜最长 \(String(format: "%.2f", gapMax)) s"
            + "（每格都递；格距放稀到 0.4 s 是故意的，超过 0.5 s 才是真卡住）")
        say("      16 帧/秒这笔账 \(String(format: "%.2f", unit)) ms×\(String(format: "%.0f", c.fpsTarget))"
            + "＋解码 \(String(format: "%.1f", avg(decodeMs) * fps)) ms＝每播 1 s 素材要 \(String(format: "%.0f", need)) ms（一秒 1000 ms）"
            + "｜实测出画 \(String(format: "%.1f", rate)) 帧/真实秒、素材推进 \(String(format: "%.2f", play / max(wall, 0.01)))×"
            + "⇒\(verdict)")
    }

    private func say(_ s: String) {
        rep.append(s)
        DispatchQueue.main.async { [weak self] in self?.log?(s) }
    }

    private func progress(_ sec: Double, _ dur: Double) {
        DispatchQueue.main.async { [weak self] in self?.onProgress?(sec, dur) }
    }

    /// 画面里现在装的是哪几张脸：只在整张表验过、真开跑时回话
    private func confirm(_ label: String) {
        DispatchQueue.main.async { [weak self] in self?.onPerson?(label) }
    }

    private func iou(_ a: CGRect, _ b: CGRect) -> Double {
        let x0 = max(a.minX, b.minX), y0 = max(a.minY, b.minY)
        let x1 = min(a.maxX, b.maxX), y1 = min(a.maxY, b.maxY)
        guard x1 > x0, y1 > y0 else { return 0 }
        let inter = Double((x1 - x0) * (y1 - y0))
        let uni = Double(a.width * a.height + b.width * b.height) - inter
        return uni > 0 ? inter / uni : 0
    }

    private func pollStop() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopping
    }

    private func pollSeek() -> Double? {
        lock.lock()
        defer { lock.unlock() }
        let s = seekTo
        seekTo = nil
        return s
    }

    private func ns() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
    private func msFrom(_ t0: UInt64) -> Double { Double(ns() &- t0) / 1_000_000 }
    private func seconds() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000 }
    private func avg(_ v: [Double]) -> Double { v.isEmpty ? 0 : v.reduce(0, +) / Double(v.count) }
}

extension AVURLAsset {
    /// 音轨的身份证：条数、子类型、采样率声道、起点和时长。预览没声音时靠这一行分清
    /// 「这条片子根本没音轨」和「有音轨但这一档播放器不收／起点不在 0 s」。
    func audioTrackNote() -> String {
        let ts = tracks(withMediaType: .audio)
        guard !ts.isEmpty else { return "音轨 0 条（这条片子压根没声音）" }
        return "音轨 \(ts.count) 条：" + ts.map { t -> String in
            var sub = "-", sr = "-", ch = "-"
            if !t.formatDescriptions.isEmpty {
                // 空数组才没提示；交出来那份本来就是 CMFormatDescription，在这套工具链里写条件转换是编译错误。
                // 音轨的这份必然是 CMAudioFormatDescription（不是它这条轨压根不会被列为音频），所以强转取 ASBD。
                let fd = t.formatDescriptions[0] as! CMAudioFormatDescription
                let four = CMFormatDescriptionGetMediaSubType(fd)
                let bs = [UInt8((four >> 24) & 0xFF), UInt8((four >> 16) & 0xFF), UInt8((four >> 8) & 0xFF), UInt8(four & 0xFF)]
                    .filter { $0 >= 32 && $0 < 127 }
                let s = String(decoding: bs, as: UTF8.self)
                sub = s.isEmpty ? "-" : s
                if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fd) {
                    sr = String(format: "%.0f", asbd.pointee.mSampleRate)
                    ch = String(asbd.pointee.mChannelsPerFrame)
                }
            }
            let r = t.timeRange
            return "子类型 \(sub)｜\(sr) Hz \(ch) 声道｜起点 \(String(format: "%.3f", CMTimeGetSeconds(r.start))) s"
                + "｜长 \(String(format: "%.2f", CMTimeGetSeconds(r.duration))) s"
        }.joined(separator: "　")
    }
}
