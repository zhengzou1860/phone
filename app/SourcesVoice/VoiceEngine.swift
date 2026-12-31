import Foundation

/// 一次转换的调度：读数 → ChainDriver → 后处理 → 落盘。算法本体全在 ChainDriver.swift。
///
/// 整件事是纯 CPU 的（几秒到几分钟），所以真正干活的部分放在 userInitiated 的
/// 分离任务上，别占着调用方的线程；onStage 也在那条线程上被调，实现方自己决定
/// 要不要跳回主线程。
///
/// 目标音色有两条来源，和官方那两个脚本一一对应：
/// - 样本（`scripts/infer.sh` 的 `--spk-emb-path` + `--prompt-path`）：① 早先算过一次存盘，
///   这次跳过，省下 4.1 s 和那次 386 MB 的 sv 图载入（真机 09:11:40 实测）。
/// - 现场参考音频（`scripts/infer_ref.sh` 的 `--reference-path`）：每次都要重跑 ①。
final class VoiceEngine {
    let modelDir: URL

    init(modelDir: URL) {
        self.modelDir = modelDir
    }

    /// 一条源音频进链的最长片。硬顶是 200 s（`ChainDriver.encMaxFbankFrames`），
    /// 这里取 150 s：留 25% 余量，而且 122 s 那一跑的真机足迹（峰 280 MB／驻留 458 MB）
    /// 正好是这一档已知的实测样本——片长不超过它，内存这一格就不引入新变量。
    static let convPassSeconds: Double = 150

    /// 在硬切点前后各 ±15 s 里找最安静的 50 ms 下刀。
    /// 每片都把编码器的 att/cnn 缓存清零，落在停顿上才听不见接缝（读小说按句切的同一个理由）。
    /// 取法：按 50 ms 一格算采样平方的和（隔 8 个样本取一个，够稳也快），选最小那格的中点。
    static func quietCut(_ src: [Float], target: Int, radiusSec: Double = 15) -> Int {
        let radius = Int(radiusSec * AudioProcessor.sampleRate)
        let lo = max(0, target - radius)
        let hi = min(src.count, target + radius)
        let grid = Int(0.05 * AudioProcessor.sampleRate)      // 50 ms
        guard hi - lo >= grid else { return min(max(target, 1), src.count) }
        var best = target
        var bestSum = Double.greatestFiniteMagnitude
        var p = lo
        while p + grid <= hi {
            var s = 0.0
            var k = p
            while k < p + grid {
                let v = Double(src[k])
                s += v * v
                k += 8
            }
            if s < bestSum {
                bestSum = s
                best = p + grid / 2
            }
            p += grid
        }
        VoiceJournal.line(String(format: "切点：%.1f s 处找最安静的一格 ⇒ %.1f s（搜索 ±%.0f s）",
                                 Double(target) / AudioProcessor.sampleRate,
                                 Double(best) / AudioProcessor.sampleRate, radiusSec))
        return best
    }

    /// 把一段音频炼成样本存进清单。① 那一次载入是真成本（实测 4.1 s / 峰值足迹 726 MB），
    /// 所以每条参考只做一次，之后反复用。
    ///
    /// 只解前 `ChainDriver.svMaxSecs` 秒：① 的内存随参考长度平方涨，而音色尺 6~11 s 就平了。
    func makeSample(fromWav url: URL, name: String) async throws -> SampleStore.Sample {
        let dir = modelDir
        return try await Task.detached(priority: .userInitiated) {
            VoiceJournal.line("生成样本「\(name)」← \(url.lastPathComponent)")
            let wav = try AudioProcessor.loadWAV16K(url, maxSeconds: ChainDriver.svMaxSecs)
            let driver = try ChainDriver(modelDir: dir)
            let parts = try driver.makeSample(reference: wav)
            return try SampleStore.save(name: name, parts: parts, wav16k: wav)
        }.value
    }

    /// 一条 16 kHz 单声道 Float 进链，按片「②③④ → 移调 → 落盘」。
    ///
    /// 为什么要分段：② 的绝对位置表只有 5000 行 ⇒ 一遍最多 200 s（`ChainDriver.encMaxFbankFrames`）。
    /// 那条 8 分钟素材不是内存不够、也不是闪退，就是走到第 1000 窗撞了这面墙。
    /// 切法和读小说一致：每片各跑一遍进链，编码器缓存只在切点清零 ⇒ 刀要落在停顿上才听不见接缝。
    ///
    /// 音频转换和视频换声共用这一条：两边的分段规矩（硬顶、找安静那格、每片自己算峰值压回）
    /// 一个字都不差，写两遍迟早分叉——到那时视频那条出的片口型偏了，查起来还得先对两份代码。
    ///
    /// `writer` 由调用方开着：峰值守卫是**每片**一次的，收尾（回填 wav 头）也归调用方。
    ///
    /// `blank` 是「去掉男声」那些已经在**源**里清零的块（源域样本下标）。为什么输出侧还要再钉一次：
    /// ②③④ 不知道那一段没人说话，会从一片全零里合成出含噪的假人声——真机 0.1/43 那条几乎
    /// 整条被清零的访谈就是这样变成「男女声都换了但含糊」的。下面每片都把自己钉回源长，
    /// 所以这一句的映射是同一片内一对一的样本下标，不再需要倍率。
    ///
    /// 每片出链后为什么必须按片拉平长度：② 的出帧只能落在窗格上（每窗 20 帧 = 0.2 s），一片天生
    /// 差 ±0.2 s，真机实测最差一片差到 0.73 s（0.1/46 日志 14:33 那趟 128.01 s → 127.28 s）。
    /// 只在末尾做一次全局拉伸＝把误差摊到整条，于是片内中点偏 0.3~0.4 s——画面还在原处说话，
    /// 音已经跑了（口型容差只有 ±45 ms）。按片钉死之后每片的头尾都落在源的时间上，累积误差归零，
    /// 末尾那一次全局拉伸也就基本不再触发（skew 掉到 0.05% 以下会自己跳过）。
    static func runSegments(driver: ChainDriver, parts: ChainDriver.SampleParts,
                            source: [Float], writer: AudioProcessor.WAVWriter,
                            pitchCents: Double, rate: Double = 1.0,
                            blank: [(start: Int, end: Int)] = [],
                            onStage: (String) -> Void) throws -> (passes: Int, samples: Int) {
        let totalSec = Double(source.count) / AudioProcessor.sampleRate
        let passSamples = Int(convPassSeconds * AudioProcessor.sampleRate)
        VoiceJournal.line(String(format: "转换预算：源 %.1f s ⇒ %d 片（每片 ≤%.0f s）",
                                 totalSec, (source.count + passSamples - 1) / passSamples,
                                 convPassSeconds))
        if abs(pitchCents) > 1e-6 {
            VoiceJournal.line(String(format: "后处理 音高 %+.0f 音分：每片各自移", pitchCents))
        }
        if abs(rate - 1.0) > 1e-6 {
            VoiceJournal.line(String(format: "后处理 语速 %.2f×（只改时长、音高不动）", rate))
        }
        var start = 0
        var passes = 0
        var outSamples = 0
        let t0 = Date()
        while start < source.count {
            let hardEnd = min(start + passSamples, source.count)
            let end = hardEnd < source.count ? quietCut(source, target: hardEnd) : hardEnd
            let chunk = Array(source[start..<end])
            passes += 1
            VoiceJournal.line(String(format: "转换第 %d 片：源 %.1f~%.1f s（进链 %.1f s／整条 %.1f s）",
                                     passes, Double(start) / AudioProcessor.sampleRate,
                                     Double(end) / AudioProcessor.sampleRate,
                                     Double(chunk.count) / AudioProcessor.sampleRate, totalSec))
            onStage(String(format: "第 %d 片进链（%.0f s 音频，整条 %.0f s）",
                           passes, Double(chunk.count) / AudioProcessor.sampleRate, totalSec))
            var shaped = PostProcessor.pitchShift(try driver.convert(source: chunk, sample: parts),
                                                  cents: pitchCents)
            let want = end - start
            if want > 0, shaped.count != want {
                let r = Double(shaped.count) / Double(want)
                if abs(r - 1.0) > 0.0005 {
                    let gotSecs = Double(shaped.count) / AudioProcessor.sampleRate
                    shaped = PostProcessor.timeStretch(shaped, rate: r)
                    VoiceJournal.line(String(format: "第 %d 片按片拉平：出链 %.2f s → 钉回源长 %.2f s（倍率 %.5f）",
                                             passes, gotSecs,
                                             Double(want) / AudioProcessor.sampleRate, r))
                }
                // 拉平只能给个近似值，WSOLA 的收尾窗还会差几帧：尾巴多一刀切掉，不够就补零。
                // 切/补的量都在毫秒级，且都落在这一片自己已经说完的部分里。
                if shaped.count > want {
                    shaped = Array(shaped[..<want])
                } else {
                    shaped.append(contentsOf: [Float](repeating: 0, count: want - shaped.count))
                }
            }
            if !blank.isEmpty {
                // 长度已按片钉回源长 ⇒ 源域下标减去这一片的片头就是输出域下标，一对一。
                for sp in blank where sp.start < end && sp.end > start {
                    var i = max(0, sp.start - start)
                    let hi = min(sp.end - start, shaped.count)
                    while i < hi {
                        shaped[i] = 0
                        i += 1
                    }
                }
            }
            if abs(rate - 1.0) > 1e-6 {
                let beforeN = shaped.count
                shaped = PostProcessor.timeStretch(shaped, rate: rate)
                VoiceJournal.line(String(format: "第 %d 片语速 %.2f×：%.2f s → %.2f s",
                                         passes, rate,
                                         Double(beforeN) / AudioProcessor.sampleRate,
                                         Double(shaped.count) / AudioProcessor.sampleRate))
            }
            try writer.append(shaped)
            // 「后面吐字不清」这种指控要能分账：同一片的源和输出各量一遍逐格清晰度。
            // 两条一起往下走＝素材/解音轨那一头，只有输出往下走＝链子这一头。
            VoiceJournal.line("清晰度 第 \(passes) 片 源：" + AudioProcessor.clarityText(chunk))
            VoiceJournal.line("清晰度 第 \(passes) 片 输出：" + AudioProcessor.clarityText(shaped))
            outSamples += shaped.count
            start = end
            onStage(String(format: "第 %d 片已落盘：累计 %.0f s（墙钟 %.0f s）",
                           passes, Double(outSamples) / AudioProcessor.sampleRate,
                           Date().timeIntervalSince(t0)))
        }
        return (passes, outSamples)
    }

