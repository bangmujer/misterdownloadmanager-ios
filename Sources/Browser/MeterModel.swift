// MeterModel.swift
//
// Pembaca display meter dengan model khusus digit tujuh segmen:
// RowNet (CRNN + CTC, bobot fmt_ft — fine-tune format baru dari
// v9 seg_ft) + parser geometri v2. Port Swift dari
// pipeline validasi Python di ~/workspace/meter-ocr-training/
// (parse_photos.py + export_rows.py + train_crnn.py). Konstanta,
// urutan langkah, dan ambang di bawah ini MENIRU Python itu persis
// supaya hasil di perangkat cocok dengan angka validasi (CRNN
// fmt_ft + parser v2 + aturan Swift: holdout 15/19, set format
// baru 19/27; v9: 16/19 dan 12/27). Penyimpangan yang
// disengaja dicatat di komentarnya.
//
// Alurnya: foto utuh -> cari wilayah display biru -> deskew ->
// pita 4 baris (fit geometri) -> grid digit -> 4 strip 160x40 ->
// CoreML RowNet -> decode CTC greedy -> 4 string baris.
//
// Model .mlmodel tidak bisa ikut push connector (hanya file UTF-8),
// jadi yang dibundel adalah base64-nya (RowNet.mlmodel.b64, dari
// fmt-arm/RowNet_fmt.mlmodel). Saat pertama dipakai, isinya
// ditulis ke cache, dikompilasi CoreML, dan hasil kompilasinya
// disimpan untuk pemakaian berikutnya. Nama file cache memakai fmt
// supaya install upgrade tidak memakai kompilasi v9 lama yang
// tersimpan di Application Support. Bobot fmt_ft adalah fine-tune
// dari v9 seg_ft pada data bentuk baru (DDD,D; D,DDD; DD,D;
// 0DD,D; pemisah titik). Fase 1 tidak lolos bar penerimaan
// (holdout 15/19, format baru 19/27) dan Fase 2 strip nyata lebih
// buruk (13/19); fmt_ft dikirim atas keputusan user dan paritas
// on-device wajib dibuktikan lewat uji perangkat.
//
// Foto asli tidak pernah diubah: semua olah gambar berjalan pada
// salinan piksel di memori. Pembaca ini tidak pernah menulis ke form
// — hasilnya selalu lewat layar konfirmasi seperti jalur Vision.

import CoreML
import UIKit

// MARK: - Piksel kerja (grayscale 0...255 + RGB untuk mask biru)

/// Gambar kerja: piksel RGB 0...255 (UInt8) + grayscale Float.
/// Dibuat dari CGImage tegak; sisi terpanjang dibatasi 2560px
/// (foto validasi terbesar 2556px — di atas itu di-downscale
/// sekali dengan interpolasi tinggi, supaya waktu parse terbatas).
struct MeterPixels {
    var width: Int
    var height: Int
    /// R, G, B per piksel, baris-mayor.
    var rgb: [UInt8]
    /// Grayscale 0.299R + 0.587G + 0.114B (sama seperti Python).
    var gray: [Float]
    /// Gambar yang benar-benar disampel (sudah di-downscale kalau
    /// perlu) — koordinat displayRect berlaku di gambar ini.
    var sourceImage: CGImage

    static let maxDimension = 2560

    static func extract(from cgImage: CGImage) -> MeterPixels? {
        var w = cgImage.width
        var h = cgImage.height
        guard w > 0, h > 0 else { return nil }
        var source = cgImage
        if max(w, h) > maxDimension {
            let scale = CGFloat(maxDimension) / CGFloat(max(w, h))
            let nw = max(1, Int((CGFloat(w) * scale).rounded()))
            let nh = max(1, Int((CGFloat(h) * scale).rounded()))
            guard let scaled = scaledCGImage(cgImage, width: nw, height: nh) else { return nil }
            source = scaled
            w = nw
            h = nh
        }
        guard let bytes = rgbaBytes(of: source, width: w, height: h) else { return nil }
        var rgb = [UInt8](repeating: 0, count: w * h * 3)
        var gray = [Float](repeating: 0, count: w * h)
        for i in 0..<(w * h) {
            let r = bytes[i * 4], g = bytes[i * 4 + 1], b = bytes[i * 4 + 2]
            rgb[i * 3] = r
            rgb[i * 3 + 1] = g
            rgb[i * 3 + 2] = b
            gray[i] = 0.299 * Float(r) + 0.587 * Float(g) + 0.114 * Float(b)
        }
        return MeterPixels(width: w, height: h, rgb: rgb, gray: gray, sourceImage: source)
    }

    private static func rgbaBytes(of cgImage: CGImage, width: Int, height: Int) -> [UInt8]? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        guard let ctx = CGContext(data: nil, width: width, height: height,
                                  bitsPerComponent: 8, bytesPerRow: width * 4,
                                  space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                    | CGBitmapInfo.byteOrder32Big.rawValue) else { return nil }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let data = ctx.data else { return nil }
        let count = width * height * 4
        return [UInt8](UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: count))
    }

    private static func scaledCGImage(_ cgImage: CGImage, width: Int, height: Int) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        guard let ctx = CGContext(data: nil, width: width, height: height,
                                  bitsPerComponent: 8, bytesPerRow: width * 4,
                                  space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                    | CGBitmapInfo.byteOrder32Big.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }
}

