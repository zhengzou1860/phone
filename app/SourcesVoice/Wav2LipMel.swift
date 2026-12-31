import Foundation

/// Wav2Lip 声音前端：16 kHz 单声道 [-1,1] → 预加重 0.97 → reflect 补 400 →
/// 800 点窗 / hop 200 周期 Hann → mel（Slaney, 55~7600 Hz, 80 个）→ dB → ±4 归一。
///
/// 800 不是 2 的幂，这里用 Bluestein 拆成 2048 点 FFT（复用 MelFrontEnd.FFTPlan），
/// 所有常量都逐条对着官方 Wav2Lip 的 audio.py / hparams.py 写死，不做可调参数。
enum Wav2LipMel {
    static let nMels = 80
    static let nFFT = 800
    static let hop = 200
    static let winLen = 800
    static let pad = 400
    static let bins = nFFT / 2 + 1          // 401
    static let preemphasis: Float = 0.97
    static let minLevelDB = -100.0
    static let refLevelDB = 20.0
    static let maxAbsValue: Float = 4.0
    static let dBFloor = Float(1e-5)

    private static let fftN = 2048
    private static let fft = MelFrontEnd.FFTPlan(fftN)

    private static let window: [Float] = (0..<winLen).map { i in
        Float(0.5 - 0.5 * cos(2.0 * Double.pi * Double(i) / Double(winLen)))
    }

    /// 行主序 80×401，Slaney 面积归一（`2 / (mel_f[i+2] - mel_f[i])`）。
    private static let basis: [Float] = {
        let sr = 16000.0
        let n = Double(nFFT)
        let nb = bins
        let fftfreqs = (0..<nb).map { Double($0) * sr / n }
        let minMel = hzToMel(55.0)
        let maxMel = hzToMel(7600.0)
        var melF = [Double](repeating: 0, count: nMels + 2)
        for i in 0..<(nMels + 2) {
            melF[i] = melToHz(minMel + (maxMel - minMel) * Double(i) / Double(nMels + 1))
        }
        var out = [Float](repeating: 0, count: nMels * nb)
        for b in 0..<nMels {
            let left = melF[b]
            let center = melF[b + 1]
            let right = melF[b + 2]
            let enorm = 2.0 / (right - left)
            for k in 0..<nb {
                let lower = (fftfreqs[k] - left) / (center - left)
                let upper = (right - fftfreqs[k]) / (right - center)
                let w = max(0.0, min(lower, upper))
                out[b * nb + k] = Float(w * enorm)
            }
        }
        return out
    }()

    /// 每个三角只在一段连续 bin 上非零（Slaney 三角互不重叠出第三条），
    /// 80×401 全量乘一遍太费，记下起止区间即可。
    private static let nzRange: [(Int, Int)] = {
        var out: [(Int, Int)] = []
        out.reserveCapacity(nMels)
        for b in 0..<nMels {
            let row = b * bins
            var s = -1
            var e = 0
            for k in 0..<bins {
                if basis[row + k] != 0 {
                    if s < 0 { s = k }
                    e = k + 1
                }
            }
            out.append((s < 0 ? 0 : s, s < 0 ? 0 : e))
        }
        return out
    }()

    /// Bluestein 预制：chirp w[k]=exp(-iπk²/n)，卷积核 b[k]=conj(w[k]) 及其 2048 点 FFT。
    private static let bluestein: (wRe: [Float], wIm: [Float], bRe: [Float], bIm: [Float]) = {
        let n = nFFT
        let m = fftN
        var wRe = [Float](repeating: 0, count: n)
        var wIm = [Float](repeating: 0, count: n)
        for k in 0..<n {
            let mod = (k * k) % (2 * n)
            let a = -Double.pi * Double(mod) / Double(n)
            wRe[k] = Float(cos(a))
            wIm[k] = Float(sin(a))
        }
        var bRe = [Float](repeating: 0, count: m)
        var bIm = [Float](repeating: 0, count: m)
        bRe[0] = 1
        for k in 1..<n {
            // conj(w[k]) = (wRe, -wIm)
            bRe[k] = wRe[k]
            bIm[k] = -wIm[k]
            bRe[m - k] = wRe[k]
            bIm[m - k] = -wIm[k]
        }
        fft.transform(re: &bRe, im: &bIm)
        return (wRe, wIm, bRe, bIm)
    }()

    private static func hzToMel(_ f: Double) -> Double {
        let fMin = 0.0
        let fSp = 200.0 / 3.0
        let minLogHz = 1000.0
        let minLogMel = (minLogHz - fMin) / fSp
        let logStep = log(6.4) / 27.0
        if f >= minLogHz {
            return minLogMel + log(f / minLogHz) / logStep
        }
        return (f - fMin) / fSp
    }

    private static func melToHz(_ m: Double) -> Double {
        let fMin = 0.0
        let fSp = 200.0 / 3.0
        let minLogHz = 1000.0
        let minLogMel = (minLogHz - fMin) / fSp
        let logStep = log(6.4) / 27.0
        if m >= minLogMel {
            return minLogHz * exp(logStep * (m - minLogMel))
        }
        return fMin + fSp * m
    }