    /// 「去掉男声」：① 录音转换和 ⑤ 视频换声两个入口共用的一趟。判据是源自己的基频，
    /// 和「换成谁的音色」没有任何关系，所以不需要参考、不载 sv 图。
    ///
    /// 返回的 `droppedSpans` 必须交给 `runSegments` 去钉输出侧：源里清零了，链子照样会在那一段
    /// 合成出含噪的假人声——0.1/43 那次「整条含糊」就是这么来的。
    static func gateMale(source: inout [Float],
                         onStage: (String) -> Void) throws -> PitchGate.Report {
        onStage("去掉男声：逐块量基频（块界落在停顿上，≤\(String(format: "%.1f", PitchGate.maxPieceSecs)) s／块，"
                + "低于 \(String(format: "%.0f", PitchGate.maleHz)) Hz 判男声）…")
        let rep = try PitchGate.run(&source, onProgress: { done, all in
            if done % 40 == 0 { onStage("去掉男声：量到第 \(done)/\(all) 块") }
        })
        VoiceJournal.line(rep.line)
        VoiceJournal.line(rep.hzLine)
        onStage(String(format: "去掉男声：删掉 %.0f s 的低音那头的声音（多花 %.2f s）",
                       rep.droppedSecs, rep.wallSeconds))
        return rep
    }

    // MARK: - 「试听去男声」：只跑闸门那一趟，不进链

    /// 试听最多取源的前这么多秒。真换声整条都判，这里只为省内存和解音轨的时间：
    /// 块界、每块的 F0 都只看局部窗，所以前 300 s 的判定和整条跑完全一致（不含被并进尾巴的那块）。
    static let gatePreviewMaxSecs = 300.0

    /// 试听的素材从哪儿来：视频解音轨，wav 直接读。慢的是这一趟（几秒），闸门本身 0.2 s，
    /// 所以调用方把这一次的返回存着，拖一次线只重跑 `gatePreview`。
    ///
    /// `maxSecs` 由调用方定：只听效果的前 300 s 够用，而「提取台词」要的是一整条的字，
    /// 截一半他就少一段稿子 ⇒ 同一个取数口，两个上限。
    static func loadAudioSource(url: URL, video: Bool, maxSecs: Double) async throws -> [Float] {
        let name = url.lastPathComponent
        return try await Task.detached(priority: .userInitiated) {
            // 上限一路传到解码那一头，不是"整条解完再切前一段"：16k float 每秒 64 KB，
            // 1 小时就是 230 MB 白占着，而 iPhone 11 上这个进程超线是被系统直接杀掉（日志一句不留）。
            let all: [Float]
            if video {
                all = try VideoClip.extractAudio(url, say: VoiceJournal.line, maxSecs: maxSecs)
            } else {
                all = try AudioProcessor.loadWAV16K(url, maxSeconds: maxSecs)
            }
            let used = Array(all.prefix(Int(maxSecs * AudioProcessor.sampleRate)))
            VoiceJournal.line(String(format: "取素材 %@：解出 %.1f s／留着 %.1f s（%.1f MB，上限 %.0f s）",
                                     name, Double(all.count) / AudioProcessor.sampleRate,
                                     Double(used.count) / AudioProcessor.sampleRate,
                                     Double(used.count) * 4 / 1_048_576, maxSecs))
            return used
        }.value
    }

    /// 按当前这条男声线把 `source` 判一遍，清零的那几段就地变成静音，落成一条能直接播的 wav。
    ///
    /// 听这一条就等于看成片里"哪些声音被摘掉了"：清零是原地的，时间轴一个样本都不动，
    /// 所以这里 12.4 秒没声，成片里那一段也没声，画面对得上。链子（②③④）一步都不走 ⇒
    /// 拖一次线、点一次、听一次，全程 1 秒以内。
    static func gatePreview(source: [Float], outWav: URL) throws -> PitchGate.Report {
        var gated = source
        let rep = try PitchGate.run(&gated)
        let writer = try AudioProcessor.WAVWriter(url: outWav)
        try writer.append(gated)
        try writer.finish()
        VoiceJournal.line(rep.line)
        VoiceJournal.line(rep.hzLine)
        VoiceJournal.line("去男声 F0 从小到大：" + rep.sortedLine)
        return rep
    }

    /// inputWav: 用户要转换的那段
    /// sample / refWav: 目标音色，二选一（sample 优先）
    /// outputWav: 落盘路径
    /// pitchCents: 链外移调（±1200 音分），加在 ④ 声码之后的波形上
    /// rate: 语速倍率（>1 更快、<1 更慢），链外 WSOLA 拉伸，只改时长、音高不动
    /// dropMale: 进链前先把基频低于男声线那些块清零，并把输出侧同一段钉成静音（见 `PitchGate`）
    func convert(inputWav: URL, sample: SampleStore.Sample?, refWav: URL?,
                 outputWav: URL, pitchCents: Double = 0.0, rate: Double = 1.0,
                 dropMale: Bool = false,
                 onStage: @escaping (String) -> Void = { VoiceJournal.line($0) }) async throws {
        let dir = modelDir
        try await Task.detached(priority: .userInitiated) {
            let srcName = inputWav.lastPathComponent
            let how: String
            if let s = sample {
                how = "样本「\(s.info.name)」"
            } else if let r = refWav {
                how = "现场参考 \(r.lastPathComponent)"
            } else {
                throw ChainError.input("既没在清单里选样本，也没有参考音频")
            }
            VoiceJournal.line("VoiceEngine 开始 \(srcName) / \(how)")
            var source = try AudioProcessor.loadWAV16K(inputWav)
            onStage("读数完成：源 \(source.count) 样本")
            let driver = try ChainDriver(modelDir: dir)
            driver.onStage = { text in
                VoiceJournal.line(text)
                onStage(text)
            }
            let parts: ChainDriver.SampleParts
            if let s = sample {
                parts = try SampleStore.load(s)
                onStage("用样本：跳过 ①，不载 sv 图")
            } else if let r = refWav {
                let reference = try AudioProcessor.loadWAV16K(r, maxSeconds: ChainDriver.svMaxSecs)
                onStage("读数完成：参考 \(reference.count) 样本")
                parts = try driver.makeSample(reference: reference)
            } else {
                throw ChainError.input("参考没准备起来")
            }

            let t0 = Date()
            var gateSecs = 0.0
            var blank: [(start: Int, end: Int)] = []
            if dropMale {
                let g = try VoiceEngine.gateMale(source: &source, onStage: onStage)
                gateSecs = g.wallSeconds
                blank = g.droppedSpans
            }
            let writer = try AudioProcessor.WAVWriter(url: outputWav)
            let (passes, outSamples) = try VoiceEngine.runSegments(
                driver: driver, parts: parts, source: source, writer: writer,
                pitchCents: pitchCents, rate: rate, blank: blank, onStage: onStage)
            try writer.finish()
            VoiceJournal.line(String(format: "转换完成：%d 片 → 输出 %.2f s／墙钟 %.1f s（其中去男声 %.1f s）／%@（单片峰值最高 %.3f）",
                                     passes, Double(outSamples) / AudioProcessor.sampleRate,
                                     Date().timeIntervalSince(t0), gateSecs,
                                     outputWav.lastPathComponent, writer.maxPeak))
        }.value
    }