// MARK: - Util numerik (cerminan fungsi Python)

enum MeterNumerics {
    /// Ambang Otsu, rumus persis otsu_threshold Python (argmax pertama).
    static func otsuThreshold(_ values: [Float]) -> Int {
        var hist = [Double](repeating: 0, count: 256)
        for v in values {
            let bin = min(255, max(0, Int(v)))
            hist[bin] += 1
        }
        let total = Double(values.count)
        guard total > 0 else { return 127 }
        var w0 = [Double](repeating: 0, count: 256)
        var csum = [Double](repeating: 0, count: 256)
        var runW = 0.0, runC = 0.0
        for i in 0..<256 {
            runW += hist[i]
            runC += hist[i] * Double(i)
            w0[i] = runW
            csum[i] = runC
        }
        let mt = csum[255] / total
        var best = 0
        var bestVar = -1.0
        for i in 0..<256 {
            let w1 = total - w0[i]
            let m0 = csum[i] / max(w0[i], 1)
            let m1 = (mt * total - csum[i]) / max(w1, 1)
            let varBetween = w0[i] * w1 * (m0 - m1) * (m0 - m1)
            if varBetween > bestVar {
                bestVar = varBetween
                best = i
            }
        }
        return best
    }

    /// Run True terpanjang; (0, -1) kalau tidak ada (cerminan Python).
    static func longestRun(_ active: [Bool]) -> (start: Int, end: Int) {
        var best = (0, -1)
        var s: Int?
        for (i, a) in active.enumerated() {
            if a, s == nil {
                s = i
            } else if !a, let start = s {
                if i - 1 - start > best.1 - best.0 { best = (start, i - 1) }
                s = nil
            }
        }
        if let start = s, active.count - 1 - start > best.1 - best.0 {
            best = (start, active.count - 1)
        }
        return best
    }

    /// Rata-rata geser jendela 15, zero-padding di tepi (np.convolve 'same').
    static func smooth15(_ x: [Double]) -> [Double] {
        let n = x.count
        guard n > 0 else { return [] }
        var cum = [Double](repeating: 0, count: n + 1)
        for i in 0..<n { cum[i + 1] = cum[i] + x[i] }
        var out = [Double](repeating: 0, count: n)
        for i in 0..<n {
            let lo = max(0, i - 7), hi = min(n - 1, i + 7)
            out[i] = (cum[hi + 1] - cum[lo]) / 15.0
        }
        return out
    }

    static func median(_ values: [Float]) -> Float {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        if sorted.count % 2 == 1 { return sorted[mid] }
        return (sorted[mid - 1] + sorted[mid]) / 2
    }
}

// MARK: - Resize + rotasi piksel

enum MeterResample {
    /// Resize bilinear (dipakai untuk gambar kecil deskew — Python
    /// memakai BILINEAR di sana). Nilai dikuantisasi ke UInt8 dulu
    /// seperti PIL (clip + truncate), lalu diresize.
    static func bilinearGray(_ gray: [Float], width: Int, height: Int,
                             toWidth: Int, toHeight: Int) -> [Float] {
        let q = gray.map { UInt8(min(255, max(0, Int($0)))) }
        return bilinear(q.map { Float($0) }, width: width, height: height,
                        toWidth: toWidth, toHeight: toHeight)
    }

    static func bilinear(_ src: [Float], width: Int, height: Int,
                         toWidth: Int, toHeight: Int) -> [Float] {
        guard width > 0, height > 0, toWidth > 0, toHeight > 0 else { return [] }
        let sx = Double(width) / Double(toWidth)
        let sy = Double(height) / Double(toHeight)
        var out = [Float](repeating: 0, count: toWidth * toHeight)
        for y in 0..<toHeight {
            let fy = (Double(y) + 0.5) * sy - 0.5
            let y0 = max(0, Int(floor(fy))), y1 = min(height - 1, y0 + 1)
            let wy = fy - Double(y0)
            for x in 0..<toWidth {
                let fx = (Double(x) + 0.5) * sx - 0.5
                let x0 = max(0, Int(floor(fx))), x1 = min(width - 1, x0 + 1)
                let wx = fx - Double(x0)
                let top = src[y0 * width + x0] * Float(1 - wx) + src[y0 * width + x1] * Float(wx)
                let bottom = src[y1 * width + x0] * Float(1 - wx) + src[y1 * width + x1] * Float(wx)
                out[y * toWidth + x] = top * Float(1 - wy) + bottom * Float(wy)
            }
        }
        return out
    }

