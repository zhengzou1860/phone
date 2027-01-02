import Combine
import CoreML
import PhotosUI
import SwiftUI
import UIKit

@main
struct SwapApp: App {
    @UIApplicationDelegateAdaptor(SwapAppDelegate.self) private var delegate

    init() {
        // 先夹一次存着的认人余弦，再建界面：@AppStorage 是在这里之后才读的，
        // 晚一步滑杆就按旧数画把手。
        SwapCast.seatCosRange()
        // AVFoundation 抛的是 Objective-C 异常，Swift 的 do/catch 抓不住，进程当场就没了，
        // 盘上只剩半截日志。这个钩子是唯一能在断气前把死因写进 swap_log.txt 的地方。
        NSSetUncaughtExceptionHandler { ex in
            SwapJournal.line("未捕获异常 \(ex.name.rawValue)｜\(ex.reason ?? "-")")
            for f in ex.callStackSymbols.prefix(8) { SwapJournal.line("  栈 \(f)") }
        }
    }

    var body: some Scene {
        WindowGroup {
            SwapContentView()
        }
    }
}

/// 横屏只借给全屏预览那一阵，其余时候整台机器仍钉在竖屏。
/// plist 那一张表管「系统允许哪些方向」（不列横屏就 requestGeometryUpdate 转不过去），
/// 这一句管「此刻要哪个」——两边都得点头，屏幕才真的转。
final class SwapAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        SwapRotate.landscape ? .landscapeRight : .portrait
    }
}

enum SwapRotate {
    static var landscape = false

    /// 进全屏叫一次（true）、出全屏叫一次（false）。不缓存「已经转过了」：cover 刚挂上那一下请求常被系统按旧口径拒掉，
    /// 于是 onAppear 再叫一次，第二次落在新界面上——被拒那一次会留在流水里，看得到到底是哪一步没转。
    static func apply(_ want: Bool) {
        landscape = want
        guard let s = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) else {
            SwapJournal.line("全屏 没找到在前台的窗口场景：方向没改")
            return
        }
        s.requestGeometryUpdate(.iOS(interfaceOrientations: want ? .landscapeRight : .portrait)) { err in
            SwapJournal.line("全屏 方向请求被拒：\(err.localizedDescription)")
        }
        s.keyWindow?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
    }
}

/// 预览往界面上递的那几样。引擎的回调只捕这一个类实例（它跟着 @StateObject 活一辈子），
/// 不捕 view 那个 struct 的副本——副本每刷新一帧就换一份，抓住旧的写 @State 就是空写。
final class SwapPreviewMirror: ObservableObject {
    @Published var img: UIImage?
    /// 只装「点了这一下」的一句话答案（被挡、停了、开跑）；处理过程的逐秒实况不再往这里递
    @Published var status = ""
    /// 这一趟的整份账：不在界面上摆，只喂「发到电脑」那一份正文
    var report = ""
    @Published var on = false
    @Published var pos = 0.0
    @Published var dur = 0.0
    @Published var person = ""
    /// 手指压在滑杆上的那一阵：位置引擎那一跳不许把 thumb 拽回去（不进 @Published，它不该引起重画）
    var dragging = false
    /// 模型下载/就位的那一句（0.33 起模型单独下到手机上，第一次用时那一下是几百 MB）
    @Published var modelText = ""
}

/// 目标表的一位：视频里要找的那张脸（照片算出来的身份）＋ 要换成的那张脸（已存的人或一张源脸照片）。
struct SwapCastSlot {
    var targetImg: UIImage?
    var targetFile = ""
    var targetEmb: [Float] = []
    var targetSide = 0.0
    var targetNote = ""
    var sourceId = ""
    var sourceName = ""
    var sourceEmb: [Float] = []
    var sourceNote = ""

    var used: Bool { targetImg != nil || !targetEmb.isEmpty || !sourceEmb.isEmpty }
}

/// 选片、开始换脸这一摊的状态。界面上不摆处理过程流水（0.25 起按他令撤掉），
/// 跑起来的实况只落在磁盘流水里、由「发到电脑」整份交出去；后台线程不许直接碰 SwiftUI 的 @State。
struct SwapContentView: View {
    /// 开屏扫临时件只扫一次：`fullScreenCover` 收场也会再触发一次 onAppear，扫第二次就把人刚挑好、
    /// 还没出片的那份吃掉了
    private static var tmpSwept = false
    @State private var facts: [String] = []
    @State private var videoURL: URL?
    /// ②的第二条来路：贴一条视频直链。linkText＝输入框，stream＝那条还在下的流（nil＝没贴过或已收尾）
    @State private var linkText = ""
    @State private var linkNote = ""
    @State private var stream: SwapStore.Streamer?
    @State private var picking: String = ""          // "target" / "replace" / "video"：谁的选片器开着
    @State private var pickSlot = 0                  // 选片器回来落到目标表哪一位
    @State private var running = false
    @State private var unitIdx = 0                   // 默认 units[0] = cpuOnly：0.39 上机四档实测
                                                     // CPU 890／GPU 1043／all 1045／ANE 815（每档 5 格均速），
                                                     // all 那一格跟 GPU 一模一样＝CoreML 自己挑的是 GPU，比纯 CPU 还慢 18 %，
                                                     // 而且两份网的足迹要到 854 MB；CPU 那一档全程 44 MB。
                                                     // ANE 只快 8 %，而它内部按 fp16 摆，赔多少精度等量速那一句「离 CPU 那一份几灰阶」说了再定。
    @State private var longIdx = 0                   // 默认 1920（长边上限）
    /// 认人阈值那一格：存进 UserDefaults（键在 SwapCast.cosKey），下次开 App 还在，整片和预览共用同一个数
    @AppStorage(SwapCast.cosKey) private var matchCosVal = SwapCast.cosStart   // ＝最保守那一头（上限 0.50）
    @State private var result = ""
    @State private var outURL: URL?
    /// 一按量四档算力：这一趟几十秒（每档重新装一次两张网），只在后台跑，最后一句留在界面上
    @State private var benchBusy = false
    @State private var benchText = ""

    @State private var idents: [SwapIdents.Item] = []
    @State private var identNote = ""
    @State private var renaming = false
    @State private var renameId = ""
    @State private var renameText = ""
    @State private var deleting = false
    @State private var delId = ""
    @State private var delName = ""

    /// 目标表 1–3 位。逐个上传、逐个认脸、逐个配替换脸；预览和整片都按这张表跑
    @State private var slots: [SwapCastSlot] = [SwapCastSlot(), SwapCastSlot(), SwapCastSlot()]
    @State private var castBusy = false              // 正在给某一张照片算特征
    @State private var castText = ""

    @State private var sendStatus = ""
    @State private var sending = false
    @State private var modelBusy = false

    /// 预览那一格界面上看到的东西
    @StateObject private var pv = SwapPreviewMirror()
    /// 全屏横屏那一档开着没有（开着一趟只借横屏这一阵，退出就还回竖屏）
    @State private var pvFull = false
    /// 整台手机同时只跑一路预览，挂在类型上：挂在 struct 上每刷一次界面就换一个实例（新的那条队列白建）
    fileprivate static let engine = SwapPreview()