    // MARK: - 视频换声（提音轨 → 现有样本链 → 回写原画面）

    /// 一次视频换声的读数。`fitRate` 是对齐那一步实际用的倍率，1.0 = 没拉伸。
    struct VideoResult {
        var sourceSeconds: Double
        var convertedSeconds: Double
        var fitSeconds: Double
        var fitRate: Double
        var passes: Int
        var mux: VideoClip.MuxResult
        /// 「去掉男声」那一趟多花的秒数（逐块量基频）；开关没开就是 0。
        var gateSeconds: Double
        /// 成片真正落在哪儿：口径表里 `mov` 那两组会换扩展名，调用方不能再拿自己拼的那个名字。
        var outURL: URL
    }

    /// 一条视频每秒音频在手机上要占的**常驻**：源 Float 64 KB（16k × 4 B）
    /// ＋对齐那一步 `timeStretch` 再造的 out／norm／结果三份同长 Float ≈ 256 KB/秒。
    /// 按 `AudioProcessor.maxDecodeMB`（512 MB）那一格算 ⇒ 上限约 33 分钟；和链子本身无关，
    /// 链子已经会按 ≤150 s 切片，常驻只有当前那一片。
    static let videoArrayBytesPerSecond: Double = 256_000

    /// 一条视频每秒在**盘上**要占的中间量：转换后 wav 32 KB ＋对齐 wav 32 KB ＋成片里的 AAC 8 KB
    /// ＝ 72 KB/秒。画面那条是透传，所以成片的体积 ≈ 输入那条，单独立项扣掉。
    static let videoTempBytesPerSecond: Double = 72_000

    /// 上限取盘和内存两条里更紧的那一条，超线在开跑之前一行话拒掉（写一半把盘填满更难看）。
    static func videoSecondsCap(dir: URL, inputBytes: Int64) -> Double {
        let free = (try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage ?? 0
        let room = max(0.0, Double(free) - 1_000_000_000.0 - Double(inputBytes))
        let byDisk = room / videoTempBytesPerSecond
        let byMemory = AudioProcessor.maxDecodeMB * 1e6 / videoArrayBytesPerSecond
        return min(byDisk, byMemory)
    }

    /// 开跑前把上一轮没清掉的中间 wav 收一遍（崩在半路时它们留在盘上，`video_` 前缀归本条线）。
    ///
    /// 这一趟无论扫到几个都要落一行：真机上这条删除从来没成过，「列目录就没列到」和
    /// 「删到一半被拒」是两件不同的事，得在这一行里分得开。
    private static func sweepVideoTemps(dir: URL) -> Int64 {
        let fm = FileManager.default
        var all: [URL]
        do {
            all = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey],
                                             options: [])
        } catch {
            let ne = error as NSError
            VoiceJournal.line("开跑前列目录失败：\(ne.domain)#\(ne.code)｜\(ne.localizedDescription)"
                              + "｜目录 \(dir.path)")
            return 0
        }
        var found = 0, gone = 0, reclaimed: Int64 = 0
        for one in all {
            let n = one.lastPathComponent
            guard n.hasPrefix("video_"), n.hasSuffix("_chain.wav") || n.hasSuffix("_fit.wav") else { continue }
            found += 1
            let sz = (try? one.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            do {
                try fm.removeItem(at: one)
                gone += 1
                reclaimed += Int64(sz)
            } catch {
                let ne = error as NSError
                VoiceJournal.line("上轮残留删不掉 \(n)：\(ne.domain)#\(ne.code)｜\(ne.localizedDescription)")
            }
        }
        VoiceJournal.line("开跑前扫中间量：目录里 \(all.count) 项／认下 \(found) 个／删掉 \(gone) 个"
                          + "／拿回 \(FileHistory.human(reclaimed))")
        return reclaimed
    }