    /// Resize Lanczos-3 separable (dipakai untuk strip 160x40 —
    /// Python memakai LANCZOS di sana). Hasil di-clip ke 0...255
    /// seperti konversi PIL ke uint8.
    static func lanczosGray(_ gray: [Float], width: Int, height: Int,
                            toWidth: Int, toHeight: Int) -> [Float] {
        func kernel(_ x: Double) -> Double {
            if abs(x) >= 3 { return 0 }
            if abs(x) < 1e-9 { return 1 }
            let px = Double.pi * x
            return (sin(px) / px) * (sin(px / 3) / (px / 3))
        }
        // Arah horizontal: tiap baris.
        var tmp = [Float](repeating: 0, count: height * toWidth)
        do {
            let scale = Double(width) / Double(toWidth)
            for y in 0..<height {
                for o in 0..<toWidth {
                    let center = (Double(o) + 0.5) * scale - 0.5
                    let lo = max(0, Int(floor(center - 2.999)))
                    let hi = min(width - 1, Int(ceil(center + 2.999)))
                    var sum = 0.0, wsum = 0.0
                    for i in lo...hi {
                        let wgt = kernel(center - Double(i))
                        sum += Double(gray[y * width + i]) * wgt
                        wsum += wgt
                    }
                    tmp[y * toWidth + o] = Float(wsum == 0 ? 0 : sum / wsum)
                }
            }
        }
        // Arah vertikal: tiap kolom (stride = toWidth).
        var out = [Float](repeating: 0, count: toWidth * toHeight)
        do {
            let scale = Double(height) / Double(toHeight)
            for x in 0..<toWidth {
                for o in 0..<toHeight {
                    let center = (Double(o) + 0.5) * scale - 0.5
                    let lo = max(0, Int(floor(center - 2.999)))
                    let hi = min(height - 1, Int(ceil(center + 2.999)))
                    var sum = 0.0, wsum = 0.0
                    for i in lo...hi {
                        let wgt = kernel(center - Double(i))
                        sum += Double(tmp[i * toWidth + x]) * wgt
                        wsum += wgt
                    }
                    out[o * toWidth + x] = Float(min(255, max(0, wsum == 0 ? 0 : sum / wsum)))
                }
            }
        }
        return out
    }

    /// Rotasi isi gambar sebesar `angleDegrees` (konvensi PIL:
    /// positif = berlawanan arah jarum jam secara visual). Rumus
    /// samplingnya diverifikasi melawan PIL di 3 foto nyata
    /// (sudut deskew yang terpilih sama). `fill` dipakai untuk
    /// piksel di luar bingkai.
    static func rotate(_ src: [Float], width: Int, height: Int,
                       angleDegrees: Double, fill: Float,
                       bicubic: Bool) -> [Float] {
        guard width > 0, height > 0 else { return [] }
        let a = angleDegrees * Double.pi / 180
        let cosA = cos(a), sinA = sin(a)
        let cx = Double(width - 1) / 2, cy = Double(height - 1) / 2
        var out = [Float](repeating: fill, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                let dx = Double(x) - cx, dy = Double(y) - cy
                let sx = cx + cosA * dx - sinA * dy
                let sy = cy + sinA * dx + cosA * dy
                out[y * width + x] = bicubic
                    ? sampleBicubic(src, width: width, height: height, x: sx, y: sy, fill: fill)
                    : sampleNearest(src, width: width, height: height, x: sx, y: sy, fill: fill)
            }
        }
        return out
    }

    private static func sampleNearest(_ src: [Float], width: Int, height: Int,
                                      x: Double, y: Double, fill: Float) -> Float {
        let xi = Int(x.rounded()), yi = Int(y.rounded())
        guard xi >= 0, xi < width, yi >= 0, yi < height else { return fill }
        return src[yi * width + xi]
    }

    /// Bicubic Keys (a = -0.5), setara BICUBIC PIL untuk
    /// keperluan rotasi ini.
    private static func sampleBicubic(_ src: [Float], width: Int, height: Int,
                                      x: Double, y: Double, fill: Float) -> Float {
        func cubic(_ t: Double) -> Double {
            let a = abs(t)
            if a <= 1 { return 1.5 * a * a * a - 2.5 * a * a + 1 }
            if a < 2 { return -0.5 * a * a * a + 2.5 * a * a - 4 * a + 2 }
            return 0
        }
        func at(_ xi: Int, _ yi: Int) -> Double {
            guard xi >= 0, xi < width, yi >= 0, yi < height else { return Double(fill) }
            return Double(src[yi * width + xi])
        }
        let x0 = Int(floor(x)), y0 = Int(floor(y))
        let fx = x - Double(x0), fy = y - Double(y0)
        var sum = 0.0, wsum = 0.0
        for j in -1...2 {
            for i in -1...2 {
                let w = cubic(Double(i) - fx) * cubic(Double(j) - fy)
                sum += at(x0 + i, y0 + j) * w
                wsum += w
            }
        }
        return Float(wsum == 0 ? Double(fill) : sum / wsum)
    }

    /// Rotasi array Bool dengan sampling nearest (dipakai pencarian
    /// sudut deskew pada tinta kecil).
    static func rotateBool(_ src: [Bool], width: Int, height: Int,
                           angleDegrees: Double) -> [Bool] {
        guard width > 0, height > 0 else { return [] }
        let a = angleDegrees * Double.pi / 180
        let cosA = cos(a), sinA = sin(a)
        let cx = Double(width - 1) / 2, cy = Double(height - 1) / 2
        var out = [Bool](repeating: false, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                let dx = Double(x) - cx, dy = Double(y) - cy
                let sx = cx + cosA * dx - sinA * dy
                let sy = cy + sinA * dx + cosA * dy
                let xi = Int(sx.rounded()), yi = Int(sy.rounded())
                if xi >= 0, xi < width, yi >= 0, yi < height {
                    out[y * width + x] = src[yi * width + xi]
                }
            }
        }
        return out
    }
}

// MARK: - Parser display v2 (port parse_photos.py)

/// Hasil parse: 4 strip siap inferensi + kotak display untuk pratinjau.
struct MeterParsedDisplay {
    /// 4 strip, masing-masing 160x40 nilai /255.0 (baris-mayor).
    var strips: [[Float]]
    /// Kotak display dalam gambar kerja (untuk pratinjau).
    var displayRect: CGRect
}