    private static func reflectIndex(_ i: Int, _ n: Int) -> Int {
        if n <= 1 { return 0 }
        let period = 2 * (n - 1)
        var x = i % period
        if x < 0 { x += period }
        return x < n ? x : period - x
    }

    /// 返回 帧数×80 行主序；帧数 = 1 + n/200（center=True, n_fft=800, hop=200）。
    static func mel(_ samples: [Float]) -> [Float] {
        let n = samples.count
        guard n > 0 else { return [] }

        var pre = [Float](repeating: 0, count: n)
        pre[0] = samples[0]
        if n > 1 {
            for i in 1..<n { pre[i] = samples[i] - preemphasis * samples[i - 1] }
        }

        let paddedCount = n + 2 * pad
        var padded = [Float](repeating: 0, count: paddedCount)
        for i in 0..<paddedCount {
            padded[i] = pre[reflectIndex(i - pad, n)]
        }
        let frames = 1 + (paddedCount - nFFT) / hop
        var out = [Float](repeating: 0, count: frames * nMels)

        let fftSize = fftN
        let invM = 1.0 / Float(fftSize)
        let wRe = bluestein.wRe
        let wIm = bluestein.wIm
        let bRe = bluestein.bRe
        let bIm = bluestein.bIm
        var aRe = [Float](repeating: 0, count: fftSize)
        var aIm = [Float](repeating: 0, count: fftSize)
        var mag = [Float](repeating: 0, count: bins)
        let dbScale = 20.0 / log(10.0)

        for f in 0..<frames {
            for i in 0..<fftSize { aRe[i] = 0; aIm[i] = 0 }
            let base = f * hop
            for i in 0..<nFFT {
                let x = padded[base + i] * window[i]
                aRe[i] = x * wRe[i]
                aIm[i] = x * wIm[i]
            }
            fft.transform(re: &aRe, im: &aIm)
            for i in 0..<fftSize {
                let ar = aRe[i]
                let ai = aIm[i]
                aRe[i] = ar * bRe[i] - ai * bIm[i]
                aIm[i] = ar * bIm[i] + ai * bRe[i]
            }
            // 逆变换 = conj(FFT(conj(X))) / m；这里为了少一次循环，直接先 conj 虚部再变换
            for i in 0..<fftSize { aIm[i] = -aIm[i] }
            fft.transform(re: &aRe, im: &aIm)

            for k in 0..<bins {
                let convRe = aRe[k] * invM
                let convIm = -aIm[k] * invM
                let xr = convRe * wRe[k] - convIm * wIm[k]
                let xi = convRe * wIm[k] + convIm * wRe[k]
                mag[k] = (xr * xr + xi * xi).squareRoot()
            }

            for b in 0..<nMels {
                let r = nzRange[b]
                let row = b * bins
                var acc: Float = 0
                if r.1 > r.0 {
                    for k in r.0..<r.1 { acc += mag[k] * basis[row + k] }
                }
                let floorValue = max(dBFloor, acc)
                let db = Float(dbScale * log(Double(floorValue))) - Float(refLevelDB)
                var v = maxAbsValue * 2.0 * ((db - Float(minLevelDB)) / (-Float(minLevelDB))) - maxAbsValue
                if v > maxAbsValue { v = maxAbsValue } else if v < -maxAbsValue { v = -maxAbsValue }
                out[f * nMels + b] = v
            }
        }
        return out
    }

    /// 取从 `startFrame` 起的 16 帧，排成模型 [1,1,80,16] 用的通道主序展平数组。
    /// 尾巴越界就钉到最后一窗（和官方 inference.py 的 `start_idx = len - 16` 一致）；
    /// 不足 16 帧的极短音频用最后一帧重复填。
    static func chunk(mel: [Float], frames: Int, startFrame: Int) -> [Float] {
        var out = [Float](repeating: 0, count: nMels * 16)
        guard frames > 0 else { return out }
        let s = max(0, min(startFrame, max(0, frames - 16)))
        for k in 0..<16 {
            let f = min(s + k, frames - 1)
            for c in 0..<nMels {
                out[c * 16 + k] = mel[f * nMels + c]
            }
        }
        return out
    }

    static func selfTest() -> String {
        guard let wave = MelFrontEnd.loadFloats("synth16k_scaled"),
              let exp = MelFrontEnd.loadFloats("wav2lip_mel_expect") else {
            return "Wav2LipMel 自检：wav2lip_mel_expect.f32 没进包"
        }
        let norm = wave.map { $0 / 32768.0 }
        let got = mel(norm)
        guard got.count == exp.count else {
            return "Wav2LipMel 自检：帧数对不上 我 \(got.count) 期望 \(exp.count)"
        }
        var d: Float = 0
        for i in 0..<got.count {
            let v = abs(got[i] - exp[i])
            if v > d { d = v }
        }
        return String(format: "Wav2Lip mel %d×80  max_abs=%.4g 期望<5e-3 %@",
                      got.count / nMels, d, d < 5e-3 ? "过" : "不过")
    }
}