    /// 视频进链：音轨 → 现有分段链 → 拉回原长 → 装回原来那条画面。
    ///
    /// 画面一个像素都不动（透传，见 `VideoClip`），所以这一条比音频转换只多出两头：
    /// 前面解音轨、后面回写。中间进链走的是和 `convert` **同一个** `runSegments`。
    ///
    /// 为什么中间要 `_chain.wav` 和 `_fit.wav` 两份：链子的输出帧数和源逐片对齐，
    /// PC 试点量过整条 +0.15%（16.97 s → 17.00 s）——听着不多，但每 100 s 就差 0.15 s，
    /// 一分钟以上的片子口型必偏。拉伸必须拿**整条**算一个倍率（按片各拉会把误差摊进每一片），
    /// 而整条拉伸要一次读回全部样本 ⇒ 就得分成两个文件。跑完这两个都删掉。
    ///
    /// 音色来源和 `readNovel` 一样只有两条，且必须有：视频里那个人本来就有的嗓子就是「自转换」，
    /// 转给自己听没意义。
    func processVideo(inputVideo: URL, sample: SampleStore.Sample?, refWav: URL?,
                      outputVideo: URL, pitchCents: Double = 0.0, rate: Double = 1.0,
                      dropMale: Bool = false,
                      onStage: @escaping (String) -> Void = { VoiceJournal.line($0) }) async throws -> VideoResult {
        let dir = modelDir
        return try await Task.detached(priority: .userInitiated) {
            let name = inputVideo.lastPathComponent
            let how: String
            if let s = sample {
                how = "样本「\(s.info.name)」"
            } else if let r = refWav {
                how = "现场参考 \(r.lastPathComponent)"
            } else {
                throw ChainError.input("既没在清单里选样本，也没有参考音频（视频这条路没有自转换）")
            }
            let info = VideoClip.probe(inputVideo)
            VoiceJournal.line(String(format: "VoiceEngine 视频换声开始 %@ / %@／语速 %.2f×／%@",
                                     name, how, rate, info.line))
            guard info.hasVideo else { throw ChainError.input("\(name) 里没有画面轨") }
            guard info.hasAudio else { throw ChainError.input("\(name) 里没有音轨") }

            let outDir = outputVideo.deletingLastPathComponent()
            VoiceEngine.sweepVideoTemps(dir: outDir)
            let cap = VoiceEngine.videoSecondsCap(dir: outDir, inputBytes: info.bytes)
            guard info.audioSecs <= cap else {
                throw ChainError.input(String(format: "%@ 的音轨 %.1f 分钟，这台机的盘和内存只够 %.1f 分钟"
                                                + "（中间 wav 每秒共占 72 KB，成片另算 ≈ 输入那条的 \(FileHistory.human(info.bytes))，"
                                                + "另留 1 GB 余量）⇒ 请先剪短再换声",
                                              name, info.audioSecs / 60, cap / 60))
            }
            VoiceJournal.line(String(format: "视频预算：音轨 %.1f s／画面 %.1f s／容器 %.1f s／额度 %.1f s"
                                        + "｜链子按 2.5× 实时估 ≈ %.0f s 墙钟",
                                     info.audioSecs, info.videoSecs, info.containerSecs, cap,
                                     info.audioSecs / 2.5))

            onStage("解音轨（\(String(format: "%.0f", info.audioSecs)) s）…")
            var source = try VideoClip.extractAudio(inputVideo, say: VoiceJournal.line)
            let driver = try ChainDriver(modelDir: dir)
            driver.onStage = { text in
                VoiceJournal.line(text)
                onStage(text)
            }
            let parts: ChainDriver.SampleParts
            if let s = sample {
                parts = try SampleStore.load(s)
                onStage("音色用样本「\(s.info.name)」：跳过 ①，不载 sv 图")
            } else if let r = refWav {
                let reference = try AudioProcessor.loadWAV16K(r, maxSeconds: ChainDriver.svMaxSecs)
                onStage("音色用现场参考 \(r.lastPathComponent)：读数 \(reference.count) 样本")
                parts = try driver.makeSample(reference: reference)
            } else {
                throw ChainError.input("参考没准备起来")
            }

            let base = outputVideo.deletingPathExtension().lastPathComponent
            let chainWav = outDir.appendingPathComponent(base + "_chain.wav")
            let t0 = Date()
            var gateSecs = 0.0
            var blank: [(start: Int, end: Int)] = []
            if dropMale {
                let g = try VoiceEngine.gateMale(source: &source, onStage: onStage)
                gateSecs = g.wallSeconds
                blank = g.droppedSpans
            }
            let writer = try AudioProcessor.WAVWriter(url: chainWav)
            let (passes, outSamples) = try VoiceEngine.runSegments(
                driver: driver, parts: parts, source: source, writer: writer,
                pitchCents: pitchCents, rate: rate, blank: blank, onStage: onStage)
            try writer.finish()
            let convSecs = Double(outSamples) / AudioProcessor.sampleRate

            // 对齐：语速已由 runSegments 拉伸完，这里只把模型造成的残余偏差拉回「源长÷语速」；
            // 不能再拉回源长，否则用户设的语速就被整条对齐抵消了。
            let want = source.count
            let expected = Double(want) / max(0.1, rate)
            var fitSecs = convSecs
            var fitScale = 1.0
            let skew = expected > 0 ? (Double(outSamples) - expected) / expected : 0
            var stretched: [Float]? = nil
            if abs(skew) > 0.0005 {
                fitScale = 1.0 + skew
                onStage(String(format: "对齐：链子输出比预期长 %.2f%% ⇒ 整条按 %.5f 拉伸", skew * 100, fitScale))
                let s = PostProcessor.timeStretch(try AudioProcessor.loadWAV16K(chainWav), rate: fitScale)
                stretched = s
                VoiceJournal.line("清晰度 对齐拉伸后：" + AudioProcessor.clarityText(s))
                fitSecs = Double(s.count) / AudioProcessor.sampleRate
                VoiceJournal.line(String(format: "对齐完成：%.2f s → %.2f s（预期 %.2f s／源 %.2f s／语速 %.2f×，倍率 %.5f，残差 %.3f s）",
                                         convSecs, fitSecs, expected / AudioProcessor.sampleRate,
                                         Double(want) / AudioProcessor.sampleRate, rate,
                                         fitScale, fitSecs - expected / AudioProcessor.sampleRate))
            } else {
                VoiceJournal.line(String(format: "对齐跳过：链子输出与预期只差 %.4f%%（阈值 0.05%%）⇒ 直接用 %@",
                                         skew * 100, chainWav.lastPathComponent))
            }

            // 结尾补静音 + 回写画面（和「按改后的词重配」共用那一步，见 `writeBack`）
            let picEnd = info.videoStart + info.videoSecs
            let back = try VoiceEngine.writeBack(video: inputVideo, audioWav: chainWav,
                                                 padded: stretched, audioSecs: fitSecs,
                                                 picEnd: picEnd, outDir: outDir, base: base,
                                                 outputVideo: outputVideo, tailPad: 0.0,
                                                 onStage: onStage)
            let won = back.mux
            let landed = back.landed
            var temps = [chainWav]
            if let p = back.padWav { temps.append(p) }
            for t in temps {
                let sz = (try? t.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                do {
                    try FileManager.default.removeItem(at: t)
                    VoiceJournal.line("中间量已清 \(t.lastPathComponent) \(FileHistory.human(Int64(sz)))")
                } catch {
                    let ne = error as NSError
                    VoiceJournal.line("中间量没删掉 \(t.lastPathComponent) \(FileHistory.human(Int64(sz)))"
                                      + "：\(ne.domain)#\(ne.code)｜\(ne.localizedDescription)"
                                      + "｜路径 \(t.path)")
                }
            }

            VoiceJournal.line(String(format: "视频换声完成：%d 片／转换 %.2f s／对齐 %.2f s／墙钟 %.1f s"
                                     + "（其中去男声 %.1f s）／口径 \(won.cfgName) → %@ %.1f MB",
                                     passes, convSecs, fitSecs, Date().timeIntervalSince(t0), gateSecs,
                                     landed.lastPathComponent,
                                     Double(won.bytes) / 1_048_576))
            return VideoResult(sourceSeconds: Double(source.count) / AudioProcessor.sampleRate,
                               convertedSeconds: convSecs, fitSeconds: fitSecs, fitRate: fitScale,
                               passes: passes, mux: won, gateSeconds: gateSecs, outURL: landed)
        }.value
    }

    /// 交给回写的那条音频的最后一段处理：需要就补尾巴静音，然后按兼容性挨个试口径。
    ///
    /// `processVideo`（照原声换音色）和 `dubVideo`（照改后的词重配）用的是同一条画面泵、同一组口径表，
    /// 这一头写过两遍迟早分叉 —— 到那时"哪组口径配得出来"的账在两条路上就不一样了。
    ///
    /// 为什么要补尾巴：muxer 那条规矩是画面样本不许越过最后喂进去那块音频（0.1/33 实测 584 s 那条
    /// 画面搬到 581.800 s 就不收了）。只往尾巴加零，前面已经摆好的一个样本不动。
    ///
    /// `padded` 非空＝拉伸过的那一份只在内存里（`processVideo` 的对齐那一步），必须落成文件才能回写；
    /// 原来那版只在"要补尾巴"时才落盘，于是"拉伸了但画面已经盖住"那一格会把拉伸结果丢掉、
    /// 拿没拉伸的那条去 mux —— 一并堵在这里。
    struct BackResult {
        var mux: VideoClip.MuxResult
        var landed: URL
        /// 为了补尾巴／落拉伸结果另写过一份 wav；非空就得由调用方删。
        var padWav: URL?
        var padSecs: Double
        /// 真正交给回写的那条有多长（含补的静音）。
        var fedSecs: Double
    }

    static func writeBack(video: URL, audioWav: URL, padded: [Float]?, audioSecs: Double,
                          picEnd: Double, outDir: URL, base: String, outputVideo: URL,
                          tailPad: Double = 0.6,
                          onStage: (String) -> Void) throws -> BackResult {
        let targetEnd = picEnd + tailPad
        let padSecs = max(0.0, targetEnd - audioSecs)
        let cropSecs = max(0.0, audioSecs - targetEnd)
        var fedWav = audioWav
        var padWav: URL? = nil
        var fedSecs = audioSecs
        if padded != nil || padSecs > 0.05 || cropSecs > 0.05 {
            let fitWav = outDir.appendingPathComponent(base + "_fit.wav")
            let w2 = try AudioProcessor.WAVWriter(url: fitWav)
            // 一片一片喂进去：峰值守卫是**每片**一次的，整条一次 append 等于又变回全局长峰压小整章
            let hop = Int(VoiceEngine.convPassSeconds * AudioProcessor.sampleRate)
            let body: [Float]
            if let s = padded {
                body = s
            } else {
                body = try AudioProcessor.loadWAV16K(audioWav)
            }
            let targetFrames = Int((targetEnd * AudioProcessor.sampleRate).rounded())
            let take = min(body.count, targetFrames)
            var p = 0
            while p < take {
                try w2.append(Array(body[p..<min(p + hop, take)]))
                p += hop
            }
            var left = max(0, targetFrames - take)
            while left > 0 {
                let n = min(left, Int(AudioProcessor.sampleRate))
                try w2.append([Float](repeating: 0, count: n))
                left -= n
            }
            try w2.finish()
            let bodySecs = Double(body.count) / AudioProcessor.sampleRate
            let landedSecs = Double(targetFrames) / AudioProcessor.sampleRate
            if cropSecs > 0.05 {
                VoiceJournal.line(String(format: "结尾裁掉 %.2f s：画面到 %.2f s／原来那条到 %.2f s ⇒ 落成 %@ %.2f s",
                                         cropSecs, picEnd, bodySecs, fitWav.lastPathComponent, landedSecs))
            } else if padSecs > 0.05 {
                VoiceJournal.line(String(format: "结尾补静音 %.2f s：画面到 %.2f s／交给回写那条到 %.2f s ⇒ 落成 %@ %.2f s",
                                         padSecs, picEnd, bodySecs, fitWav.lastPathComponent, landedSecs))
            } else {
                VoiceJournal.line(String(format: "结尾对齐到 %.2f s：画面到 %.2f s ⇒ 落成 %@ %.2f s",
                                         landedSecs, picEnd, fitWav.lastPathComponent, landedSecs))
            }
            fedWav = fitWav
            padWav = fitWav
            fedSecs = landedSecs
        } else {
            VoiceJournal.line(String(format: "结尾不用补：%.2f s 已盖住画面末尾 %.2f s", audioSecs, picEnd))
        }

        onStage("回写画面（一个像素都不动，只换声音）…")
        // 真机上「哪一组口径配得出成片」我手上没有数：这台机器上从没让 AVAssetWriter 编过音轨，
        // 0.1/32 那一跑就死在 writer failed「Cannot Encode Media」。所以按兼容性从好到差挨个试，
        // 成哪组用哪组，每组的判决都留在日志里——下一趟就不用再猜了。
        var mux: VideoClip.MuxResult? = nil
        var landed = outputVideo
        var lastErr = ""
        for cfg in VideoClip.candidates {
            let target = cfg.ext == outputVideo.pathExtension
                ? outputVideo
                : outputVideo.deletingPathExtension().appendingPathExtension(cfg.ext)
            do {
                mux = try VideoClip.mux(video: video, audioWav: fedWav,
                                         out: target, cfg: cfg, say: VoiceJournal.line)
                landed = target
                break
            } catch {
                lastErr = error.localizedDescription
                VoiceJournal.line("换口径：\(lastErr)")
                onStage("这一组配不出来，换下一组…")
            }
        }
        guard let won = mux else {
            let tried = VideoClip.candidates.map { $0.name }.joined(separator: "、")
            throw ChainError.input("\(VideoClip.candidates.count) 组口径全配不出来（试过 \(tried)）｜最后一句：\(lastErr)")
        }
        if landed.path != outputVideo.path {
            try? FileManager.default.removeItem(at: outputVideo)
            VoiceJournal.line("原打算叫 \(outputVideo.lastPathComponent)，换成 \(landed.lastPathComponent)")
        }
        return BackResult(mux: won, landed: landed, padWav: padWav, padSecs: padSecs,
                          fedSecs: fedSecs)
    }

    /// 一行要念的话。`startSecs` = 它在**原片**上的起点（提台词那一窗第一个字的时刻）。
    struct DubLine {
        var startSecs: Double
        var text: String
    }

    /// 一行摆回去之后的账。界面上那几行「起点／念了多少／截了多少」全出自这里。
    struct DubLineReport {
        var wantedSecs: Double
        var startSecs: Double
        var limitSecs: Double
        /// 真写进 wav 的长度。
        var readSecs: Double
        /// 念出来但没地方放、被截掉的长度。
        var cutSecs: Double
        /// 起点被前面的话顶到后面去了（改长了／把行序调了才会真）。
        var pushed: Bool
        /// 房间用光，这一行剩下的句子干脆没念。
        var stopped: Bool
        var chars: Int
        var spokenChars: Int
        var text: String

        var line: String {
            var tags: [String] = []
            if pushed { tags.append(String(format: "顺延 %.1f s", startSecs - wantedSecs)) }
            if cutSecs > 0.05 { tags.append(String(format: "截掉 %.1f s", cutSecs)) }
            if stopped { tags.append("后面没念") }
            let tail = tags.isEmpty ? "" : "（" + tags.joined(separator: "，") + "）"
            return String(format: "%.1f s 起：念 %d/%d 字／%.1f s，放到 %.1f s 为止%@",
                          startSecs, spokenChars, chars, readSecs, limitSecs, tail)
        }
    }

    /// 一次「按改后的词重配」的读数。
    struct DubResult {
        var lines: [DubLineReport]
        var textChars: Int
        var tts: SystemTTS.Report
        var passes: Int
        /// 新配音（进链后）有多长。
        var dubSecs: Double
        var picEnd: Double
        /// 新配音比画面短 ⇒ 补的静音；比画面长 ⇒ 丢掉的那一截（`overSecs`）。
        var padSecs: Double
        var overSecs: Double
        var fedSecs: Double
        var mux: VideoClip.MuxResult
        var outURL: URL
    }

    private struct PlaceResult {
        var reports: [DubLineReport]
        var tts: SystemTTS.Report
        var passes: Int
        var secs: Double
    }

    /// 「按改后的词重配」：一行一行念，**每行钉回它在原片上的起点**，然后装回原来那条画面。
    ///
    /// 和 `processVideo` 的区别在中间那一头：那一条拿视频自己的音轨进链，时长天生和画面一样；
    /// 这一条念的是他改过的字，字数和原来说的不一样 ⇒ 口型不再谈（用户明确不要），
    /// 但**位置要谈**：他定的口径是「每行钉原起点＋超长截断」。
    ///
    /// 摆法（一行 = 一句，0.1/53 起；51/52 那版一行是一窗 ≈50 s，实测句与句之间差好几秒）：
    /// - 起点 = 这一句原来的时刻（听写给的词时间戳，按句读和停顿切出来的）。
    /// - 上一句念完到这一句起点之间的空档填静音 ⇒ 没说话的地方还是没说话。
    /// - 这一句的地板 = 下一句的原起点（最后一句到画面末尾之后）。改长了就念到地板为止截断，
    ///   **宁可少念几个字，也不让后面每一句整体挪位**。
    /// - 只有一种情况会顺延：起点已经在过去（他把行序调了，或上一句截断后仍压过了这一句）。
    ///
    /// 整趟只开一次图、一份样本条件、一个 TTS 会话：按行重开 = 每行重栽 343 MB 的图。
    /// 画面仍是透传，一个像素不动。
    func dubVideo(inputVideo: URL, lines: [DubLine], sample: SampleStore.Sample?, refWav: URL?,
                  outputVideo: URL, pitchCents: Double, rate: Double = 1.0, voiceID: String?,
                  onStage: @escaping (String) -> Void = { VoiceJournal.line($0) }) async throws -> DubResult {
        let info = VideoClip.probe(inputVideo)
        let usable = lines.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let chars = usable.reduce(0) { $0 + $1.text.count }
        VoiceJournal.line("重配开跑 \(inputVideo.lastPathComponent)／\(info.line)／\(lines.count) 行（有字 \(usable.count) 行）\(chars) 字")
        guard info.hasVideo else { throw ChainError.input("\(inputVideo.lastPathComponent) 里没有画面轨") }
        guard !usable.isEmpty else { throw ChainError.input("稿子一行字都没有 ⇒ 先「提取台词」，或者自己写几句再配") }
        let outDir = outputVideo.deletingLastPathComponent()
        VoiceEngine.sweepVideoTemps(dir: outDir)
        let base = outputVideo.deletingPathExtension().lastPathComponent
        // 名字照 ⑤ 那套：中间量叫 `_chain.wav`，崩在半路时 `sweepVideoTemps` 下次开跑能扫掉
        let chainWav = outDir.appendingPathComponent(base + "_chain.wav")
        let rawWav = outDir.appendingPathComponent(base + "_raw.wav")
        let t0 = Date()
        let picEnd = info.videoStart + info.videoSecs
        let dir = modelDir

        let put = try await Task.detached(priority: .userInitiated) { () -> PlaceResult in
            let sr = AudioProcessor.sampleRate
            let est = Double(chars) / 4.1          // PC 实测：系统 TTS 念中文 ≈4.1 字/秒
            let cap = VoiceEngine.novelSecondsCap(dir: outDir)
            guard est <= cap else {
                throw ChainError.input(String(format: "%d 字 ≈ %.0f 分钟音频，这台机剩下的盘只够 %.0f 分钟"
                                                + "（两条 wav 每秒共占 64 KB，另留 1 GB 余量）⇒ 请把稿子分短些",
                                              chars, est / 60, cap / 60))
            }
            let voice = SystemTTS.pickVoice(identifier: voiceID)
            let how = voice.map { "语音 \($0.identifier)（\($0.language)）" } ?? "系统默认语音"
            VoiceJournal.line(String(format: "重配预算：%d 字 ≈ %.1f s 音频／语速 %.2f×／%@／画面到 %.2f s／%d 行",
                                     chars, est, rate, how, picEnd, usable.count))
            onStage("TTS 探针：\(how)")

            let driver = try ChainDriver(modelDir: dir)
            driver.onStage = { s in
                VoiceJournal.line(s)
                onStage(s)
            }
            let parts: ChainDriver.SampleParts
            if let s = sample {
                parts = try SampleStore.load(s)
                onStage("音色用样本「\(s.info.name)」：跳过 ①，不载 sv 图")
            } else if let r = refWav {
                let reference = try AudioProcessor.loadWAV16K(r, maxSeconds: ChainDriver.svMaxSecs)
                onStage("音色用现场参考 \(r.lastPathComponent)：读数 \(reference.count) 样本")
                parts = try driver.makeSample(reference: reference)
            } else {
                throw ChainError.input("既没在清单里选样本，也没有参考音频")
            }

            let pump = TTSPump(voice: voice, speed: rate)
            let outWriter = try AudioProcessor.WAVWriter(url: chainWav)
            let rawWriter = try AudioProcessor.WAVWriter(url: rawWav)
            var reports: [DubLineReport] = []
            var cursor = 0            // 已写进去的样本数 = 时间轴现在走到哪儿
            var passes = 0

            for (i, line) in usable.enumerated() {
                let wanted = max(0.0, line.startSecs)
                // 地板：下一行的原起点；最后一行放到画面末尾之后 0.6 s（回写那条规矩）
                let next = i + 1 < usable.count ? usable[i + 1].startSecs : picEnd + 0.6
                let start = max(wanted, Double(cursor) / sr)
                let limit = max(next, start + 0.5)
                let pushed = start > wanted + 0.05
                let room = max(0.5, limit - start)
                let roomN = Int(room * sr)

                // 空档填静音：一片最多 1 s，和 writeBack 那趟同一写法（峰值守卫是每片一次的）
                var gap = max(0, Int(start * sr) - cursor)
                while gap > 0 {
                    let n = min(gap, Int(sr))
                    let z = [Float](repeating: 0, count: n)
                    try outWriter.append(z)
                    try rawWriter.append(z)
                    cursor += n
                    gap -= n
                }

                let sents = SystemTTS.sentences(from: line.text)
                var pending: [Float] = []
                var fedN = 0            // 这一行喂进 TTS 的原声样本数（判断房间够不够用它，省得白念）
                var madeN = 0           // 这一行进链后念出来的样本数（截掉的账拿它减，才是同一个域）
                var written = 0         // 这一行真写进去的样本数
                var spokenChars = 0
                var stopped = false

                // 一片走完「转换 → 移调 → 截到地板 → 落盘」就丢掉，常驻只有这一片。
                func flush() throws {
                    guard !pending.isEmpty else { return }
                    passes += 1
                    let inSec = Double(pending.count) / sr
                    onStage(String(format: "第 %d/%d 行第 %d 片进链（%.0f s 音频）", i + 1, usable.count, passes, inSec))
                    let shaped = PostProcessor.pitchShift(
                        try driver.convert(source: pending, sample: parts), cents: pitchCents)
                    madeN += shaped.count
                    let take = min(shaped.count, max(0, roomN - written))
                    if take > 0 {
                        try outWriter.append(Array(shaped[0..<take]))
                        try rawWriter.append(Array(pending[0..<min(pending.count, take)]))
                        written += take
                        cursor += take
                    }
                    if take < shaped.count { stopped = true }
                    pending.removeAll(keepingCapacity: true)
                }

                for (j, s) in sents.enumerated() {
                    // 房间用光就别再念了：截断的口径是「宁可少念几个字」，白念一大段再扔掉是纯浪费
                    if Double(fedN) / sr >= room { stopped = true; break }
                    let got = try pump.speak(s)
                    pending.append(contentsOf: got)
                    fedN += got.count
                    spokenChars += s.count
                    if Double(pending.count) / sr >= VoiceEngine.convPassSeconds || j == sents.count - 1 {
                        try flush()
                    }
                    if stopped { break }
                }
                try flush()

                let rep = DubLineReport(wantedSecs: wanted, startSecs: start, limitSecs: limit,
                                        readSecs: Double(written) / sr,
                                        cutSecs: Double(max(0, madeN - written)) / sr,
                                        pushed: pushed, stopped: stopped,
                                        chars: line.text.count, spokenChars: spokenChars, text: line.text)
                reports.append(rep)
                VoiceJournal.line("重配第 \(i + 1)/\(usable.count) 行｜" + rep.line)
                onStage(String(format: "第 %d/%d 行已摆好：%.1f s 起，念 %.1f s%@",
                               i + 1, usable.count, start, rep.readSecs,
                               rep.cutSecs > 0.05 ? String(format: "（截掉 %.1f s）", rep.cutSecs) : ""))
            }
            pump.finish()
            try outWriter.finish()
            try rawWriter.finish()
            let secs = Double(cursor) / sr
            VoiceJournal.line(pump.report.line)
            let nPush = reports.filter { $0.pushed }.count
            let nCut = reports.filter { $0.cutSecs > 0.05 || $0.stopped }.count
            let cut = reports.reduce(0.0) { $0 + $1.cutSecs }
            VoiceJournal.line(String(format: "重配摆位完成：%d 行／%d 片／音频 %.2f s（画面到 %.2f s）"
                                     + "／顺延 %d 行／截断 %d 行共 %.1f s／墙钟 %.0f s（本片最大峰值 %.3f）",
                                     reports.count, passes, secs, picEnd, nPush, nCut, cut,
                                     Date().timeIntervalSince(t0), outWriter.maxPeak))
            return PlaceResult(reports: reports, tts: pump.report, passes: passes, secs: secs)
        }.value
        try? FileManager.default.removeItem(at: rawWav)

        let back = try await Task.detached(priority: .userInitiated) {
            try VoiceEngine.writeBack(video: inputVideo, audioWav: chainWav, padded: nil,
                                      audioSecs: put.secs, picEnd: picEnd,
                                      outDir: outDir, base: base, outputVideo: outputVideo,
                                      onStage: onStage)
        }.value
        for t in [chainWav, back.padWav] {
            guard let u = t else { continue }
            let sz = (try? u.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            do {
                try FileManager.default.removeItem(at: u)
                VoiceJournal.line("中间量已清 \(u.lastPathComponent) \(FileHistory.human(Int64(sz)))")
            } catch {
                let ne = error as NSError
                VoiceJournal.line("中间量没删掉 \(u.lastPathComponent)：\(ne.domain)#\(ne.code)｜\(ne.localizedDescription)")
            }
        }
        let over = max(0.0, put.secs - picEnd)
        VoiceJournal.line(String(format: "重配完成：%d 字 → 朗读 %.1f s → 链子 %.1f s／画面到 %.1f s"
                                 + "／补静音 %.1f s／超出丢掉 %.1f s｜口径 \(back.mux.cfgName) → %@ %.1f MB／墙钟 %.0f s",
                                 chars, put.tts.seconds, put.secs, picEnd,
                                 back.padSecs, over, back.landed.lastPathComponent,
                                 Double(back.mux.bytes) / 1_048_576, Date().timeIntervalSince(t0)))
        return DubResult(lines: put.reports, textChars: chars, tts: put.tts, passes: put.passes,
                         dubSecs: put.secs, picEnd: picEnd, padSecs: back.padSecs,
                         overSecs: over, fedSecs: back.fedSecs, mux: back.mux, outURL: back.landed)
    }

    // MARK: - 配音（对着静音画面自己念 → 换成选中样本的音色 → 装回原画面）

    /// 一次配音的读数。`leadSeconds` 是补在录音头上的静音：画面先起、录音跟着起，
    /// 中间差的那一点由 `MutedVideoPlayer.now` 量出来，不是猜的。
    struct VoiceOverResult {
        var recordedSeconds: Double
        var leadSeconds: Double
        var convertedSeconds: Double
        var passes: Int
        var picEnd: Double
        var padSecs: Double
        var overSecs: Double
        var mux: VideoClip.MuxResult
        var outURL: URL
    }

    /// 和 `processVideo` 只差两头，中间那趟分段进链一个字都不改：
    /// - 源不是片子里那条音轨，而是他对着画面录的那一条（片子有没有音轨都不看，原声整个不要）。
    /// - **不做整条拉伸**。录音本来就长在画面的时间轴上（头上补了 `leadSecs` 的静音），
    ///   再按「输出拉回源长」推一次，等于把他自己对着嘴型念好的位置又整体挪走。
    ///   分片那一趟仍按片钉回源长（`runSegments`），所以片与片之间不会累积偏移。
    ///
    /// 画面照旧透传，一个像素不动。
    func voiceOverVideo(inputVideo: URL, recordedWav: URL, leadSecs: Double,
                        sample: SampleStore.Sample?, refWav: URL?, outputVideo: URL,
                        pitchCents: Double = 0.0,
                        onStage: @escaping (String) -> Void = { VoiceJournal.line($0) }) async throws -> VoiceOverResult {
        let dir = modelDir
        let info = VideoClip.probe(inputVideo)
        let picEnd = info.videoStart + info.videoSecs
        let outDir = outputVideo.deletingLastPathComponent()
        let base = outputVideo.deletingPathExtension().lastPathComponent
        let lead = max(0.0, leadSecs)
        let t0 = Date()
        return try await Task.detached(priority: .userInitiated) {
            let name = inputVideo.lastPathComponent
            let how: String
            if let s = sample {
                how = "样本「\(s.info.name)」"
            } else if let r = refWav {
                how = "现场参考 \(r.lastPathComponent)"
            } else {
                throw ChainError.input("既没在清单里选样本，也没有参考音频（配音这一条没有自转换）")
            }
            VoiceJournal.line("配音开跑 \(name)／录音 \(recordedWav.lastPathComponent)／\(how)／\(info.line)")
            guard info.hasVideo else { throw ChainError.input("\(name) 里没有画面轨") }

            VoiceEngine.sweepVideoTemps(dir: outDir)
            let sr = AudioProcessor.sampleRate
            let rec = try AudioProcessor.loadWAV16K(recordedWav)
            let recSecs = Double(rec.count) / sr
            guard rec.count > 0 else { throw ChainError.input("录音是空的：先点「配音」对着画面念一段") }
            let total = recSecs + lead
            let cap = VoiceEngine.videoSecondsCap(dir: outDir, inputBytes: info.bytes)
            guard total <= cap else {
                throw ChainError.input(String(format: "录音 %.1f 分钟，这台机的盘和内存只够 %.1f 分钟"
                                                + "（中间 wav 每秒共占 72 KB，成片另算 ≈ 输入那条的 \(FileHistory.human(info.bytes))，"
                                                + "另留 1 GB 余量）⇒ 请分段配",
                                              total / 60, cap / 60))
            }
            var source = [Float](repeating: 0, count: Int(lead * sr))
            source.append(contentsOf: rec)
            VoiceJournal.line(String(format: "配音对时：录音 %.3f s ＋ 头上补静音 %.3f s ＝ %.3f s"
                                             + "（画面到 %.3f s／额度 %.1f s）｜链子按 2.5× 实时估 ≈ %.0f s 墙钟",
                                     recSecs, lead, total, picEnd, cap, total / 2.5))
            onStage("录音进链（\(String(format: "%.0f", total)) s）…")

            let driver = try ChainDriver(modelDir: dir)
            driver.onStage = { text in
                VoiceJournal.line(text)
                onStage(text)
            }
            let parts: ChainDriver.SampleParts
            if let s = sample {
                parts = try SampleStore.load(s)
                onStage("音色用样本「\(s.info.name)」：跳过 ①，不载 sv 图")
            } else if let r = refWav {
                let reference = try AudioProcessor.loadWAV16K(r, maxSeconds: ChainDriver.svMaxSecs)
                onStage("音色用现场参考 \(r.lastPathComponent)：读数 \(reference.count) 样本")
                parts = try driver.makeSample(reference: reference)
            } else {
                throw ChainError.input("参考没准备起来")
            }

            let chainWav = outDir.appendingPathComponent(base + "_chain.wav")
            let writer = try AudioProcessor.WAVWriter(url: chainWav)
            let (passes, outSamples) = try VoiceEngine.runSegments(
                driver: driver, parts: parts, source: source, writer: writer,
                pitchCents: pitchCents, onStage: onStage)
            try writer.finish()
            let convSecs = Double(outSamples) / sr
            VoiceJournal.line(String(format: "配音进链完成：%d 片／录音 %.2f s → 链子 %.2f s（不拉伸，位置照他自己对的）",
                                     passes, total, convSecs))

            let back = try VoiceEngine.writeBack(video: inputVideo, audioWav: chainWav,
                                                 padded: nil, audioSecs: convSecs,
                                                 picEnd: picEnd, outDir: outDir, base: base,
                                                 outputVideo: outputVideo, onStage: onStage)
            for t in [chainWav, back.padWav] {
                guard let u = t else { continue }
                let sz = (try? u.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                do {
                    try FileManager.default.removeItem(at: u)
                    VoiceJournal.line("中间量已清 \(u.lastPathComponent) \(FileHistory.human(Int64(sz)))")
                } catch {
                    let ne = error as NSError
                    VoiceJournal.line("中间量没删掉 \(u.lastPathComponent)：\(ne.domain)#\(ne.code)｜\(ne.localizedDescription)")
                }
            }
            let over = max(0.0, convSecs - picEnd)
            VoiceJournal.line(String(format: "配音完成：录音 %.1f s＋补头 %.3f s → 链子 %.1f s／画面到 %.1f s"
                                     + "／补静音 %.1f s／超出丢掉 %.1f s｜口径 \(back.mux.cfgName) → %@ %.1f MB／墙钟 %.0f s",
                                     recSecs, lead, convSecs, picEnd, back.padSecs, over,
                                     back.landed.lastPathComponent,
                                     Double(back.mux.bytes) / 1_048_576, Date().timeIntervalSince(t0)))
            return VoiceOverResult(recordedSeconds: recSecs, leadSeconds: lead,
                                   convertedSeconds: convSecs, passes: passes, picEnd: picEnd,
                                   padSecs: back.padSecs, overSecs: over,
                                   mux: back.mux, outURL: back.landed)
        }.value
    }

    // MARK: - 读小说（文本 → 系统 TTS → 现有样本链）
    /// 一次朗读的读数。`tts.line` 就是 A0 那一格的证据。
    struct NovelResult {
        var tts: SystemTTS.Report
        var passes: Int
        var convertedSeconds: Double
        var rawURL: URL
    }

    /// 一片进链的时长。按片而不是按句的理由写在下面那条注释里。
    static let novelPassSeconds: Double = 120

    /// 原声＋转换后两条 16 kHz int16 单声道，每秒音频占 32000×2 字节 ⇒ 两条 64 KB/秒。
    static let novelBytesPerSecond: Double = 64_000

    /// 上限这一格从「内存」换成了「磁盘」：流式落盘之后常驻只有当前一片（≤120 s ≈ 8 MB），
    /// 但写到一半把盘填满会更难看（半个 wav，播不了还占着）。所以开跑前照可用空间算，
    /// 留 1 GB 余量，超线照样在开跑之前一行话拒掉。
    static func novelSecondsCap(dir: URL) -> Double {
        let free = (try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage ?? 0
        let room = max(0.0, Double(free) - 1_000_000_000.0)
        return room / novelBytesPerSecond
    }

    /// 文本 → 分句系统朗读 → 按片过 ②③④ → **每片直接落盘**，最后是一个 wav（播放器只吃一个文件）。
    ///
    /// 为什么按片：ChainDriver 每段跑完就把图关掉（编码器三张 + DiT 七张 + vocos 一张
    /// ≈343 MB 的载入）。按句转换 = 每句重开一遍图，300 句就是 300 次。按片切只落在句读上
    /// ⇒ 编码器缓存清零正好赶上停顿，听不见接缝；图和样本条件整趟只载一次。
    ///
    /// 为什么落盘也按片：整章的原声和转换后都不在内存里攒了（见 `AudioProcessor.WAVWriter`），
    /// 峰值守卫跟着变成**每片**一个——一片过冲不再把整章一起压小。
    ///
    /// 音色来源和 `convert` 一样：样本优先，没样本就用现场参考；两者都空直接报错
    /// （文本没有"自转换"这一说——源是合成声，转给自己听没意义）。
    /// rawTTSWav: 系统原声也存一份，好和转换后的对着听。
    func readNovel(text: String, sample: SampleStore.Sample?, refWav: URL?,
                   outputWav: URL, rawTTSWav: URL, pitchCents: Double = 0.0,
                   rate: Double = 1.0,
                   voiceID: String? = nil,
                   onStage: @escaping (String) -> Void = { VoiceJournal.line($0) }) async throws -> NovelResult {
        let dir = modelDir
        return try await Task.detached(priority: .userInitiated) {
            let events = SpeechMarkup.parse(text)
            var speakTotal = 0
            var pauseCount = 0
            var speechChars = 0
            var pauseSecs = 0.0
            for e in events {
                switch e {
                case .speak(let t, _):
                    speakTotal += 1
                    speechChars += t.count
                case .pause(let s):
                    pauseCount += 1
                    pauseSecs += s
                }
            }
            guard speakTotal > 0 else {
                throw ChainError.input("文本里没有可朗读的文字（全是空白或标记）")
            }
            let est = Double(speechChars) / 4.1 / max(0.1, rate) + pauseSecs  // PC 实测：系统 TTS 念中文 ≈4.1 字/秒
            let cap = VoiceEngine.novelSecondsCap(dir: outputWav.deletingLastPathComponent())
            guard est <= cap else {
                throw ChainError.input(String(format: "%d 字 ≈ %.0f 分钟音频，这台机剩下的盘只够 %.0f 分钟"
                                                + "（两条 wav 每秒共占 64 KB，另留 1 GB 余量）⇒ 请按章分开读",
                                              text.count, est / 60, cap / 60))
            }
            // 实测两个倍率：合成 ≈5.5× 实时、整链 ≈2.5× 实时 ⇒ 墙钟约 = 音频秒×(1/5.5+1/2.5)
            let estWall = est * (1.0 / 5.5 + 1.0 / 2.5)
            VoiceJournal.line(String(format: "读小说预算：%d 字 → %d 段朗读 + %d 处停顿（共 %.1f s）≈ %.1f 分钟音频 ≈ 盘上 %.1f MB ≈ 墙钟 %.0f 分钟（盘剩 %.0f 分钟额度）",
                                     text.count, speakTotal, pauseCount, pauseSecs, est / 60,
                                     est * VoiceEngine.novelBytesPerSecond / 1e6,
                                     estWall / 60, cap / 60))
            let voice = SystemTTS.pickVoice(identifier: voiceID)
            let how = voice.map { "语音 \($0.identifier)（\($0.language)）" } ?? "系统默认语音"
            VoiceJournal.line(String(format: "读小说开跑：%d 字 → %d 段朗读 + %d 处停顿（%.1f s）／语速 %.2f×／%@／装了的中文 voice %d 个／会话 %@",
                                     text.count, speakTotal, pauseCount, pauseSecs, rate, how,
                                     SystemTTS.chineseVoices().count, SystemTTS.sessionLine()))
            onStage("TTS 探针：\(how)")

            let driver = try ChainDriver(modelDir: dir)
            driver.onStage = { text in
                VoiceJournal.line(text)
                onStage(text)
            }
            let parts: ChainDriver.SampleParts
            if let s = sample {
                parts = try SampleStore.load(s)
                onStage("音色用样本「\(s.info.name)」：跳过 ①，不载 sv 图")
            } else if let r = refWav {
                let reference = try AudioProcessor.loadWAV16K(r, maxSeconds: ChainDriver.svMaxSecs)
                onStage("音色用现场参考 \(r.lastPathComponent)：读数 \(reference.count) 样本")
                parts = try driver.makeSample(reference: reference)
            } else {
                throw ChainError.input("既没在清单里选样本，也没有参考音频")
            }

            let pump = TTSPump(voice: voice, speed: 1.0)
            let rawWriter = try AudioProcessor.WAVWriter(url: rawTTSWav)
            let outWriter = try AudioProcessor.WAVWriter(url: outputWav)
            var pending: [Float] = []
            var passes = 0
            var outSamples = 0
            let sr = SystemTTS.sampleRate
            var speakDone = 0
            let t0 = Date()

            func flushPending() throws {
                guard !pending.isEmpty else { return }
                passes += 1
                let inSec = Double(pending.count) / sr
                VoiceJournal.line(String(format: "第 %d 片：第 %d/%d 段，进链 %.1f s（累计音频 %.1f s）",
                                         passes, speakDone, speakTotal, inSec, pump.report.seconds))
                onStage(String(format: "第 %d 片进链（%.0f s 音频，已念 %d/%d 段）",
                               passes, inSec, speakDone, speakTotal))
                // 一片走完「转换 → 移调 → 落盘」就全部丢掉，下一片重新分配：
                // 常驻内存因此只有这一片，和整章多长无关。
                let raw = pending
                var spoken = pending
                if abs(rate - 1.0) > 1e-6 {
                    spoken = PostProcessor.timeStretch(spoken, rate: rate)
                    VoiceJournal.line(String(format: "第 %d 片语速 %.2f×：%.2f s → %.2f s",
                                             passes, rate, inSec,
                                             Double(spoken.count) / sr))
                }
                let shaped = PostProcessor.pitchShift(
                    try driver.convert(source: spoken, sample: parts), cents: pitchCents)
                try outWriter.append(shaped)
                try rawWriter.append(raw)
                outSamples += shaped.count
                let done = Double(outSamples) / sr
                VoiceJournal.line(String(format: "第 %d 片落盘：累计输出 %.1f s／两个文件共 %.1f MB（墙钟 %.0f s）",
                                         passes, done,
                                         done * VoiceEngine.novelBytesPerSecond / 1e6,
                                         Date().timeIntervalSince(t0)))
                onStage(String(format: "第 %d 片已落盘：累计 %.0f s 音频（%.1f MB）",
                               passes, done, done * VoiceEngine.novelBytesPerSecond / 1e6))
                pending.removeAll(keepingCapacity: true)
            }

            for e in events {
                switch e {
                case .speak(let segment, let style):
                    let samples = try pump.speak(segment,
                                                 rateScale: style.rateScale,
                                                 pitchSemitones: style.pitchSemitones,
                                                 volumeScale: style.volumeScale)
                    pending.append(contentsOf: samples)
                    speakDone += 1
                    if Double(pending.count) / sr >= VoiceEngine.novelPassSeconds {
                        try flushPending()
                    } else if speakDone % 10 == 0 {
                        onStage(String(format: "念到第 %d/%d 段，累计 %.0f s 音频",
                                       speakDone, speakTotal, pump.report.seconds))
                    }
                case .pause(let secs):
                    // 停顿不进转换链：静音进 MeanVC 可能被脑补成噪声。先把前面的朗读落成一片，再直接写零。
                    try flushPending()
                    let n = Int((secs * sr).rounded())
                    if n > 0 {
                        let zeros = [Float](repeating: 0, count: n)
                        try outWriter.append(zeros)
                        try rawWriter.append(zeros)
                        outSamples += n
                        let done = Double(outSamples) / sr
                        VoiceJournal.line(String(format: "写停顿 %.2f s：静音 %d 样本直接落盘（不进转换链），累计输出 %.1f s",
                                                 secs, n, done))
                        onStage(String(format: "写停顿 %.2f s（累计 %.0f s 音频）", secs, done))
                    }
                }
            }
            try flushPending()
            pump.finish()
            // 先收输出那份：收尾现在能抛（seek 是 throws 的），他要听的文件先落定，
            // 免得原声那步炸了把两个都留在「头里长度还是 0」的状态。
            try outWriter.finish()
            try rawWriter.finish()

            VoiceJournal.line(pump.report.line)
            VoiceJournal.line(String(format: "读小说完成：%d 片，转换后 %.2f s，整趟墙钟 %.1f s → %@（本片最大峰值 %.3f）",
                                     passes, Double(outSamples) / SystemTTS.sampleRate,
                                     Date().timeIntervalSince(t0), outputWav.lastPathComponent,
                                     outWriter.maxPeak))
            return NovelResult(tts: pump.report, passes: passes,
                               convertedSeconds: Double(outSamples) / SystemTTS.sampleRate,
                               rawURL: rawTTSWav)
        }.value
    }
}