    static let units: [(String, MLComputeUnits)] = [
        ("CPU(cpuOnly)", .cpuOnly),
        ("GPU(cpuAndGPU)", .cpuAndGPU),
        ("all", .all),
        ("ANE(cpuAndNeuralEngine)", .cpuAndNeuralEngine),
    ]
    static let longs = [1920, 1280, 960, 640]

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text("环境").font(.headline)
                    ForEach(facts, id: \.self) { Text($0).font(.caption) }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("模型").font(.headline)
                        Text("先从同一张网上的电脑拿模型（手机直连 GitHub 慢得离谱），"
                             + "第一次会问「允许访问本地网络」，点允许。电脑不在就走 GitHub 那条。")
                            .font(.caption2)
                        Text("改了程序不用重下模型；模型换了才重下。盘上齐着时这个按钮只核对版本，不搬字节。")
                            .font(.caption2)
                        Button(modelBusy ? "核对中…" : (SwapStore.haveAll() ? "核对模型版本（不重下）" : "下模型")) { downloadModels() }
                            .buttonStyle(.bordered)
                            .disabled(modelBusy || running || pv.on || castBusy)
                        Text(pv.modelText.isEmpty ? SwapStore.statusLine() : pv.modelText)
                            .font(.caption)
                            .textSelection(.enabled)
                    }

                    Divider()

                    VStack(alignment: .leading, spacing: 6) {
                        Text("已存的人（替换脸库）").font(.headline)
                        Text("一人一份身份。目标表里每一张目标脸都可以从这里点一个当替换脸；"
                             + "也可以临时选一张源脸照片，选完自动存进来。")
                            .font(.caption2)
                        if idents.isEmpty {
                            Text("（列表空着。在目标表里上传目标照后，选一张源脸照片当替换脸就会存进来）").font(.caption)
                        }
                        ForEach(idents, id: \.id) { it in
                            HStack(spacing: 6) {
                                Text(it.name)
                                Text(it.bytes >= 1_048_576
                                    ? String(format: "%.2f MB", Double(it.bytes) / 1_048_576)
                                    : String(format: "%.1f KB", Double(it.bytes) / 1024))
                                    .font(.caption2)
                                Spacer(minLength: 4)
                                Button("改名") { startRename(it) }
                                    .buttonStyle(.borderless)
                                    .disabled(castLocked)
                                Button("删") { startDelete(it) }
                                    .buttonStyle(.borderless)
                                    .disabled(castLocked)
                            }
                            .font(.caption)
                        }
                        if !identNote.isEmpty { Text(identNote).font(.caption).textSelection(.enabled) }
                    }
                    .alert("改名", isPresented: $renaming) {
                        TextField("名字", text: $renameText)
                        Button("存") { commitRename() }
                        Button("取消", role: .cancel) { renameId = "" }
                    }
                    .alert("删掉「\(delName)」？", isPresented: $deleting) {
                        Button("删", role: .destructive) { commitDelete() }
                        Button("留着", role: .cancel) { delId = "" }
                    } message: {
                        Text("删了就只能重挑那张照片再算一次身份；目标表里用到它的那一位要重新选。")
                    }

                    Divider()

                    VStack(alignment: .leading, spacing: 8) {
                        Text("多人换脸（目标表 1–3 张）").font(.headline)
                        Text("逐张上传视频里的目标人脸：上传 → 认到那张脸 → 给它选替换脸（已存的人或一张源脸照片）。"
                             + "视频里认到哪张目标脸，就换上它对应的替换脸；没认到的不动。")
                            .font(.caption2)
                        if !castText.isEmpty {
                            Text(castText).font(.caption).textSelection(.enabled)
                        }

                        ForEach(0 ..< 3, id: \.self) { i in slotCard(i) }

                        Text("特征表（预览跑着时锁住；停了就能改）").font(.headline)
                        ForEach(0 ..< 3, id: \.self) { i in
                            if slots[i].used {
                                Text(featureRow(i)).font(.caption).textSelection(.enabled)
                            }
                        }
                        let plan = castPlan
                        if !plan.problem.isEmpty {
                            Text(plan.problem).font(.caption2).foregroundColor(.orange)
                        }

                        Button(videoURL == nil ? "② 选一条要换脸的视频（整片和预览共用）"
                                               : "② 视频：\(videoURL!.lastPathComponent)（点它换一条）") {
                            picking = "video"
                        }
                        .buttonStyle(.bordered)
                        .disabled(castLocked)

                        // ②的另一条来路：不从相册挑，贴一条直链，边下边看。
                        // 落盘是落的（reader 只吃本地可读文件），但不用等整份下完——
                        // 头几 MB 到位、轨道读得出来就开跑，那一段的等法在 SwapPreview.waitReadable
                        HStack {
                            TextField("或贴一条视频直链 https://…/x.mp4", text: $linkText)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .font(.footnote)
                            Button("贴链接边下边看") { useLink() }
                                .buttonStyle(.bordered)
                                .disabled(castLocked || linkText.trimmingCharacters(in: .whitespaces).isEmpty)
                        }
                        if !linkNote.isEmpty {
                            HStack {
                                Text(linkNote).font(.caption2).textSelection(.enabled)
                                Spacer()
                                if stream?.growing == true {
                                    Button("停这条链接") { stopLink() }.buttonStyle(.bordered)
                                }
                                if stream != nil {
                                    Button("删这条临时片") { dropLinkTmp() }.buttonStyle(.bordered)
                                }
                            }
                        }
                        Text("直链才算：分享页那种链接（点进去是网页的）不算｜索引压在文件尾的片子（非 faststart）要等整份下完才读得出轨道｜"
                             + "预览不等下完，出片要等｜拖过头会弹回已下到的那一秒｜"
                             + "下的那份落在沙盒临时件里：出片跑完自动还、换一条也自动还，"
                             + "只预览没出片的点「删这条临时片」，这一版起开 app 还会先扫一遍上次剩的")
                            .font(.caption2).textSelection(.enabled)

                        Picker("算力单元", selection: $unitIdx) {
                            ForEach(0 ..< Self.units.count, id: \.self) { i in
                                Text(Self.units[i].0).tag(i)
                            }
                        }
                        .pickerStyle(.segmented)
                        .disabled(castLocked)
                        Picker("长边上限", selection: $longIdx) {
                            ForEach(0 ..< Self.longs.count, id: \.self) { i in
                                Text("\(Self.longs[i]) px").tag(i)
                            }
                        }
                        .pickerStyle(.segmented)
                        .disabled(castLocked)
                        // 这一格只管「像到什么程度才算这个人」：素材里的小脸、侧脸、运动糊全挤在 0.1~0.5 那一段，
                        // 一个数服务不了所有片子，所以交给现场拖。拖到底＝0.02，等于基本不看余弦：先用它看清
                        // 「这些脸到底认不认得到」，再往上找那道刚好不换错人的线（0.4 往上就开始漏清楚的大脸）。
                        // 0.55 之前它还兼着当尺寸旋钮——想把远镜头的小脸捞回来就得把它压低，
                        // 而它一压低，清楚大脸那边也把路人放了进来。0.56 把两条拆开，0.57 又把尺寸那条
                        // 钉在量出来的最小能换值上（SwapCast.identMinPx＝24 px），界面上只剩这一格要拖。
                        HStack {
                            Text("认人阈值")
                            Slider(value: $matchCosVal, in: SwapCast.cosMin ... SwapCast.cosMax, step: 0.01)
                            Text(String(format: "%.2f", SwapCast.matchCos))
                                .monospacedDigit().frame(minWidth: 42, alignment: .trailing)
                        }
                        .disabled(castLocked)
                        Text("整片与预览共用｜这一格存着，下次开还在")
                            .font(.caption).textSelection(.enabled)
                        Text("大小那条不调了：短边不到 "
                             + String(format: "%.0f", SwapCast.identMinPx)
                             + " px 的脸不量身份（这条是同一张 788 px 大脸整幅缩小、走 app 同一条链量出来的"
                             + "最小能换值，32 px 时身份证只比大脸那次低 0.067，再往下是检测器先掉链子）")
                            .font(.caption).textSelection(.enabled)
                        Text("还有一条也不调：短边不到 "
                             + String(format: "%.0f", SwapCast.blurPx)
                             + " px 的那一档（112 裁片是上采样糊出来的，整段余弦被抬高）还要领先次近 "
                             + String(format: "%.2f", SwapCast.matchMargin) + "（上面那道拖到多低都带这条）")
                            .font(.caption).textSelection(.enabled)

                        // 量速不动开始换脸那一步：只把上面那格「算力单元」该点哪一个量出来。
                        // 0.38 上机每帧 1230 ms，钱全在换脸网一次前向，四档各装各跑一遍才知道
                        // CoreML 在 A13 上给这一档挑的是哪块硬件。
                        Button(benchBusy ? "量四档算力跑着…（一行一行出数，几十秒）" : "量一下这四档算力（几十秒，不换脸）") {
                            startBench()
                        }
                        .buttonStyle(.bordered)
                        .disabled(castLocked || benchBusy)
                        if !benchText.isEmpty {
                            Text(benchText).font(.caption).textSelection(.enabled)
                        }

                        // 点下去立刻置灰 + 改文案：界面上没有流水，这一下的反馈就在按钮自己身上
                        Button(running ? "换脸跑着…（跑完这里给一句话）" : "开始整片换脸") {
                            startSwap()
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(running || !castReady || videoURL == nil || castBusy)

                        if !result.isEmpty {
                            Text(result).font(.caption).textSelection(.enabled)
                        }
                        if let o = outURL {
                            Button("成片留在沙盒：\(o.lastPathComponent)（点开路径）") {
                                result = o.path
                            }
                            .buttonStyle(.bordered)
                        }
                        Button(sending ? "发送中…" : "发到电脑") { sendReport() }
                            .buttonStyle(.bordered)
                            .disabled(sending)
                        if !sendStatus.isEmpty { Text(sendStatus).font(.caption) }
                    }

                    Divider()

                    VStack(alignment: .leading, spacing: 6) {
                        Text("换脸预览（只看、不导出、手机侧一个字节都不写）").font(.headline)

                        // 这一格约手机屏 1/3 高：目标表里有几张脸，就在这一格里逐个换成各自的替换脸
                        ZStack {
                            Color(white: 0.10)
                            if let im = pv.img {
                                Image(uiImage: im).resizable().scaledToFit()
                            } else {
                                Text(pv.on ? "开跑了，第一格要等两张网装好" : "（还没开）")
                                    .font(.caption).foregroundColor(.gray)
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 190, maxHeight: 300)
                        .clipped()

                        Text("预览吃的就是上面那张目标表。要改表先「停预览」，改完再开。").font(.caption)
                        if pv.on && !pv.person.isEmpty {
                            Text("这一趟目标表：\(pv.person)").font(.caption)
                        }

                        HStack(spacing: 6) {
                            Text("位置").font(.caption)
                            Slider(value: $pv.pos, in: 0 ... max(0.1, pv.dur), onEditingChanged: { began in
                                pv.dragging = began
                                if !began { seekPreview(pv.pos) }
                            })
                            .disabled(!pv.on)
                            Text(String(format: "共 %.0f s", pv.dur)).font(.caption)
                        }
                        .font(.caption)

                        Button(pv.on ? "停预览" : "开始预览") { togglePreview() }
                            .buttonStyle(.borderedProminent)
                            .disabled(!pv.on && !previewBlock.isEmpty)
                        Button("全屏横屏（带声音）") { pvFull = true }
                            .buttonStyle(.bordered)
                        if !previewBlock.isEmpty { Text(previewBlock).font(.caption2) }
                        // 只递这一下点出来的那句答案（被挡／开了／停了）；跑动中的逐秒实况不再上界面
                        if !pv.status.isEmpty { Text(pv.status).font(.caption).textSelection(.enabled) }
                    }

                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            .navigationTitle("换脸出片")
            // 全屏预览这一档：开的时候借横屏，关的时候还回竖屏（方向由 SwapRotate 那一句口径说了算）
            .fullScreenCover(isPresented: $pvFull) {
                SwapPreviewFull(pv: pv, block: previewBlock,
                                onToggle: { togglePreview() },
                                onSeek: { seekPreview($0) },
                                onClose: { pvFull = false })
            }
            .onChange(of: pvFull) { _, on in SwapRotate.apply(on) }
            .onAppear {
                facts = SwapFacts.lines()
                idents = SwapIdents.list()
                // 上一次退出时留在 tmp 的那批（相册选片副本＋贴链接下的那份）这次进来就该没了。
                // 出片跑完会还输入、换一条会还旧的，唯独「只预览没出片就退出」那一条路没人管——
                // 沙盒那条临时片能留到下次开 app，手机存储里那条片子（可能几百 MB）就一直躺着。
                // keep 给一条不可能存在的路径＝整批都算旧的
                if !Self.tmpSwept {
                    Self.tmpSwept = true
                    let bytes = reclaimOldPicks(keep: URL(fileURLWithPath: "/__none__"))
                    if bytes > 0 {
                        SwapJournal.line("开屏清扫：还掉上次留下的视频临时件 \(String(format: "%.1f", Double(bytes) / 1_048_576)) MB")
                    }
                }
                let mirror = pv
                let eng = SwapContentView.engine
                eng.render = { img in mirror.img = img }
                eng.log = { line in
                    SwapJournal.line(line)
                    if line.hasPrefix("模型") {
                        DispatchQueue.main.async { mirror.modelText = line }
                    }
                }
                eng.onProgress = { s, d in
                    mirror.dur = d
                    if !mirror.dragging { mirror.pos = s }
                }
                eng.onPerson = { label in mirror.person = label }
                eng.onFinish = { txt, d in
                    mirror.on = false
                    mirror.dragging = false
                    mirror.dur = d
                    mirror.report = txt
                }
            }
            // cover 不收场就整屏卡在选择页，必须自己关
            .fullScreenCover(isPresented: Binding(get: { picking == "target" },
                                                  set: { if !$0 { picking = "" } })) {
                SwapPickerHost(kind: .image) { url, err in
                    let who = pickSlot
                    picking = ""
                    guard let u = url else {
                        result = "选目标图没成：\(err ?? "-")"
                        SwapJournal.line("选目标\(who + 1)图片没成：\(err ?? "-")")
                        return
                    }
                    // 当场读进内存再还掉 tmp 那份：一不留残料，二不让开跑时的清扫把正在用的输入吃掉
                    let img = UIImage(contentsOfFile: u.path)
                    if FileManager.default.fileExists(atPath: u.path) { try? FileManager.default.removeItem(at: u) }
                    guard let img = img else {
                        result = "这张目标图读不进来，重选"
                        return
                    }
                    ingestTarget(who, img: img, file: u.lastPathComponent)
                }
            }
            .fullScreenCover(isPresented: Binding(get: { picking == "replace" },
                                                  set: { if !$0 { picking = "" } })) {
                SwapPickerHost(kind: .image) { url, err in
                    let who = pickSlot
                    picking = ""
                    guard let u = url else {
                        result = "选替换脸没成：\(err ?? "-")"
                        SwapJournal.line("选目标\(who + 1) 的替换脸没成：\(err ?? "-")")
                        return
                    }
                    let img = UIImage(contentsOfFile: u.path)
                    if FileManager.default.fileExists(atPath: u.path) { try? FileManager.default.removeItem(at: u) }
                    guard let img = img else {
                        result = "这张替换脸读不进来，重选"
                        return
                    }
                    ingestReplacement(who, img: img)
                }
            }
            .fullScreenCover(isPresented: Binding(get: { picking == "video" },
                                                  set: { if !$0 { picking = "" } })) {
                SwapPickerHost(kind: .video) { url, err in
                    picking = ""
                    if let u = url {
                        // 从相册另挑一条＝不要链接那一条了。cancel() 里是同步关句柄的，
                        // 回到这儿已经不会再往那个文件写字节，下面 reclaim 才敢直接删它
                        if let s = stream, s.dst != u {
                            s.cancel()
                            stream = nil
                            linkNote = "改挑相册里那条：上一条链接的下载停了｜\(s.line())"
                        }
                        let reclaimed = reclaimOldPicks(keep: u)
                        videoURL = u
                        SwapJournal.line("选了视频 \(u.lastPathComponent)"
                            + (reclaimed > 0 ? "｜顺手还掉旧选片 \(String(format: "%.1f", Double(reclaimed) / 1_048_576)) MB" : ""))
                    } else {
                        SwapJournal.line("选视频没成：\(err ?? "-")")
                        result = "选视频没成：\(err ?? "-")"
                    }
                }
            }
        }
    }

    // MARK: - 目标表

    /// 预览／整片／算特征／量速任何一项跑着，这张表都不许改
    private var castLocked: Bool { running || pv.on || castBusy || benchBusy }

    @ViewBuilder
    private func slotCard(_ i: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Button(slots[i].targetEmb.isEmpty
                       ? "上传目标人脸\(i + 1)图片"
                       : "目标\(i + 1)：\(slots[i].targetFile)（点它换一张）") {
                    pickSlot = i
                    picking = "target"
                }
                .buttonStyle(.bordered)
                .disabled(castLocked)
                if slots[i].used {
                    Button("清空") { clearSlot(i) }
                        .buttonStyle(.borderless)
                        .disabled(castLocked)
                }
            }
            Text(slots[i].targetNote.isEmpty
                 ? "还没上传：选一张视频里那个人的正脸照（一个人一张）"
                 : slots[i].targetNote)
                .font(.caption2)

            if !slots[i].targetEmb.isEmpty {
                Text("替换脸：\(slots[i].sourceName.isEmpty ? "还没选（点下面）" : "「\(slots[i].sourceName)」")")
                    .font(.caption)
                if !idents.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(idents, id: \.id) { it in
                                Button((slots[i].sourceId == it.id ? "◉ " : "○ ") + it.name) {
                                    chooseReplacement(slot: i, ident: it)
                                }
                                .buttonStyle(.bordered)
                                .disabled(castLocked)
                            }
                        }
                    }
                }
                Button("或选一张源脸照片当替换脸") {
                    pickSlot = i
                    picking = "replace"
                }
                .buttonStyle(.bordered)
                .disabled(castLocked)
                if !slots[i].sourceNote.isEmpty {
                    Text(slots[i].sourceNote).font(.caption2)
                }
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(white: 0.12))
        .cornerRadius(8)
    }

    /// 特征表的一行：目标特征多少维／模长，替换的是谁、多少维／模长
    private func featureRow(_ i: Int) -> String {
        let s = slots[i]
        var parts = ["目标\(i + 1)"]
        if s.targetEmb.isEmpty {
            parts.append("目标特征：还没有（没认到脸）")
        } else {
            parts.append("目标特征 \(s.targetEmb.count) 维·模长 "
                + String(format: "%.2f", FsxEngine.norm(s.targetEmb))
                + "（脸短边 \(String(format: "%.0f", s.targetSide)) px）")
        }
        if s.sourceEmb.isEmpty {
            parts.append("替换：没选")
        } else {
            parts.append("替换「\(s.sourceName)」\(s.sourceEmb.count) 维·模长 "
                + String(format: "%.2f", FsxEngine.norm(s.sourceEmb)))
        }
        return parts.joined(separator: "｜")
    }

    /// 界面这张表 → 引擎要的那份。空位跳过；有目标没替换、或只有替换没目标都要说清楚。
    private var castPlan: (members: [SwapCastMember], problem: String) {
        var out: [SwapCastMember] = []
        for (i, s) in slots.enumerated() {
            if !s.used { continue }
            if s.targetEmb.isEmpty {
                return ([], "目标\(i + 1) 还没认到人脸：重新上传那张目标图片")
            }
            if s.sourceEmb.isEmpty {
                return ([], "目标\(i + 1) 还没选替换脸：点一个已存的人，或选一张源脸照片")
            }
            out.append(SwapCastMember(targetEmb: s.targetEmb, targetLabel: "目标\(i + 1)",
                                      sourceEmb: s.sourceEmb, sourceLabel: s.sourceName))
        }
        if out.isEmpty {
            return ([], "目标表是空的：先上传目标人脸1图片，认到脸以后选替换脸")
        }
        return (out, "")
    }

    private var castReady: Bool { castPlan.problem.isEmpty }

    private func castLabel(_ members: [SwapCastMember]) -> String {
        members.enumerated().map { "\($0.element.targetLabel)→「\($0.element.sourceLabel)」" }.joined(separator: "、")
    }

    private func ingestTarget(_ i: Int, img: UIImage, file: String) {
        guard !castLocked else { return }
        slots[i].targetImg = img
        slots[i].targetFile = file
        slots[i].targetEmb = []
        slots[i].targetSide = 0
        slots[i].targetNote = "正在检测目标人脸……"
        castBusy = true
        castText = "目标\(i + 1) 正在算特征（第一次要先装两张网）"
        SwapJournal.line("上传目标\(i + 1) \(file)｜开始检测")
        let slotIndex = i
        SwapCast.embed(image: img, tag: "目标\(i + 1)",
                       onLine: { line in SwapJournal.line(line) }) { emb, why in
            castBusy = false
            if let e = emb {
                slots[slotIndex].targetEmb = e.emb
                slots[slotIndex].targetSide = e.shortSide
                slots[slotIndex].targetNote = "已检测到目标人脸（\(e.note)）"
                castText = "目标\(slotIndex + 1) 已认到脸"
                SwapJournal.line("目标\(slotIndex + 1) 已认到脸｜\(e.note)")
            } else {
                slots[slotIndex].targetNote = "没认到可用的人脸：\(why)"
                castText = "目标\(slotIndex + 1) 没认到脸，换一张正脸照"
                SwapJournal.line("目标\(slotIndex + 1) 失败：\(why)")
            }
        }
    }

    private func ingestReplacement(_ i: Int, img: UIImage) {
        guard !castLocked else { return }
        castBusy = true
        castText = "目标\(i + 1) 的替换脸正在算特征"
        SwapJournal.line("目标\(i + 1) 选了一张源脸照片当替换脸")
        let slotIndex = i
        SwapCast.embed(image: img, tag: "目标\(i + 1) 的替换脸",
                       onLine: { line in SwapJournal.line(line) }) { emb, why in
            castBusy = false
            guard let e = emb else {
                slots[slotIndex].sourceNote = "这张替换脸没算成：\(why)"
                castText = "目标\(slotIndex + 1) 的替换脸没算成"
                return
            }
            let sv = SwapCast.saveSource(emb: e.emb) { line in SwapJournal.line(line) }
            slots[slotIndex].sourceId = sv.id
            slots[slotIndex].sourceName = sv.name
            slots[slotIndex].sourceEmb = e.emb
            slots[slotIndex].sourceNote = "替换脸＝刚选的照片「\(sv.name)」（已存进「已存的人」）"
            idents = SwapIdents.list()
            castText = "目标\(slotIndex + 1) 的替换脸已就位"
            SwapJournal.line("目标\(slotIndex + 1) 的替换脸已就位：「\(sv.name)」")
        }
    }

    private func chooseReplacement(slot i: Int, ident: SwapIdents.Item) {
        guard !castLocked else { return }
        guard let one = SwapIdents.load(id: ident.id) else {
            slots[i].sourceNote = "「\(ident.name)」的存档读不出来"
            return
        }
        let n = FsxEngine.norm(one.emb)
        guard one.emb.count == FsxNets.embDim, n > 0.5 else {
            slots[i].sourceNote = "「\(one.name)」这份身份证用不了（\(one.emb.count) 维／模长 "
                + String(format: "%.3f", n) + "）"
            return
        }
        slots[i].sourceId = ident.id
        slots[i].sourceName = one.name
        slots[i].sourceEmb = one.emb
        slots[i].sourceNote = "替换脸＝已存「\(one.name)」"
        castText = "目标\(i + 1) 的替换脸＝「\(one.name)」"
        SwapJournal.line("目标\(i + 1) 替换脸＝已存「\(one.name)」｜模长 \(String(format: "%.2f", n))")
    }

    private func clearSlot(_ i: Int) {
        guard !castLocked else { return }
        slots[i] = SwapCastSlot()
        castText = "清空了目标\(i + 1)"
        SwapJournal.line("清空目标\(i + 1)")
    }

    /// 只认自己那批前缀：选片副本一条比一条大，预览又不走出片那条的清扫，
    /// 不在这里还就一直在 tmp 里堆着。半成品（swap_时间戳.mp4）仍归出片那一趟自己清。
    private func reclaimOldPicks(keep: URL) -> Int {
        let fm = FileManager.default
        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        var bytes = 0
        for one in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey], options: [])) ?? [] {
            guard one.lastPathComponent.hasPrefix("swap_video_") else { continue }
            guard one.lastPathComponent != keep.lastPathComponent else { continue }
            let sz = (try? one.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            if (try? fm.removeItem(at: one)) != nil { bytes += sz }
        }
        return bytes
    }

    private func startSwap() {
        let plan = castPlan
        guard plan.problem.isEmpty else {
            result = plan.problem
            return
        }
        guard let v = videoURL else {
            result = "②还没选要换脸的视频"
            return
        }
        // 上一趟跑完已经把那份拷贝还掉了，按钮下面留着的 URL 指向一个没了的文件：
        // 直接再点开始只会在几秒后报「源 没有视频轨」（上机实测三次，全是他重按那一下）
        if !FileManager.default.fileExists(atPath: v.path) {
            videoURL = nil
            result = "②那份视频副本上一趟已经还掉了，重新点②选一条"
            SwapJournal.line("开始被挡：\(v.lastPathComponent) 这份副本不在了，要重新选")
            return
        }
        if let s = streamFor(v), s.growing {
            // 预览能边下边看是因为它只往前读；出片这一趟要从头读到尾、还要倒回去做预检那一遍，
            // 文件在半路会长出新的尾巴，reader 撞过一次 EOF 就认定到顶了。所以这一版出片要等下完。
            result = "这条链接还在下（\(s.line())）：出片要等它下完再点开始换脸，预览不用等"
            SwapJournal.line("开始整片被挡：链接没下完 \(s.line())")
            return
        }
        if let s = streamFor(v), !s.note.isEmpty {
            // 断在半路的链接：这份临时件只有一段，硬出只会出一条短片，看着像「换脸把片子换短了」
            result = "这条链接没收尾：\(s.note)（\(s.line())）——重新贴一次再出片"
            SwapJournal.line("开始整片被挡：\(result)")
            return
        }
        running = true
        result = ""
        outURL = nil
        SwapUtil.keepScreenAwake(true)
        let units = Self.units[unitIdx].1
        let longEdge = Self.longs[longIdx]
        let members = plan.members
        if SwapContentView.engine.isActive {
            SwapJournal.line("开始整片换脸：预览还开着，先叫停它并把两张网交出来（两条同跑＝两份足迹＋互相抢算力）")
        }
        SwapJournal.line("开始整片换脸 units=\(Self.units[unitIdx].0) 长边=\(longEdge) 目标表="
            + castLabel(members) + " 片=\(v.lastPathComponent)")
        var args = SwapClip.Args()
        args.units = units
        args.longEdge = longEdge
        Task.detached {
            // 预览还开着就先叫停，并等它把两张网＋两块整幅缓冲交出来再装自己这一份
            SwapContentView.engine.stop()
            var waited = 0.0
            while SwapContentView.engine.isActive && waited < 5.0 {
                Thread.sleep(forTimeInterval: 0.2)
                waited += 0.2
            }
            if waited > 0 {
                SwapJournal.line(String(format: "预览交还网络用了 %.1f s", waited))
            }
            // 注册那两张网也交回去：出片自己还要装一份，两份同时在手＝几百 MB 白吃
            SwapCast.release()
            let r = SwapClip.run(members: members, video: v, args: args) { line in
                SwapJournal.line(line)
                // 模型下载的进度往界面上递一句：0.33 起模型不在包里，第一次跑要先下几百 MB，
                // 不递的话界面上只有「换脸跑着…」，看着像卡死
                if line.hasPrefix("模型") {
                    DispatchQueue.main.async { pv.modelText = line }
                }
                // 同一句道理用在整片跑动中：0.37 上机就被当成过死机——一趟几分钟，界面上从头到尾只有
                // 「换脸跑着…」这一句。流水里本来就有按帧号报进度的那几行，原样递一行上来，版式不动。
                let head = line.trimmingCharacters(in: .whitespaces)
                if head.hasPrefix("换到第") || head.hasPrefix("预检到第") || head.hasPrefix("先跑预检")
                    || head.contains("现场编译") || head.contains(" 装包 ") {
                    DispatchQueue.main.async { result = head }
                }
            }
            // 视频那份拷贝是输入，跑完就该还掉：手机存储不许留残料（选片那份选定时就还了）
            if !FileManager.default.fileExists(atPath: v.path) {
                SwapJournal.line("视频副本早没了 \(v.lastPathComponent)")
            } else if (try? FileManager.default.removeItem(at: v)) == nil {
                SwapJournal.line("视频副本没删掉 \(v.lastPathComponent)")
            }
            DispatchQueue.main.async {
                outURL = r.out
                // 整份账只进「发到电脑」的正文；界面上成了一句、没成把 fail 那一句（账的最后一行）递上来
                result = r.out != nil ? "换脸跑完，成片在沙盒"
                    : (r.note.split(separator: "\n").last.map(String.init) ?? "换脸没成")
                running = false
                videoURL = nil
                SwapUtil.keepScreenAwake(false)
                facts = SwapFacts.lines()
                idents = SwapIdents.list()
            }
        }
    }

    /// 一按量四档算力：整张换脸网在每一档上各装各跑 5 格。跑的时候不许同时开换脸／预览
    /// （两份 726 MB 的换脸网同时在手里会被系统当场杀掉），所以先把预览叫停。
    private func startBench() {
        benchBusy = true
        benchText = "量速 第一档正在装两张网（用回上回编好的那一份，不重编）"
        SwapJournal.line("开始量四档算力（每档 5 格）")
        SwapUtil.keepScreenAwake(true)
        Task.detached {
            SwapContentView.engine.stop()
            var waited = 0.0
            while SwapContentView.engine.isActive && waited < 5.0 {
                Thread.sleep(forTimeInterval: 0.2)
                waited += 0.2
            }
            SwapCast.release()
            FsxBench.run { line in
                SwapJournal.line(line)
                let head = line.trimmingCharacters(in: .whitespaces)
                if head.hasPrefix("量速") {
                    DispatchQueue.main.async { benchText = head }
                }
            }
            DispatchQueue.main.async {
                benchBusy = false
                SwapUtil.keepScreenAwake(false)
                facts = SwapFacts.lines()
            }
        }
    }

    // MARK: - 已存的人

    private func startRename(_ it: SwapIdents.Item) {
        renameId = it.id
        renameText = it.name
        renaming = true
    }

    private func commitRename() {
        renaming = false
        guard !renameId.isEmpty else { return }
        let want = renameText
        identNote = SwapIdents.rename(id: renameId, to: want)
        SwapJournal.line("改名：\(identNote)")
        for i in slots.indices where slots[i].sourceId == renameId {
            slots[i].sourceName = want
            slots[i].sourceNote = "替换脸＝已存「\(want)」"
        }
        renameId = ""
        idents = SwapIdents.list()
    }

    private func startDelete(_ it: SwapIdents.Item) {
        delId = it.id
        delName = it.name
        deleting = true
    }

    private func commitDelete() {
        deleting = false
        guard !delId.isEmpty else { return }
        let gone = delId
        identNote = SwapIdents.remove(id: gone)
        SwapJournal.line("删已存的人：\(identNote)")
        for i in slots.indices where slots[i].sourceId == gone {
            slots[i].sourceId = ""
            slots[i].sourceName = ""
            slots[i].sourceEmb = []
            slots[i].sourceNote = "原来选的替换脸被删了，重新选一个"
        }
        delId = ""
        idents = SwapIdents.list()
    }

    // MARK: - 预览

    /// 「开始预览」点不下去时，原因就写在按钮旁边
    private var previewBlock: String {
        if castBusy { return "目标表正在算特征，等这一步收尾" }
        if benchBusy { return "量速跑着：先等它收尾" }
        if running { return "整片换脸正跑着：这一版预览不和它抢 CPU，先等它收尾" }
        if videoURL == nil { return "还没点②选要预览的视频（预览吃的就是②那一条）" }
        if !FileManager.default.fileExists(atPath: videoURL?.path ?? "") {
            return "②那份副本上一趟已经还掉了，重新点②选一条"
        }
        let plan = castPlan
        if !plan.problem.isEmpty { return plan.problem }
        return ""
    }

    // MARK: - 贴链接（边下边看）

    /// ②的第二条来路：起一条流把链接的字节一段段写进沙盒临时件，然后把 ②那一条指过去。
    /// 之后全走原路——预览吃的还是「一个本地文件」，只是它还在长；那点特殊处理在 SwapPreview
    /// （等轨道读得出来、读到空帧不等于片尾、拖滑杆夹到已下到的那一秒）。
    /// 目标表齐了就顺手开预览；缺表就只挂上这一条，等补完再点开始预览。
    private func useLink() {
        let raw = linkText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let u = URL(string: raw), u.scheme == "http" || u.scheme == "https" else {
            linkNote = "这不像一条链接：得是 http(s):// 开头的视频直链（分享页那种点进去是网页的不算）"
            return
        }
        if let s = stream, s.growing { s.cancel() }
        let name = "swap_video_link_\(Int(Date().timeIntervalSince1970 * 1000)).mp4"
        let dst = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true).appendingPathComponent(name)
        let st = SwapStore.Streamer(to: dst)
        let why = st.start(u)
        guard why.isEmpty else { linkNote = why; return }
        stream = st
        videoURL = dst
        let bytes = reclaimOldPicks(keep: dst)
        linkNote = "开下了 \(u.host ?? "?")｜\(st.line())｜还掉旧副本 \(bytes / 1_048_576) MB"
        SwapJournal.line("贴链接边下边读 host=\(u.host ?? "?") → \(name)｜\(linkNote)")
        if previewBlock.isEmpty {
            togglePreview()
        } else {
            linkNote += "｜预览没自动开：\(previewBlock)"
        }
    }

    private func stopLink() {
        guard let s = stream else { return }
        s.cancel()
        linkNote = "这条链接停了｜\(s.line())｜临时件留在 \(s.dst.lastPathComponent)（要清掉点「删这条临时片」）"
        SwapJournal.line("停链接：\(linkNote)")
    }

    /// 把贴链接落的那份临时片删干净。预览或出片正开着它时不删：reader 还在那上面读，
    /// 删了下一格只会被认成「片尾」，看着像换脸把片子跑短了
    private func dropLinkTmp() {
        guard let s = stream else { return }
        if pv.on || running {
            linkNote = "预览或出片还跑着这一条：先停下来再删临时片"
            return
        }
        s.cancel()
        let name = s.dst.lastPathComponent
        if !FileManager.default.fileExists(atPath: s.dst.path) {
            // 出片跑完那一趟已经把这份输入还掉了（跑完就删），这儿只剩界面上还挂着这条流
            if videoURL == s.dst { videoURL = nil }
            stream = nil
            linkNote = "临时片早没了：\(name)（出片跑完那一步已经还掉）"
            SwapJournal.line("删链接临时片：\(linkNote)")
            return
        }
        let mb = Double((try? s.dst.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) / 1_048_576
        var why = ""
        do { try FileManager.default.removeItem(at: s.dst) } catch { why = String(describing: error) }
        if videoURL == s.dst { videoURL = nil }
        stream = nil
        linkNote = why.isEmpty ? "临时片删了 \(name)（还回 \(String(format: "%.1f", mb)) MB）"
                               : "临时片没删掉 \(name)：\(why)"
        SwapJournal.line("删链接临时片：\(linkNote)")
    }

    /// 只有当前挂着的那条流正好在下这一条片子，才把「它还在长」这件事递进引擎
    private func streamFor(_ v: URL) -> SwapStore.Streamer? {
        guard let s = stream, s.dst == v else { return nil }
        return s
    }

    private func togglePreview() {
        let eng = SwapContentView.engine
        if pv.on {
            SwapJournal.line("预览 点了停预览")
            eng.stop()
            pv.status = "停预览点了：这一格收尾就停"
            return
        }
        guard !running, !castBusy else { return }
        guard let v = videoURL else { return }
        let plan = castPlan
        guard plan.problem.isEmpty, !plan.members.isEmpty else {
            pv.status = plan.problem
            return
        }
        guard FileManager.default.fileExists(atPath: v.path) else {
            videoURL = nil
            pv.status = "②那份副本上一趟已经还掉了，重新点②选一条"
            SwapJournal.line("预览 开始被挡：\(v.lastPathComponent) 这份副本不在了，要重新选")
            return
        }
        var c = SwapPreview.Cfg()
        c.units = Self.units[unitIdx].1
        c.unitsTxt = Self.units[unitIdx].0
        SwapCast.release()
        let reject = eng.start(video: v, members: plan.members, cfg: c, stream: streamFor(v))
        if !reject.isEmpty {
            pv.status = reject
            SwapJournal.line("预览 开始被挡：\(reject)")
            return
        }
        pv.on = true
        pv.img = nil
        pv.report = ""
        pv.pos = 0
        pv.dur = 0
        pv.person = ""
        pv.status = "预览开跑：先把两张网装好，第一格还要等它检测到位"
        SwapJournal.line("开始预览 units=\(c.unitsTxt) 目标表=\(castLabel(plan.members)) 片=\(v.lastPathComponent)")
    }

    private func seekPreview(_ sec: Double) {
        guard pv.on else { return }
        SwapJournal.line(String(format: "预览 拖到 %.2f s（重开 reader 跳过去，预览不缓存画面）", sec))
        SwapContentView.engine.seek(sec)
    }

    /// 下模型：两张网（带一份口径标记 chain.txt）合成一个 models.bin 挂在 release 上，下完 sha256 对得上才解包。
    /// 下到 Documents/swap_models —— 程序随便换，这一份原封不动。
    private func downloadModels() {
        let checking = SwapStore.haveAll()
        modelBusy = true
        pv.modelText = checking ? "核对模型版本（只比版本，不重下）…" : "下模型跑着…"
        SwapJournal.line(checking ? "开始核对模型版本" : "开始下模型")
        Task.detached {
            SwapCast.release()
            let g = SwapStore.ensure(force: true) { line in
                SwapJournal.line(line)
                DispatchQueue.main.async { pv.modelText = line }
            }
            SwapJournal.line((checking ? "核对模型 " : "下模型 ") + g.note)
            DispatchQueue.main.async {
                pv.modelText = g.note
                modelBusy = false
                facts = SwapFacts.lines()
            }
        }
    }

    private func sendReport() {
        sending = true
        sendStatus = "发着…"
        let facts = SwapFacts.lines().joined(separator: "\n")
        let clip = result.isEmpty ? "（整片换脸还没跑过——先点「开始整片换脸」）" : result
        let prev = pv.report.isEmpty ? "（预览还没跑过——先点「开始预览」）" : pv.report
        let text = "—— 环境 ——\n" + facts
            + "\n\n—— 整片换脸 ——\n" + clip
            + "\n\n—— 预览 ——\n" + prev
            + "\n\n—— 流水 ——\n" + SwapJournal.tail(200)
            + "\n\n—— 每趟判决（不滚动，一条片子冲不掉）——\n" + SwapJournal.runs(160)
        Task.detached {
            let r = SwapUploader.send(text)
            SwapJournal.line("发到电脑：\(r)")
            DispatchQueue.main.async {
                sendStatus = r
                sending = false
            }
        }
    }
}