enum MeterDisplayParser {
    /// Parse gambar kerja penuh. Nil kalau display tidak ditemukan
    /// atau geometri tidak bisa di-fit (pemanggil jatuh ke Vision).
    static func parse(pixels: MeterPixels) -> MeterParsedDisplay? {
        let w = pixels.width, h = pixels.height
        // Mask biru: B>90 & B-R>40 & B-G>10.
        var rowBlue = [Int](repeating: 0, count: h)
        var colBlue = [Int](repeating: 0, count: w)
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 3
                let r = pixels.rgb[i], g = pixels.rgb[i + 1], b = pixels.rgb[i + 2]
                if b > 90, Int(b) - Int(r) > 40, Int(b) - Int(g) > 10 {
                    rowBlue[y] += 1
                    colBlue[x] += 1
                }
            }
        }
        let (y0, y1) = MeterNumerics.longestRun(rowBlue.map { Double($0) > 0.15 * Double(w) })
        let (x0, x1) = MeterNumerics.longestRun(colBlue.map { Double($0) > 0.08 * Double(h) })
        guard y1 >= y0, x1 >= x0 else { return nil }
        let dw = x1 - x0 + 1, dh = y1 - y0 + 1
        guard dw >= 60, dh >= 60 else { return nil }

        // Grayscale wilayah display.
        var gray = [Float](repeating: 0, count: dw * dh)
        for y in 0..<dh {
            for x in 0..<dw {
                gray[y * dw + x] = pixels.gray[(y0 + y) * w + (x0 + x)]
            }
        }

        // Deskew: cari sudut pada gambar kecil (lebar 320).
        // PIL me-resize ke uint8 (pembulatan) sebelum ambang.
        let smallH = max(8, Int(Double(dh) * 320.0 / Double(dw)))
        let small = MeterResample.bilinearGray(gray, width: dw, height: dh,
                                               toWidth: 320, toHeight: smallH).map { $0.rounded() }
        let smallThr = MeterNumerics.otsuThreshold(small)
        let inkSmall = small.map { $0 > Float(smallThr) }
        let angle = deskewAngle(inkSmall: inkSmall, width: 320, height: smallH)
        if abs(angle) > 0.01 {
            // Putar grayscale penuh (bicubic), isi tepi = median tepi.
            var border: [Float] = []
            border.reserveCapacity(2 * (dw + dh))
            for x in 0..<dw { border.append(gray[x]); border.append(gray[(dh - 1) * dw + x]) }
            for y in 0..<dh { border.append(gray[y * dw]); border.append(gray[y * dw + dw - 1]) }
            let fill = MeterNumerics.median(border)
            let quantized = gray.map { UInt8(min(255, max(0, Int($0)))) }
            gray = MeterResample.rotate(quantized.map { Float($0) }, width: dw, height: dh,
                                        angleDegrees: angle, fill: fill, bicubic: true)
        }

        let thr = MeterNumerics.otsuThreshold(gray)
        let ink = gray.map { $0 > Float(thr) }

        // Proyeksi baris -> pita.
        var proj = [Double](repeating: 0, count: dh)
        for y in 0..<dh {
            var c = 0.0
            for x in 0..<dw where ink[y * dw + x] { c += 1 }
            proj[y] = c
        }
        guard let bands = splitBands(proj: proj, dw: dw, ink: ink) else { return nil }
        guard let (fit, perBand) = fitBandGrids(ink: ink, bands: bands, dw: dw) else { return nil }
        let pitch = fit.pitch

        // Strip per baris: x dari tepi kiri sel pertama sampai tepi
        // kanan sel terakhir, y = pita +-10%, resize Lanczos 160x40.
        var strips: [[Float]] = []
        for (ri, band) in bands.enumerated() {
            let bandH = band.1 - band.0 + 1
            let padY = Int(0.10 * Double(bandH))
            let cy0 = max(0, band.0 - padY)
            let cy1 = min(dh - 1, band.1 + padY)
            let bc = perBand[ri]
            let sx0 = max(0, Int(bc[0] - 0.62 * pitch))
            let sx1 = min(dw - 1, Int(bc[3] + 0.62 * pitch))
            guard sx1 > sx0, cy1 >= cy0 else { return nil }
            let sw = sx1 - sx0 + 1, sh = cy1 - cy0 + 1
            var cell = [Float](repeating: 0, count: sw * sh)
            for y in 0..<sh {
                for x in 0..<sw {
                    cell[y * sw + x] = gray[(cy0 + y) * dw + (sx0 + x)]
                }
            }
            // Python mengkuantisasi strip ke uint8 sebelum resize.
            let quantized = cell.map { Float(UInt8(min(255, max(0, Int($0))))) }
            let resized = MeterResample.lanczosGray(quantized, width: sw, height: sh,
                                                    toWidth: 160, toHeight: 40)
            strips.append(resized.map { $0 / 255.0 })
        }
        guard strips.count == 4 else { return nil }
        return MeterParsedDisplay(strips: strips,
                                  displayRect: CGRect(x: x0, y: y0, width: dw, height: dh))
    }

    // MARK: Deskew

    private static func deskewAngle(inkSmall: [Bool], width: Int, height: Int) -> Double {
        func score(_ ink: [Bool]) -> Double {
            var proj = [Double](repeating: 0, count: height)
            for y in 0..<height {
                for x in 0..<width where ink[y * width + x] { proj[y] += 1 }
            }
            let total = proj.reduce(0, +)
            let sumSq = proj.reduce(0) { $0 + $1 * $1 }
            return sumSq / max(total, 1.0)
        }
        let base = score(inkSmall)
        var bestAngle = 0.0, bestScore = base
        var angle = -12.0
        while angle <= 12.0 {
            if abs(angle) > 0.01 {
                let rot = MeterResample.rotateBool(inkSmall, width: width, height: height,
                                                   angleDegrees: angle)
                let sc = score(rot)
                if sc > bestScore { bestScore = sc; bestAngle = angle }
            }
            angle += 2.0
        }
        angle = bestAngle - 2.0
        let refineCenter = bestAngle
        while angle <= refineCenter + 2.0 {
            if abs(angle) >= 0.01, abs(angle - bestAngle) >= 0.01 {
                let rot = MeterResample.rotateBool(inkSmall, width: width, height: height,
                                                   angleDegrees: angle)
                let sc = score(rot)
                if sc > bestScore { bestScore = sc; bestAngle = angle }
            }
            angle += 0.5
        }
        return bestAngle
    }

    // MARK: Pita baris

    /// Fit geometri global 4 pita (cerminan split_bands_geo).
    /// Nil bila tidak meyakinkan -> pemanggil memakai fallback lembah.
    private static func splitBandsGeo(proj: [Double], dh: Int,
                                      ink: [Bool], dw: Int) -> [(Int, Int)]? {
        let sm = MeterNumerics.smooth15(proj)
        let total = sm.reduce(0, +)
        guard total > 0 else { return nil }
        var cum = [Double](repeating: 0, count: dh + 1)
        for i in 0..<dh { cum[i + 1] = cum[i] + sm[i] }
        func isum(_ a: Double, _ b: Double) -> Double {
            let ia = max(0, Int(a)), ib = min(dh - 1, Int(b))
            return ib >= ia ? cum[ib + 1] - cum[ia] : 0
        }
        struct Cand { var score: Double; var c0: Double; var pitch: Double; var hh: Double; var bandInk: Double }
        var cands: [Cand] = []
        var pitch = 0.19 * Double(dh)
        let pitchEnd = 0.285 * Double(dh) + 1.0
        while pitch < pitchEnd {
            var c0 = 0.06 * Double(dh)
            let c0End = 0.32 * Double(dh) + 1.0
            let hhEnd = 0.44 * pitch + 1.0
            while c0 < c0End {
                let centers = (0..<4).map { c0 + Double($0) * pitch }
                if centers[3] <= 0.97 * Double(dh) {
                    var hh = 0.30 * pitch
                    while hh < hhEnd {
                        var bandInk = 0.0, gapInk = 0.0, bandPx = 0, gapPx = 0
                        var prevEnd: Double?
                        for c in centers {
                            let s = c - hh, e = c + hh
                            bandInk += isum(s, e)
                            bandPx += Int(min(Double(dh - 1), e) - max(0, s) + 1)
                            if let pe = prevEnd {
                                gapInk += isum(pe + 1, s - 1)
                                gapPx += Int(s - 1 - (pe + 1) + 1)
                            }
                            prevEnd = e
                        }
                        if gapPx > 0,
                           centers[0] - hh <= 0.20 * Double(dh),
                           centers[3] + hh >= 0.90 * Double(dh) {
                            let contrast = bandInk / Double(bandPx) - gapInk / Double(gapPx)
                            let prior = 0.10 * (total / Double(dh)) * abs(hh / pitch - 0.34)
                            cands.append(Cand(score: contrast - prior, c0: c0, pitch: pitch, hh: hh, bandInk: bandInk))
                        }
                        hh += 2.0
                    }
                }
                c0 += 2.0
            }
            pitch += 2.0
        }
        guard !cands.isEmpty else { return nil }
        cands.sort { $0.score > $1.score }
        // NMS: kandidat beragam.
        var diverse: [Cand] = []
        for cand in cands {
            if diverse.allSatisfy({ abs(cand.c0 - $0.c0) > 10 || abs(cand.pitch - $0.pitch) > 8 }) {
                diverse.append(cand)
            }
            if diverse.count >= 12 { break }
        }
        func nominalBands(_ c0: Double, _ pitch: Double, _ hh: Double) -> [(Int, Int)] {
            (0..<4).map { i in
                let c = c0 + Double(i) * pitch
                return (max(0, Int((c - hh).rounded())), min(dh - 1, Int((c + hh).rounded())))
            }
        }
        let covered = diverse.filter { $0.bandInk >= 0.40 * total }
        guard let firstCovered = covered.first else { return nil }
        let bestContrast = firstCovered.score
        let near = covered.filter { $0.score >= 0.98 * bestContrast }
        var pick = near[0]
        if near.count > 1 {
            var bestSel: (sel: Double, cand: Cand)?
            for cand in near {
                let bands = nominalBands(cand.c0, cand.pitch, cand.hh)
                var union = [Double](repeating: 0, count: dw)
                for (ys, ye) in bands {
                    for y in ys...ye {
                        for x in 0..<dw where ink[y * dw + x] { union[x] += 1 }
                    }
                }
                guard let fit = fitDigitGrid(union: union, dw: dw) else { continue }
                let sharp = fit.score / max(cand.bandInk, 1.0)
                let cover = cand.bandInk / total
                let sel = sharp * (0.85 + 0.15 * cover)
                if bestSel == nil || sel > bestSel!.sel { bestSel = (sel, cand) }
            }
            if let bestSel { pick = bestSel.cand }
        }
        // Refinement per-pusat +-0.12*pitch, lalu jepit di titik tengah.
        // Nama lokal sengaja berbeda dari variabel loop pencarian di
        // atas (pitch/c0/hh) — mendeklarasi ulang nama itu di scope
        // yang sama ditolak compiler ("invalid redeclaration").
        let refC0 = pick.c0, refPitch = pick.pitch, refHh = pick.hh
        var centers: [Double] = []
        for i in 0..<4 {
            let c = refC0 + Double(i) * refPitch
            var bc = c, bs = -1.0
            var cc = c - 0.12 * refPitch
            let ccEnd = c + 0.12 * refPitch + 1.0
            while cc < ccEnd {
                let s = isum(cc - refHh, cc + refHh)
                if s > bs { bs = s; bc = cc }
                cc += 2.0
            }
            centers.append(bc)
        }
        var bands: [(Int, Int)] = []
        for (i, c) in centers.enumerated() {
            var s = max(0, Int((c - refHh).rounded()))
            let e = min(dh - 1, Int((c + refHh).rounded()))
            if i > 0 {
                let mid = Int(((centers[i - 1] + c) / 2.0).rounded())
                s = max(s, mid + 1)
                bands[i - 1] = (bands[i - 1].0, min(bands[i - 1].1, mid))
            }
            bands.append((s, e))
        }
        return bands
    }

    /// Pita lewat fit geometri, fallback metode lembah lama.
    private static func splitBands(proj: [Double], dw: Int, ink: [Bool]) -> [(Int, Int)]? {
        let dh = proj.count
        if let geo = splitBandsGeo(proj: proj, dh: dh, ink: ink, dw: dw) {
            return geo
        }
        let sm = MeterNumerics.smooth15(proj)
        guard let peak = sm.max(), peak > 0 else { return nil }
        var spanIdx: [Int] = []
        for (i, v) in sm.enumerated() where v > 0.03 * peak { spanIdx.append(i) }
        guard let top = spanIdx.first, let bottom = spanIdx.last else { return nil }
        let spanH = bottom - top + 1
        var seps: [Int] = []
        for frac in [0.25, 0.50, 0.75] {
            let c = Double(top) + frac * Double(spanH)
            // Python memakai int() (truncate), bukan round().
            let lo = max(top, Int(c - 0.13 * Double(spanH)))
            let hi = min(bottom, Int(c + 0.13 * Double(spanH)))
            var argmin = lo, minV = Double.greatestFiniteMagnitude
            if hi >= lo {
                for i in lo...hi where sm[i] < minV { minV = sm[i]; argmin = i }
            }
            seps.append(argmin)
        }
        // Jaga monoton (kasus patologis: argmin jendela bisa terbalik;
        // Python di sana menghasilkan pita kosong — di sini dijaga
        // supaya tidak ada range terbalik yang crash).
        seps.sort()
        let bounds = [top] + seps + [bottom]
        var bands: [(Int, Int)] = []
        for i in 0..<4 {
            var s = bounds[i], e = bounds[i + 1]
            if s <= e {
                let seg = Array(sm[s...e])
                if let bandPeak = seg.max(), bandPeak > 0 {
                    let act = seg.enumerated().filter { $0.element > 0.10 * bandPeak }
                    if let first = act.first, let last = act.last {
                        // Rumus Python: s,e = s + act.min(), s + act.max()
                        // (s lama dipakai untuk keduanya).
                        s = bounds[i] + first.offset
                        e = bounds[i] + last.offset
                    }
                }
            }
            bands.append((s, e))
        }
        return bands
    }

    // MARK: Grid digit

    private struct GridFit { var score: Double; var x0: Double; var pitch: Double }

    /// Cari grid 4 digit dari proyeksi kolom gabungan (cerminan fit_digit_grid).
    private static func fitDigitGrid(union: [Double], dw: Int) -> GridFit? {
        var cum = [Double](repeating: 0, count: dw + 1)
        for i in 0..<dw { cum[i + 1] = cum[i] + union[i] }
        func windowSum(_ a: Double, _ b: Double) -> Double {
            let ia = max(0, Int(a.rounded())), ib = min(dw, Int(b.rounded()))
            return ib > ia ? cum[ib] - cum[ia] : 0
        }
        var best: GridFit?
        var x0 = 0.28 * Double(dw)
        while x0 <= 0.42 * Double(dw) {
            var pitch = 0.08 * Double(dw)
            while pitch <= 0.12 * Double(dw) {
                let centers = (0..<4).map { x0 + Double($0) * pitch }
                if centers[3] + 0.5 * pitch <= 0.85 * Double(dw) {
                    let inside = centers.reduce(0.0) { $0 + windowSum($1 - 0.40 * pitch, $1 + 0.40 * pitch) }
                    var gaps = 0.0
                    for i in 0..<3 {
                        gaps += windowSum(centers[i] + 0.40 * pitch, centers[i + 1] - 0.40 * pitch)
                    }
                    var outer = windowSum(centers[0] - 0.55 * pitch, centers[0] - 0.40 * pitch)
                    outer += windowSum(centers[3] + 0.40 * pitch, centers[3] + 0.55 * pitch)
                    let perWindow = centers.map { windowSum($0 - 0.40 * pitch, $0 + 0.40 * pitch) }
                    if let minW = perWindow.min(), let maxW = perWindow.max(),
                       minW > 0.15 * maxW {
                        let score = inside - 0.7 * gaps - 0.3 * outer
                        if best == nil || score > best!.score {
                            best = GridFit(score: score, x0: x0, pitch: pitch)
                        }
                    }
                }
                pitch += 2.0
            }
            x0 += 2.0
        }
        return best
    }

    /// Grid global + dx per pita (cerminan fit_band_grids).
    private static func fitBandGrids(ink: [Bool], bands: [(Int, Int)],
                                     dw: Int) -> (fit: GridFit, perBand: [[Double]])? {
        var union = [Double](repeating: 0, count: dw)
        for (ys, ye) in bands {
            for y in ys...ye {
                for x in 0..<dw where ink[y * dw + x] { union[x] += 1 }
            }
        }
        guard let fit = fitDigitGrid(union: union, dw: dw) else { return nil }
        let pitch = fit.pitch
        let base = (0..<4).map { fit.x0 + Double($0) * pitch }
        func bandScore(colproj: [Double], centers: [Double]) -> Double {
            var cum = [Double](repeating: 0, count: dw + 1)
            for i in 0..<dw { cum[i + 1] = cum[i] + colproj[i] }
            func wsum(_ a: Double, _ b: Double) -> Double {
                let ia = max(0, Int(a.rounded())), ib = min(dw, Int(b.rounded()))
                return ib > ia ? cum[ib] - cum[ia] : 0
            }
            let inside = centers.reduce(0.0) { $0 + wsum($1 - 0.40 * pitch, $1 + 0.40 * pitch) }
            var gaps = 0.0
            for i in 0..<3 {
                gaps += wsum(centers[i] + 0.40 * pitch, centers[i + 1] - 0.40 * pitch)
            }
            return inside - 0.7 * gaps
        }
        var perBand: [[Double]] = []
        for (ys, ye) in bands {
            var colproj = [Double](repeating: 0, count: dw)
            for y in ys...ye {
                for x in 0..<dw where ink[y * dw + x] { colproj[x] += 1 }
            }
            let s0 = bandScore(colproj: colproj, centers: base)
            var bestDx = 0.0, bestS = s0
            var dx = -0.35 * pitch
            let dxEnd = 0.35 * pitch + 1.0
            while dx < dxEnd {
                if abs(dx) >= 0.01 {
                    let s = bandScore(colproj: colproj, centers: base.map { $0 + dx })
                    if s > bestS { bestS = s; bestDx = dx }
                }
                dx += 2.0
            }
            perBand.append(bestS > 1.05 * s0 ? base.map { $0 + bestDx } : base)
        }
        return (fit, perBand)
    }
}

