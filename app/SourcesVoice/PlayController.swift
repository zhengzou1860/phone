import Foundation
import AVFoundation

/// 播放转换结果。
///
/// 「界面显示播放中、一点声音没有」这件事有三个来源，这里一个个堵掉：
/// 1. 录完音之后 AVAudioSession 还是 `.playAndRecord`，这种会话默认把输出路由到**听筒**，
///    不贴耳朵就听不见 ⇒ 播之前切成 `.playback`（外放）。
/// 2. `AVAudioPlayer.play()` 是**返回 Bool** 的，旧代码直接忽略 ⇒ 失败了 `isPlaying` 还置成
///    true，按钮永远停在「播放中」。
/// 3. 放完之后没人把状态收回来 ⇒ 同一格第二次点不动。
///
/// 顺带把这条 wav 的峰值/rms 写进磁盘日志：手机上「链子到底有没有出声」只有这一处能看出来，
/// 别靠耳朵猜。
///
/// ## 语速怎么走
/// `AVAudioPlayer.rate` 是变调的（磁带快进），`AVAudioEngine` + `AVAudioUnitTimePitch` 在真机上没验证过、
/// 起不来就只能退回原速。这里改用 `AVPlayer`：`AVPlayerItem.audioTimePitchAlgorithm = .timeDomain`
/// 让 rate 只改时长、音高钉死不动；播放中拖滑杆当场跟，不重播。
@MainActor
final class PlayController: NSObject, ObservableObject {
    @Published var isPlaying = false
    @Published var status = ""
    /// 正在响的是哪一条。① 和 ④ 各挂一个播放器共用这一个 controller，
    /// 只留 isPlaying 的话「播放中」会同时点亮在两条上，看不出谁在响。
    @Published var playingURL: URL?

    /// 语速倍率 0.5–2.0，1.0 是原速，音高不动。正在播的那一条当场跟着变，不用停了重播。
    /// 存 UserDefaults：调顺手之后就别每次开 app 再调一遍。
    @Published var rate: Float {
        didSet {
            guard rate != oldValue else { return }
            UserDefaults.standard.set(rate, forKey: "playRate")
            if isPlaying { avPlayer.rate = rate }
            VoiceJournal.line(String(format: "语速设成 %.2f×（音高不动）", rate))
        }
    }

    private let avPlayer = AVPlayer()
    private var endObserver: NSObjectProtocol?
    private var failObserver: NSObjectProtocol?

    override init() {
        let saved = UserDefaults.standard.float(forKey: "playRate")
        rate = (saved >= 0.5 && saved <= 2.0) ? saved : 1.0
        super.init()
    }

    func play(url: URL) {
        stop()
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default)
            try session.setActive(true)
            VoiceJournal.line("会话已切 playback；输出路由 " + routeText(session))
        } catch {
            VoiceJournal.line("播放前设会话失败：\(error.localizedDescription)")
        }

        status = ""
        let item = AVPlayerItem(url: url)
        item.audioTimePitchAlgorithm = .timeDomain
        avPlayer.replaceCurrentItem(with: item)
        avPlayer.automaticallyWaitsToMinimizeStalling = false
        avPlayer.isMuted = false
        avPlayer.volume = 1.0
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let s = self, s.playingURL == url else { return }
                s.finishPlayback("放完了")
            }
        }
        failObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main
        ) { [weak self] note in
            let err = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            let msg = err?.localizedDescription ?? "未知"
            Task { @MainActor in
                guard let s = self, s.playingURL == url else { return }
                s.finishPlayback("播放失败：\(msg)")
                VoiceJournal.line("播放失败：\(msg)")
            }
        }
        isPlaying = true
        playingURL = url
        avPlayer.playImmediately(atRate: rate)
        status = String(format: "播放中（语速 %.2f×，音高不动）", rate)
        VoiceJournal.line(String(format: "走 AVPlayer 播 %@：语速 %.2f×｜%@",
                                 url.lastPathComponent, rate, formatText(url)))
        measure(url)
    }

    private func finishPlayback(_ text: String) {
        avPlayer.pause()
        removeObservers()
        isPlaying = false
        playingURL = nil
        status = text
    }

    private func removeObservers() {
        if let o = endObserver { NotificationCenter.default.removeObserver(o) }
        if let o = failObserver { NotificationCenter.default.removeObserver(o) }
        endObserver = nil
        failObserver = nil
    }

    func stop() {
        avPlayer.pause()
        avPlayer.replaceCurrentItem(with: nil)
        removeObservers()
        isPlaying = false
        playingURL = nil
    }

    /// 现在的输出设备一句话写进日志（听筒/外放/耳机在日志里分得开）
    private func routeText(_ session: AVAudioSession) -> String {
        session.currentRoute.outputs.map { "\($0.portName)/\($0.portType.rawValue)" }
            .joined(separator: ",")
    }

    /// 真实格式要从文件头读。
    private func formatText(_ url: URL) -> String {
        guard let f = try? AVAudioFile(forReading: url) else { return "格式读不出来" }
        let fmt = f.processingFormat
        let frames = Int(f.length)
        return String(format: "%d 帧 / %d Hz / %d 声道 / %.2f s",
                      frames, Int(fmt.sampleRate), Int(fmt.channelCount),
                      Double(frames) / fmt.sampleRate)
    }

    private func measure(_ url: URL) {
        Task.detached(priority: .utility) {
            guard let s = try? AudioProcessor.loadWAV16K(url) else {
                VoiceJournal.line("测峰值失败：读不出 \(url.lastPathComponent)")
                return
            }
            var peak: Float = 0
            var sum = 0.0
            for v in s {
                let a = abs(v)
                if a > peak { peak = a }
                sum += Double(v) * Double(v)
            }
            let rms = (sum / Double(max(s.count, 1))).squareRoot()
            // 文件名必须在这一行里：他一次跑会连着播「系统原声」和「转换成品」两个文件，
            // 只留三个数就成了两行没有主人的读数，正是要分的时候分不出来。
            VoiceJournal.line(String(format: "输出实测 %@ 样本 %d / 峰值 %.4f / rms %.5f%@",
                                     url.lastPathComponent, s.count, peak, rms,
                                     rms < 0.001 ? " ⇒ 这条基本是静音" : ""))
        }
    }
}