/// 全屏横屏那一档：看的还是引擎往 SwapPreviewMirror 上递的那一格画面（两处同一份，不另开一趟预览），
/// 摆法：VR 那一样把整幅左右眼等比撑到上下到底（多出来的宽度往屏幕左右外面去），普通播放那一样单眼整幅看全（fit，不裁），
/// 点一下才出控制条，4 秒没动静自己收回去（预览停着不收），
/// 条里 停／开＋进度＋「VR 左右眼／普通播放」那颗开关＋「缩放／一起移／间距／鱼眼」四条滑杆（后三条只在 VR 下露），
/// 五个数各存各的键、下次进来照用。
/// 左右眼是引擎那一趟在递图前展好的（见 SwapPreview.publish／SwapSbs），这一页只管摆和调；
/// 开关按下去只是把那份配置换成 nil，下一格就换样子——不停预览、不重开 reader。
/// 声音不在这里——在引擎那一趟里，跟着它自己那把「素材 1 s ≈ 墙钟 1 s」的钟走。
struct SwapPreviewFull: View {
    @ObservedObject var pv: SwapPreviewMirror
    /// 开跑前那一句被挡的理由（从外面递进来：这一版预览的闸门还是 SwapContentView 那一套）
    var block: String
    var onToggle: () -> Void
    var onSeek: (Double) -> Void
    var onClose: () -> Void