// MARK: - Model CoreML RowNet fmt

/// Memuat RowNet dari base64 yang dibundel, mengompilasi sekali,
/// lalu memakai hasil kompilasi yang disimpan di Application Support.
/// Gagal di titik mana pun -> nil, pemanggil jatuh ke Vision.
/// Seluruh pemuatan/kompilasi berjalan di antrean latar pemanggil
/// (evaluate berjalan detached); akses diserialisasi dengan lock
/// karena kompilasi bisa dipicu dari frame burst yang berurutan.
final class RowNetModel {
    static let shared = RowNetModel()

    private let lock = NSLock()
    private var loadedModel: MLModel?
    private var loadFailed = false

    private init() {}

    func load() -> MLModel? {
        lock.lock()
        defer { lock.unlock() }
        if let loadedModel { return loadedModel }
        if loadFailed { return nil }
        guard let model = compileAndLoad() else {
            loadFailed = true
            return nil
        }
        loadedModel = model
        return model
    }

    private func compileAndLoad() -> MLModel? {
        let fm = FileManager.default
        guard let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        try? fm.createDirectory(at: support, withIntermediateDirectories: true)
        let compiledURL = support.appendingPathComponent("RowNet-fmt.mlmodelc", isDirectory: true)
        if fm.fileExists(atPath: compiledURL.path) {
            return try? MLModel(contentsOf: compiledURL)
        }
        // Tulis .mlmodel mentah dari base64 bundel ke cache, kompilasi.
        guard let b64URL = Bundle.main.url(forResource: "RowNet.mlmodel", withExtension: "b64"),
              let b64 = try? String(contentsOf: b64URL, encoding: .utf8),
              let data = Data(base64Encoded: b64, options: .ignoreUnknownCharacters) else { return nil }
        guard let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let rawURL = caches.appendingPathComponent("RowNet-fmt.mlmodel")
        do {
            try data.write(to: rawURL, options: .atomic)
            let compiled = try MLModel.compileModel(at: rawURL)
            try? fm.removeItem(at: compiledURL)
            try fm.copyItem(at: compiled, to: compiledURL)
            try? fm.removeItem(at: rawURL)
            return try MLModel(contentsOf: compiledURL)
        } catch {
            return nil
        }
    }

