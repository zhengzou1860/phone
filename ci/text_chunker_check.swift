import Foundation

// 长文本切片的离线自检：CI 里和 app/SourcesVoice/TextChunker.swift 一起编出可执行文件跑。
// 判据：预算对得上、每块不超预算、内容不丢、无标点长段能硬切、上下文重叠在 80~150 字。

var bad = 0
func expect(_ ok: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
    if ok {
        print("PASS \(name)")
    } else {
        bad += 1
        print("FAIL \(name) \(detail())")
    }
}

// 1) 预算表
let b2048 = TextChunker.budget(nCtx: 2048)
let b4096 = TextChunker.budget(nCtx: 4096)
let b8192 = TextChunker.budget(nCtx: 8192)
expect(b2048.rewrite == 600 && b2048.read == 1200, "budget-2048", "rewrite=\(b2048.rewrite) read=\(b2048.read)")
expect(b4096.rewrite == 1500 && b4096.read == 2800, "budget-4096", "rewrite=\(b4096.rewrite) read=\(b4096.read)")
expect(b8192.rewrite == 3200 && b8192.read == 5600, "budget-8192", "rewrite=\(b8192.rewrite) read=\(b8192.read)")

// 2) 空文本
expect(TextChunker.split("", budget: 600).isEmpty, "empty")
expect(TextChunker.split("  \n\n \n", budget: 600).isEmpty, "blank-only")
expect(TextChunker.pieces("", budget: 600).isEmpty, "empty-pieces")

// 3) 短文本不切
let short = "短文本一段。"
let sc = TextChunker.split(short, budget: 600)
expect(sc.count == 1 && sc[0] == short, "short-unchanged", "\(sc)")

// 4) 段落合并：10 段 × 200 字，预算 1200 ⇒ 应尽量合并且每块 ≤1200
var paras: [String] = []
for i in 0..<10 {
    let marker = String(format: "段%02d", i)
    paras.append(marker + String(repeating: "字", count: 198))
}
let paraText = paras.joined(separator: "\n\n")
let pc = TextChunker.split(paraText, budget: 1200)
let pcMax = pc.map { $0.count }.max() ?? 0
expect(pc.count >= 2 && pc.count <= 4, "paragraph-merge-count", "count=\(pc.count)")
expect(pcMax <= 1200, "paragraph-merge-max", "max=\(pcMax)")
let pcJoin = pc.joined()
let missingPara = (0..<10).map { String(format: "段%02d", $0) }.filter { !pcJoin.contains($0) }
expect(missingPara.isEmpty, "paragraph-content", "missing=\(missingPara)")

// 5) 句末标点切分：一行 30 句 × 30 字，预算 200 ⇒ 每块 ≤200 且都以句号收尾
var sentLine = ""
for i in 0..<30 {
    sentLine += String(format: "句%02d", i) + String(repeating: "文", count: 26) + "。"
}
let sentChunks = TextChunker.split(sentLine, budget: 200)
let sentMax = sentChunks.map { $0.count }.max() ?? 0
let sentBadEnd = sentChunks.filter { !$0.hasSuffix("。") }.count
expect(sentChunks.count >= 5, "sentence-count", "count=\(sentChunks.count)")
expect(sentMax <= 200, "sentence-max", "max=\(sentMax)")
expect(sentBadEnd == 0, "sentence-boundary", "badEnd=\(sentBadEnd)")

// 6) 无标点超长段硬切：5000 字，预算 600 ⇒ ceil(5000/600)=9 块，拼回原文
let hard = String(repeating: "啊", count: 5000)
let hardChunks = TextChunker.split(hard, budget: 600)
let hardMax = hardChunks.map { $0.count }.max() ?? 0
expect(hardChunks.count == 9, "hardcut-count", "count=\(hardChunks.count)")
expect(hardMax <= 600, "hardcut-max", "max=\(hardMax)")
expect(hardChunks.joined() == hard, "hardcut-lossless")

// 7) 重叠上下文：默认 100 字，等于上一块结尾；越界值夹到 80~150
let longPara = (0..<20).map { String(format: "第%02d段", $0) + String(repeating: "文", count: 48) + "。" }.joined(separator: "\n\n")
let ps = TextChunker.pieces(longPara, budget: 300)
expect(ps.count >= 2, "pieces-count", "count=\(ps.count)")
if ps.count >= 2 {
    expect(ps[0].context.isEmpty, "piece0-context")
    expect(ps[1].context.count == 100, "piece1-context-len", "len=\(ps[1].context.count)")
    let prevChunk = TextChunker.split(longPara, budget: 300)[0]
    expect(ps[1].context == String(prevChunk.suffix(100)), "piece1-context-suffix")
    expect(ps.last?.index == ps.count - 1 && ps.last?.total == ps.count, "pieces-index-total")
}
let pBig = TextChunker.pieces(longPara, budget: 300, overlap: 500)
expect((pBig.dropFirst().first?.context.count ?? 0) <= 150, "overlap-clamp-high")
let pSmall = TextChunker.pieces(longPara, budget: 300, overlap: 10)
expect((pSmall.dropFirst().first?.context.count ?? 0) >= 80, "overlap-clamp-low")

// 8) 4 万字长文：按 1200 预算切，每块 ≤1200，总覆盖接近原文长度
var bigParas: [String] = []
var bigChars = 0
while bigChars < 40000 {
    let p = String(format: "段落%03d", bigParas.count) + String(repeating: "长文本测试内容句子。", count: 25)
    bigParas.append(p)
    bigChars += p.count
}
let bigText = bigParas.joined(separator: "\n\n")
let bigChunks = TextChunker.split(bigText, budget: 1200)
let bigMax = bigChunks.map { $0.count }.max() ?? 0
let bigCover = bigChunks.reduce(0) { $0 + $1.count }
expect(bigMax <= 1200, "big-max", "max=\(bigMax)")
expect(bigChunks.count >= 25 && bigChunks.count <= 60, "big-count", "count=\(bigChunks.count)")
expect(bigCover >= bigText.count * 98 / 100, "big-cover", "orig=\(bigText.count) cover=\(bigCover)")

// 9) 4k 预算（改写 1500）下同一批内容块数应少于 2k 预算（600）
let bigRewrite4k = TextChunker.split(bigText, budget: 1500)
let bigRewrite2k = TextChunker.split(bigText, budget: 600)
let rew4kMax = bigRewrite4k.map { $0.count }.max() ?? 0
let rew2kMax = bigRewrite2k.map { $0.count }.max() ?? 0
expect(rew4kMax <= 1500 && rew2kMax <= 600, "rewrite-budget-max", "4k=\(rew4kMax) 2k=\(rew2kMax)")
expect(bigRewrite4k.count < bigRewrite2k.count, "rewrite-budget-count", "4k=\(bigRewrite4k.count) 2k=\(bigRewrite2k.count)")

print("TC-BAD=\(bad)")
exit(bad == 0 ? 0 : 2)