    // 三条要重采样画面才落地的滑杆各自一条键（量纲与 VR3D 那三条一样）：镜片间距与弯度是硬件定的，一次对好就一直用
    @AppStorage(SwapSbs.shiftKey) private var shiftPct = 0.0
    @AppStorage(SwapSbs.gapKey) private var gapPct = 0.0
    @AppStorage(SwapSbs.fishKey) private var fishPct = SwapSbs.fishDefault
    /// 等比缩放这一条只挪显示倍率，不叫引擎重算，所以直接绑到存着的数上：拖着就跟着变
    @AppStorage(SwapSbs.zoomKey) private var zoom = SwapSbs.zoomDefault
    /// 全屏这一档到底塞不塞眼镜：true＝VR 左右眼（引擎把每格展成两倍宽），false＝普通播放（单眼、整幅看全）
    @AppStorage(SwapSbs.vrKey) private var vr = true
    /// 手拖着过程中的显示值：松手才落到上面三条键并送进引擎——每改一个数每一格都要重采一遍
    @State private var dShift = 0.0
    @State private var dGap = 0.0
    @State private var dFish = SwapSbs.fishDefault
    @State private var shown = false
    /// 收起控制栏那一次预约的号：每次碰控件就换一个号，旧预约一看号不对就不作数
    @State private var hideSeq = 0