    /// Inferensi satu strip (6400 Float /255.0, baris-mayor 40x160).
    /// Mengembalikan (teks hasil decode CTC, keyakinan rata-rata).
    func predict(strip: [Float], model: MLModel) -> (text: String, confidence: Double)? {
        guard strip.count == 160 * 40 else { return nil }
        do {
            let input = try MLMultiArray(shape: [1, 1, 40, 160], dataType: .float32)
            let ptr = input.dataPointer.assumingMemoryBound(to: Float.self)
            for i in 0..<strip.count { ptr[i] = strip[i] }
            let provider = try MLDictionaryFeatureProvider(dictionary: ["input": MLFeatureValue(multiArray: input)])
            let output = try model.prediction(from: provider)
            guard let logits = output.featureValue(for: "logits")?.multiArrayValue else { return nil }
            return Self.decode(logits: logits)
        } catch {
            return nil
        }
    }

    /// Decode CTC greedy: argmax per timestep -> hapus duplikat
    /// berurutan -> hapus blank (11). Kelas 0-9 digit, 10 koma.
    /// Keyakinan = rata-rata probabilitas softmax maksimum.
    /// Bentuk output diterima (1,20,12) maupun (20,12) — konversi
    /// neuralnetwork kadang menghilangkan dimensi batch di spec.
    private static func decode(logits: MLMultiArray) -> (text: String, confidence: Double)? {
        let shape = logits.shape.map { ($0 as NSNumber).intValue }
        let batched: Bool
        if shape == [1, 20, 12] {
            batched = true
        } else if shape == [20, 12] {
            batched = false
        } else {
            return nil
        }
        func logit(t: Int, c: Int) -> Float {
            batched ? logits[[0, t, c] as [NSNumber]].floatValue
                    : logits[[t, c] as [NSNumber]].floatValue
        }
        var chars: [Character] = []
        var prev = -1
        var confSum = 0.0
        for t in 0..<20 {
            var row = [Float](repeating: 0, count: 12)
            var maxLogit = -Float.greatestFiniteMagnitude
            for c in 0..<12 {
                let v = logit(t: t, c: c)
                row[c] = v
                if v > maxLogit { maxLogit = v }
            }
            var best = 0, bestVal = -Float.greatestFiniteMagnitude
            var denom = 0.0
            for c in 0..<12 {
                let e = exp(row[c] - maxLogit)
                denom += Double(e)
                if row[c] > bestVal { bestVal = row[c]; best = c }
            }
            confSum += exp(Double(bestVal - maxLogit)) / max(denom, 1e-9)
            if best != prev, best != 11 {
                chars.append(best == 10 ? "," : Character(String(best)))
            }
            prev = best
        }
        return (String(chars), confSum / 20.0)
    }
}