    var body: some View {
        ZStack(alignment: .bottom) {
            ZStack {
                Color.black
                if let im = pv.img {
                    // VR 那一档默认等比撑到上下到底（不保比例地拉满会留一大圈形变，这里换成 fill＋裁）：
                    // 整幅左右眼按同一倍率撑到屏高，多出来的宽度往屏幕左右外面去——中缝在屏心，
                    // 所以两只眼各被裁掉外侧那一条，「一起移」可以把想看的那一条再挪进来。
                    // 普通播放反过来：单眼那一幅整幅看全（fit，宁可留黑边也不裁人头）。
                    // 缩放只动这一层的显示倍率（不动引擎那一趟的重采样），所以拖着就跟着变，不用松手。
                    GeometryReader { geo in
                        Image(uiImage: im)
                            .resizable()
                            .aspectRatio(contentMode: vr ? .fill : .fit)
                            .frame(width: geo.size.width, height: geo.size.height)
                            .scaleEffect(CGFloat(zoom))
                            .clipped()
                    }
                    .ignoresSafeArea()
                } else {
                    Text(block.isEmpty ? (pv.on ? "开跑了，第一格要等两张网装好" : "（还没开）") : block)
                        .font(.footnote).foregroundColor(.gray)
                        .multilineTextAlignment(.center).padding()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .onTapGesture { tap() }

            if shown { bar }

            // 常驻这一颗：VR3D 那页右上角也留着一个「停止」，别让人困在只 picture 的那一屏里
            Button("退出全屏") { onClose() }
                .buttonStyle(.bordered)
                .padding(10)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        }
        .background(Color.black)
        .preferredColorScheme(.dark)
        .statusBarHidden(true)
        .onAppear {
            // cover 挂上之后再叫一次方向：外面那一次是在它还没上屏时发的，系统那会儿还按竖屏的口径给拒了
            SwapRotate.apply(true)
            dShift = shiftPct
            dGap = gapPct
            dFish = fishPct
            push(nil)
            shown = true
            armHide()
        }
        .onDisappear { SwapContentView.engine.setStereo(nil) }   // 出了这一档就还回单眼，小窗预览不该被展宽
    }

    private var bar: some View {
        VStack(spacing: 6) {
            HStack(spacing: 10) {
                Button(pv.on ? "停" : "开始预览") { onToggle(); armHide() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!pv.on && !block.isEmpty)
                Slider(value: $pv.pos, in: 0 ... max(0.1, pv.dur), onEditingChanged: { began in
                    pv.dragging = began
                    if !began { onSeek(pv.pos); armHide() }
                })
                .disabled(!pv.on)
                Text(fmt(pv.pos) + "／" + fmt(pv.dur))
                    .font(.caption2).monospacedDigit()
            }
            HStack(spacing: 8) {
                // 这一颗是「塞眼镜还是手持看」的总开关：切完引擎下一格就换（每格读一次 sbs），不用重开预览
                Button(vr ? "VR 左右眼" : "普通播放") { flip() }
                    .buttonStyle(.borderedProminent)
                Slider(value: $zoom, in: SwapSbs.zoomMin ... SwapSbs.zoomMax) { editing in
                    if !editing { SwapJournal.line("实时 缩放 \(tZoom(zoom))") }
                    armHide()
                }
                .tint(.blue)
                Text(tZoom(zoom)).font(.caption).monospacedDigit().frame(width: 104, alignment: .leading)
            }
            // 下面三条只管左右眼怎么摆，普通播放这一档它们一个像素都不改 ⇒ 关掉就整条收起
            if vr {
                HStack(spacing: 8) {
                    Slider(value: $dShift, in: -SwapSbs.shiftRange ... SwapSbs.shiftRange) { editing in
                        if !editing {
                            shiftPct = dShift
                            push("实时 一起移 \(String(format: "%+.1f%%", dShift * 100))")
                        }
                    }
                    .tint(.orange)
                    Text(tShift(dShift)).font(.caption).monospacedDigit().frame(width: 104, alignment: .leading)
                }
                HStack(spacing: 8) {
                    Slider(value: $dGap, in: -SwapSbs.gapRange ... SwapSbs.gapRange) { editing in
                        if !editing {
                            gapPct = dGap
                            push("实时 间距 \(String(format: "%+.1f%%", dGap * 100))")
                        }
                    }
                    .tint(.purple)
                    Text(tGap(dGap)).font(.caption).monospacedDigit().frame(width: 104, alignment: .leading)
                }
                HStack(spacing: 8) {
                    Slider(value: $dFish, in: 0 ... SwapSbs.fishMax) { editing in
                        if !editing {
                            fishPct = dFish
                            push("实时 鱼眼 \(String(format: "%.0f%%", dFish * 100))")
                        }
                    }
                    .tint(.teal)
                    Text(tFish(dFish)).font(.caption).monospacedDigit().frame(width: 104, alignment: .leading)
                }
            }
            if !pv.person.isEmpty {
                Text("这一趟目标表：\(pv.person)").font(.caption2).foregroundColor(.gray)
            }
            Text(vr
                 ? "第一条拖进度｜那颗「VR 左右眼」切到普通播放＝单眼整幅看全（不裁），下面三条跟着收起｜第二条「缩放」＝整幅左右眼等比推远拉近（100%＝刚好撑到上下到底，多出来的宽度在屏幕左右外面；往小＝连上下黑边一起露出来、两只眼外侧看全；往大＝只看中间那块。这一条拖着就跟着变）｜第三条「一起移」＝两张图同方向挪，对准两只镜片中心｜第四条「间距」＝把两张图互相推远或拉近，图本身大小不变（＋ 拉开、中缝出黑边；− 靠近、外侧各裁一条）｜第五条「鱼眼」＝把每只眼那半幅按镜片的桶形弯一遍：画面外圈挤向中心，直边的中段就往外弓，黑只落在画框外，源图一个像素都不裁（拉到 0＝不弯＝手持直看；顶格黑边最厚）｜后四条松手才落地，这些都存下来下次照用"
                 : "第一条拖进度｜那颗「普通播放」切回 VR 左右眼＝画面展成两倍宽塞眼镜｜「缩放」＝单眼画面等比推远拉近（100%＝撑到屏高；往小＝连黑边一起露出来看全；往大＝只看中间那块。这一条拖着就跟着变）｜这些都存下来下次照用")
                .font(.system(size: 10)).foregroundColor(.white.opacity(0.6))
        }
        .padding(10)
        .frame(maxWidth: .infinity)
        .background(Color.black.opacity(0.75))
    }

    private func tap() {
        withAnimation(.easeOut(duration: 0.15)) { shown.toggle() }
        if shown { armHide() }
    }

    /// 控件出来 4 秒没动静就自己收回去；预览停着不收——那正是停下来慢慢调的时候
    private func armHide() {
        hideSeq += 1
        let mine = hideSeq
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
            guard hideSeq == mine, shown, pv.on else { return }
            withAnimation(.easeOut(duration: 0.2)) { shown = false }
        }
    }

    /// 三个数送进引擎那一趟（引擎每格读一次），顺带把这一句记进流水。
    /// 普通播放那一档递 nil＝引擎不展左右眼，直接把单眼那一格交出去（见 SwapPreview.publish）
    private func push(_ log: String?) {
        SwapContentView.engine.setStereo(vr ? SwapSbs.Cfg(shiftPct: shiftPct, gapPct: gapPct, fishPct: fishPct) : nil)
        guard let log = log else { return }
        let tail = vr ? "左右眼 间距 \(String(format: "%+.1f%%", gapPct * 100))｜\(tFish(fishPct))" : "普通播放 单眼整幅（不展宽、不裁）"
        SwapJournal.line("\(log)｜\(tail)")
    }

    /// VR／普通之间切一把。引擎那一格读一次 sbs，所以切完下一格就是另一个样子，不用停预览重来
    private func flip() {
        vr.toggle()
        push(vr ? "实时 切到 VR 左右眼" : "实时 切到普通播放")
        armHide()
    }

    /// 到底那一格要说人话：它不是「弯得小一点」，是完全不弯
    private func tFish(_ v: Double) -> String { "鱼眼 " + (v < 0.005 ? "不弯" : String(format: "%.0f%%", v * 100)) }
    private func tZoom(_ v: Double) -> String { "缩放 " + String(format: "%.0f%%", v * 100) }
    private func tShift(_ v: Double) -> String { "一起移 " + String(format: "%+.1f%%", v * 100) }
    private func tGap(_ v: Double) -> String { "间距 " + String(format: "%+.1f%%", v * 100) }
    private func fmt(_ t: Double) -> String {
        let s = Int(max(0, t).rounded(.down))
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

enum SwapPickKind { case image, video }

/// PHPicker 只给 itemProvider，文件在系统自己的临时目录里、回调一返回就被收走，
/// 所以先按自己的前缀拷进容器 tmp（跑完由上面那段还掉）。
struct SwapPickerHost: UIViewControllerRepresentable {
    let kind: SwapPickKind
    let onDone: (URL?, String?) -> Void

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration()
        config.selectionLimit = 1
        config.filter = kind == .video ? .videos : .images
        let p = PHPickerViewController(configuration: config)
        p.delegate = context.coordinator
        return p
    }

    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(kind, onDone) }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let kind: SwapPickKind
        let onDone: (URL?, String?) -> Void

        init(_ kind: SwapPickKind, _ onDone: @escaping (URL?, String?) -> Void) {
            self.kind = kind
            self.onDone = onDone
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            let cb = onDone
            guard let provider = results.first?.itemProvider else {
                Task { @MainActor in cb(nil, "没选到文件") }
                return
            }
            let typeID = kind == .video ? "public.movie" : "public.image"
            let prefix = kind == .video ? "swap_video_" : "swap_face_"
            provider.loadFileRepresentation(forTypeIdentifier: typeID) { file, error in
                guard let file = file else {
                    let m = "loadFileRepresentation 返回空: \(error?.localizedDescription ?? "-")"
                    Task { @MainActor in cb(nil, m) }
                    return
                }
                let dst = FileManager.default.temporaryDirectory
                    .appendingPathComponent(prefix + String(UUID().uuidString.prefix(8)))
                    .appendingPathExtension(file.pathExtension)
                do {
                    if FileManager.default.fileExists(atPath: dst.path) {
                        try FileManager.default.removeItem(at: dst)
                    }
                    try FileManager.default.copyItem(at: file, to: dst)
                    Task { @MainActor in cb(dst, nil) }
                } catch {
                    Task { @MainActor in cb(nil, "拷贝到临时目录失败: \(error)") }
                }
            }
        }
    }
}