// MARK: - Pembaca model (mesin utama, Vision pendapat kedua)

/// Pembaca CRNN + parser v2. Menerima gambar UTUH (bukan crop
/// longgar): parser menemukan display-nya sendiri. Gagal parse /
/// gagal muat model / baris kosong -> nil, pemanggil jatuh ke Vision.
struct CoreMLMeterReader: MeterReadingEngine {
    func read(image: CGImage) -> MeterReading? {
        readFull(image: image)?.reading
    }

    /// Baca + kembalikan potongan display untuk pratinjau/konfirmasi.
    /// Gambar masukan sudah tegak (pemanggil menormalisasi orientasi).
    func readFull(image: CGImage) -> (reading: MeterReading, displayCrop: CGImage)? {
        guard let model = RowNetModel.shared.load() else { return nil }
        guard let pixels = MeterPixels.extract(from: image) else { return nil }
        guard let parsed = MeterDisplayParser.parse(pixels: pixels) else { return nil }
        var rowTexts: [String] = []
        var confidences: [Double] = []
        for strip in parsed.strips {
            guard let (text, confidence) = RowNetModel.shared.predict(strip: strip, model: model),
                  !text.isEmpty else { return nil }
            rowTexts.append(text)
            confidences.append(confidence)
        }
        guard rowTexts.count == 4 else { return nil }
        let phaseTexts = Array(rowTexts[0..<3])
        guard let p0 = MeterReading.parseDisplayString(phaseTexts[0]),
              let p1 = MeterReading.parseDisplayString(phaseTexts[1]),
              let p2 = MeterReading.parseDisplayString(phaseTexts[2]),
              let avg = MeterReading.parseDisplayString(rowTexts[3]) else { return nil }
        let phases = [p0, p1, p2]
        let meanConfidence = confidences.reduce(0, +) / Double(max(confidences.count, 1))
        let reading: MeterReading
        if let corrected = VisionMeterReader.correctedPhases(phaseTexts: phaseTexts, phases: phases, avg: avg) {
            reading = MeterReading(phases: corrected.values, phaseStrings: corrected.texts,
                                  avg: avg, avgString: MeterReading.displayString(avg),
                                  status: corrected.wasCorrected ? .corrected : .matched,
                                  source: .model, meanConfidence: meanConfidence)
        } else {
            reading = MeterReading(phases: phases, phaseStrings: phaseTexts,
                                  avg: avg, avgString: MeterReading.displayString(avg),
                                  status: .unverified, source: .model, meanConfidence: meanConfidence)
        }
        let cropRect = parsed.displayRect.integral
        guard let crop = pixels.sourceImage.cropping(to: cropRect) else { return nil }
        return (reading, crop)
    }
}
