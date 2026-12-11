// MeterOCR.swift
//
// Baca angka display meter (arus / tegangan tiga fasa) dari foto,
// untuk form inspeksi E&I. Alurnya: foto display -> OCR on-device
// (model khusus 7-segmen dulu, Vision sebagai pendapat kedua) ->
// cocokkan baris AVG sebagai checksum -> tampilkan untuk
// konfirmasi pengguna -> baru isi ketiga kolom fasa (A/B/C) di halaman.
// Baris AVG TIDAK PERNAH diisi ke form: fungsinya hanya pencocokan.
//
// Foto asli tidak pernah diubah: olah gambar (crop, hitam-putih) hanya
// berjalan pada salinan sementara di memori untuk dibaca, lalu dibuang.
// Alur upload foto bukti ke web inspeksi tidak disentuh sama sekali.
// Fallback AI (tombol "Coba baca pakai AI") hanya berjalan kalau pengguna
// menekan tombolnya sendiri, memakai provider/kunci AI-nya sendiri, dan
// hanya mengirim potongan display yang di-crop — bukan foto bukti.
//
// Mesin pembaca dipisah lewat protokol MeterReadingEngine: Vision
// dan model khusus digit tujuh segmen (MeterModel.swift) bisa
// ditukar/digabung tanpa mengubah alur foto/konfirmasi/pengisian.

import AVFoundation
import PhotosUI
import SwiftUI
import UIKit
import Vision
import WebKit

// MARK: - Model

/// Kartu form yang meminta pembacaan meter: dikenali lewat data-item
/// (stabil di halaman) dengan fallback indeks kartu.
struct MeterCardRef {
    var itemId: String
    var cardIndex: Int
    var title: String
}

/// Hasil pembacaan satu display: tiga nilai fasa + nilai AVG yang
/// terbaca (hanya untuk pencocokan, tidak pernah diisi ke form).
struct MeterReading {
    enum Status {
        /// Rata-rata ketiga fasa cocok dengan AVG yang terbaca.
        case matched
        /// Satu/dua digit dikoreksi (peta kerancuan 8/9, 6/8, dst.)
        /// sampai rata-ratanya cocok dengan AVG.
        case corrected
        /// Letak koma diperbaiki (koma hilang/bergeser di bacaan
        /// model) sampai rata-ratanya cocok dengan AVG — tanpa
        /// mengubah satu digit pun.
        case commaRepaired
        /// AVG tidak terbaca atau tidak cocok: tampilkan apa adanya
        /// untuk diperbaiki manual di layar konfirmasi.
        case unverified
    }
    enum Source {
        case vision
        /// Model khusus digit tujuh segmen (RowNet CRNN + parser v2).
        case model
        case ai

        /// Label jujur di layar konfirmasi: sumber angka yang tampil.
        var label: String {
            switch self {
            case .vision: return "Vision"
            case .model: return "Model 7-segmen"
            case .ai: return "AI"
            }
        }
    }

    var phases: [Double]
    var phaseStrings: [String]
    var avg: Double?
    var avgString: String?
    var status: Status
    var source: Source
    var meanConfidence: Double
    /// Token yang dilaporkan provider untuk pembacaan AI ini (nil
    /// untuk Vision/model, atau kalau provider tidak melaporkannya —
    /// tidak pernah ditebak).
    var aiUsage: AIUsage? = nil
    /// Benar kalau pembacaan lolos cek AVG (matched / corrected).
    var avgChecked: Bool { status == .matched || status == .corrected || status == .commaRepaired }

    /// Format tampil meter: dua desimal, pemisah koma (88,52).
    static func displayString(_ value: Double) -> String {
        let s = String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), value)
        return s.replacingOccurrences(of: ".", with: ",")
    }

    /// Angka dari string tampilan (koma atau titik diterima).
    static func parseDisplayString(_ s: String) -> Double? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
        guard !t.isEmpty, let v = Double(t), v.isFinite else { return nil }
        return v
    }

    /// Judul kartu tegangan? (Cina/Indonesia/Inggris). Dipakai untuk
    /// aturan khusus tegangan: hanya 3 digit depan yang dibaca.
    static func isVoltageTitle(_ title: String) -> Bool {
        let t = title.lowercased()
        return t.contains("电压") || t.contains("tegangan") || t.contains("voltage")
    }

    /// Jumlah desimal pada string tampilan ("88,52" -> 2, "229" -> 0).
    static func decimals(of text: String) -> Int {
        guard let sep = text.firstIndex(where: { $0 == "," || $0 == "." }) else { return 0 }
        return text.distance(from: text.index(after: sep), to: text.endIndex)
    }

    /// Toleransi cek AVG, mengikuti resolusi tampil meter: 2 desimal
    /// -> 0,02 (perilaku lama); 3 desimal (kA) -> 0,002; 1 desimal
    /// -> 0,2. Dibatasi 0,002...0,2.
    static func avgTolerance(phaseTexts: [String]) -> Double {
        let d = phaseTexts.map(decimals(of:)).max() ?? 2
        return min(0.2, max(0.002, 0.02 * pow(10.0, Double(2 - d))))
    }

    /// Format tampil dengan jumlah desimal tertentu ("1,093").
    static func displayString(_ value: Double, decimals: Int) -> String {
        let s = String(format: "%.\(max(0, decimals))f", locale: Locale(identifier: "en_US_POSIX"), value)
        return s.replacingOccurrences(of: ".", with: ",")
    }

    /// "031,9" -> "31,9"; "031.9" -> "31,9"; "0,5" tetap "0,5".
    static func stripLeadingZero(_ text: String) -> String {
        let t = text.replacingOccurrences(of: ".", with: ",")
        guard let sep = t.firstIndex(of: ",") else {
            let digits = t.filter { $0.isNumber }
            let stripped = digits.drop(while: { $0 == "0" })
            return stripped.isEmpty ? "0" : String(stripped)
        }
        let intPart = String(t[..<sep])
        let fracPart = String(t[t.index(after: sep)...])
        let strippedInt = intPart.drop(while: { $0 == "0" })
        let head = strippedInt.isEmpty ? "0" : String(strippedInt)
        return head + "," + fracPart
    }

    /// Terapkan aturan tampil per jenis kartu. Dipanggil alur setelah
    /// mesin membaca, sebelum layar konfirmasi:
    /// - Tegangan: hanya 3 digit pertama tiap baris; baris ke-4 (Hz)
    ///   bukan AVG -> avg dihapus, status belum terverifikasi.
    /// - Arus: buang nol depan, samakan pemisah ke koma, format ulang
    ///   AVG dengan desimal yang sama dengan fasa. Arus yang bagian
    ///   integer-nya 3 digit atau lebih (mis. 954,6) hanya 3 digit
    ///   depan yang ditampilkan/diisi, tanpa koma/desimal; bentuk
    ///   lain (67,62; 1,057 kA) tetap lengkap.
    func normalized(isVoltage: Bool) -> MeterReading {
        if isVoltage {
            var strings: [String] = []
            var values: [Double] = []
            for text in phaseStrings {
                let digits = text.filter { $0.isNumber }
                let head = String(digits.prefix(3))
                guard head.count == 3, let v = Double(head) else { return self }
                strings.append(head)
                values.append(v)
            }
            guard values.count == 3 else { return self }
            var copy = self
            copy.phases = values
            copy.phaseStrings = strings
            copy.avg = nil
            copy.avgString = nil
            copy.status = .unverified
            return copy
        }
        var strings: [String] = []
        var values: [Double] = []
        for text in phaseStrings {
            let t = MeterReading.stripLeadingZero(text)
            guard let v = MeterReading.parseDisplayString(t) else { return self }
            strings.append(t)
            values.append(v)
        }
        guard values.count == 3 else { return self }
        var copy = self
        copy.phases = values
        // Desimal AVG dihitung dari string presisi penuh, sebelum
        // pemotongan tampil di bawah — cek AVG sudah terjadi atas
        // nilai penuh sebelum normalisasi.
        let d = strings.map(MeterReading.decimals(of:)).max() ?? 2
        copy.phaseStrings = strings.map { text in
            // Pemotongan 3 digit hanya kalau pemisah desimal memang
            // ada di hasil baca: string tanpa pemisah ("1056" — koma
            // hilang di bacaan model) ditampilkan apa adanya supaya
            // dikoreksi manual, bukan dipotong diam-diam menjadi angka
            // yang tampak meyakinkan padahal salah ("105").
            guard text.contains(",") else { return text }
            let intPart = text.split(separator: ",", omittingEmptySubsequences: false).first.map(String.init) ?? text
            let digits = intPart.filter { $0.isNumber }
            return digits.count >= 3 ? String(digits.prefix(3)) : text
        }
        copy.avgString = avg.map { MeterReading.displayString($0, decimals: d) }
        return copy
    }

    /// Validasi AVG untuk nilai yang sudah pasti (jalur AI): cocok
    /// dalam toleransi pembulatan meter (0,02) -> matched.
    static func validate(phases: [Double], avg: Double?, source: Source, confidence: Double, aiUsage: AIUsage? = nil) -> MeterReading {
        let strings = phases.map(displayString)
        guard phases.count == 3, let avg else {
            return MeterReading(phases: phases, phaseStrings: strings, avg: nil, avgString: nil,
                                status: .unverified, source: source, meanConfidence: confidence, aiUsage: aiUsage)
        }
        let mean = (phases[0] + phases[1] + phases[2]) / 3
        let ok = abs(mean - avg) <= 0.02
        return MeterReading(phases: phases, phaseStrings: strings, avg: avg, avgString: displayString(avg),
                            status: ok ? .matched : .unverified, source: source, meanConfidence: confidence, aiUsage: aiUsage)
    }
}

/// Mesin pembaca: menerima CGImage display, mengembalikan pembacaan
/// (atau nil kalau tidak ada angka yang bisa dibaca sama sekali).
protocol MeterReadingEngine {
    func read(image: CGImage) -> MeterReading?
}

// MARK: - Pembaca Vision (on-device, tanpa jaringan)

/// Vision + cek AVG + koreksi digit. Vision lemah pada digit tujuh
/// segmen (~42% digit benar pada tes pembanding), jadi hasil mentahnya
/// tidak pernah dipercaya buta: baris AVG dipakai sebagai checksum, dan
/// kerancuan digit umum (8/9, 6/8, 5/6, 1/7, 0/8) dicoba sampai
/// rata-ratanya cocok. Yang lolos tampil di layar konfirmasi; yang
/// tidak lolos tetap tampil untuk diperbaiki manual.
struct VisionMeterReader: MeterReadingEngine {

    func read(image: CGImage) -> MeterReading? {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        // Koreksi bahasa merusak angka (mengubah digit jadi kata yang
        // "masuk akal"), jadi dimatikan: yang dibaca hanya digit.
        request.usesLanguageCorrection = false
        request.recognitionLanguages = ["en-US"]
        request.revision = VNRecognizeTextRequestRevision3
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }
        guard let observations = request.results, !observations.isEmpty else { return nil }
        var tokens: [VisionToken] = []
        var confidences: [Float] = []
        for obs in observations {
            guard let candidate = obs.topCandidates(1).first else { continue }
            confidences.append(candidate.confidence)
            let words = candidate.string.split(whereSeparator: { $0.isWhitespace })
            for word in words {
                if let parsed = Self.parseNumberToken(String(word)) {
                    tokens.append(VisionToken(text: parsed.text, value: parsed.value,
                                              box: obs.boundingBox, confidence: candidate.confidence))
                }
            }
        }
        guard !tokens.isEmpty else { return nil }
        let meanConfidence = confidences.isEmpty ? 0 : Double(confidences.reduce(0, +)) / Double(confidences.count)
        return Self.reading(from: tokens, meanConfidence: meanConfidence)
    }

    // MARK: Token angka

    private struct VisionToken {
        var text: String   // teks angka ternormalisasi, mis. "88,52"
        var value: Double
        var box: CGRect    // bounding box observasi (asal bawah-kiri)
        var confidence: Float
    }

    /// Ambil run digit terpanjang dari satu kata (mis. "88,52A" -> 88,52;
    /// "A" -> tidak ada). Satu pemisah desimal diizinkan.
    private static func parseNumberToken(_ word: String) -> (text: String, value: Double)? {
        var best: String?
        var current = ""
        func flush() {
            if isValidRun(current) {
                if best == nil || current.count > best!.count { best = current }
            }
            current = ""
        }
        for ch in word {
            if ch.isNumber || ch == "." || ch == "," {
                current.append(ch)
            } else {
                flush()
            }
        }
        flush()
        guard var run = best else { return nil }
        // Buang pemisah menggantung di ujung ("88," -> "88").
        while let last = run.last, last == "." || last == "," { run.removeLast() }
        guard isValidRun(run) else { return nil }
        let normalized = run.replacingOccurrences(of: ",", with: ".")
        guard let value = Double(normalized), value.isFinite else { return nil }
        return (run, value)
    }

    private static func isValidRun(_ s: String) -> Bool {
        guard s.contains(where: { $0.isNumber }) else { return false }
        let separators = s.filter { $0 == "." || $0 == "," }
        guard separators.count <= 1 else { return false }
        guard let first = s.first, let last = s.last,
              first.isNumber, last.isNumber else { return false }
        return true
    }

    // MARK: Baris + cek AVG

    private static func reading(from tokens: [VisionToken], meanConfidence: Double) -> MeterReading? {
        // Kelompokkan token per baris (tengah-Y berdekatan), karena
        // Vision mengembalikan observasi per baris teks.
        let sorted = tokens.sorted { $0.box.midY > $1.box.midY }
        var rows: [[VisionToken]] = []
        for token in sorted {
            if var last = rows.last, abs(last[0].box.midY - token.box.midY) < 0.04 {
                last.append(token)
                rows[rows.count - 1] = last
            } else {
                rows.append([token])
            }
        }
        // Satu angka per baris: kalau satu baris punya beberapa angka
        // (mis. "1 88,52"), ambil token dengan kotak tertinggi (digit
        // display lebih besar dari label).
        struct Row { var tokens: [VisionToken]; var height: CGFloat; var midY: CGFloat }
        var numberedRows: [Row] = []
        for row in rows {
            guard let tallest = row.max(by: { $0.box.height < $1.box.height }) else { continue }
            numberedRows.append(Row(tokens: [tallest], height: tallest.box.height, midY: tallest.box.midY))
        }
        guard numberedRows.count >= 3 else { return nil }
        // Empat baris digit terbesar = tiga fasa + AVG. Baris kecil
        // (jam "19.47", label) tersingkir oleh tinggi ini. Coba juga
        // set kedua (baris 2-5) kalau set pertama gagal cek AVG.
        let byHeight = numberedRows.sorted { $0.height > $1.height }
        var candidateSets: [[Row]] = []
        if byHeight.count >= 4 { candidateSets.append(Array(byHeight[0..<4])) }
        if byHeight.count >= 5 { candidateSets.append(Array(byHeight[1..<5])) }
        if candidateSets.isEmpty { candidateSets.append(Array(byHeight[0..<3])) }

        var bestUnverified: MeterReading?
        for set in candidateSets {
            let ordered = set.sorted { $0.midY > $1.midY } // atas -> bawah
            let values = ordered.map { $0.tokens[0].value }
            let texts = ordered.map { $0.tokens[0].text }
            guard values.count >= 3 else { continue }
            let phases = Array(values[0..<3])
            let phaseTexts = Array(texts[0..<3])
            if values.count >= 4 {
                let avg = values[3]
                if let corrected = correctedPhases(phaseTexts: phaseTexts, phases: phases, avg: avg, avgText: texts[3]) {
                    return MeterReading(phases: corrected.values, phaseStrings: corrected.texts,
                                        avg: avg, avgString: MeterReading.displayString(avg),
                                        status: corrected.status,
                                        source: .vision, meanConfidence: meanConfidence)
                }
            }
            let unverified = MeterReading(phases: phases, phaseStrings: phaseTexts,
                                          avg: values.count >= 4 ? values[3] : nil,
                                          avgString: values.count >= 4 ? MeterReading.displayString(values[3]) : nil,
                                          status: .unverified, source: .vision, meanConfidence: meanConfidence)
            if bestUnverified == nil { bestUnverified = unverified }
        }
        return bestUnverified
    }

    /// Cek AVG; kalau tidak cocok, coba dulu perbaikan letak koma
    /// terkendala AVG, lalu tukar digit yang mudah tertukar sampai
    /// rata-ratanya cocok (satu posisi dulu, lalu dua).
    /// Internal (bukan private) supaya pembaca model memakai logika
    /// koreksi yang persis sama — satu perilaku untuk semua mesin.
    static func correctedPhases(phaseTexts: [String], phases: [Double], avg: Double, avgText: String)
    -> (values: [Double], texts: [String], status: MeterReading.Status)? {
        let mean = (phases[0] + phases[1] + phases[2]) / 3
        let tolerance = MeterReading.avgTolerance(phaseTexts: phaseTexts)
        if abs(mean - avg) <= tolerance {
            return (phases, phaseTexts, .matched)
        }
        if let repaired = commaRepair(phaseTexts: phaseTexts, avg: avg, avgText: avgText) {
            return (repaired.values, repaired.texts, .commaRepaired)
        }
        // AVG yang tidak masuk akal (baris Hz kartu tegangan, atau
        // pita label layar 3-baris) tidak boleh mengoreksi fasa:
        // kembalikan nil supaya fasa tampil apa adanya, belum
        // terverifikasi. Kasus sah (AVG benar, fasa salah satu digit)
        // selalu dalam 25% karena selisihnya cuma pembulatan.
        guard abs(mean - avg) <= 0.25 * max(abs(mean), abs(avg)) else { return nil }
        let variants = phaseTexts.map { digitVariants(of: $0) }
        // Satu posisi.
        for i in 0..<3 {
            for variant in variants[i] {
                var trial = phases
                trial[i] = variant.value
                if abs((trial[0] + trial[1] + trial[2]) / 3 - avg) <= tolerance {
                    var texts = phaseTexts
                    texts[i] = variant.text
                    return (trial, texts, .corrected)
                }
            }
        }
        // Dua posisi.
        for i in 0..<3 {
            for j in (i + 1)..<3 {
                for a in variants[i] {
                    for b in variants[j] {
                        var trial = phases
                        trial[i] = a.value
                        trial[j] = b.value
                        if abs((trial[0] + trial[1] + trial[2]) / 3 - avg) <= tolerance {
                            var texts = phaseTexts
                            texts[i] = a.text
                            texts[j] = b.text
                            return (trial, texts, .corrected)
                        }
                    }
                }
            }
        }
        return nil
    }

    /// Perbaikan letak koma terkendala AVG: untuk tiap baris, coba
    /// semua penempatan satu pemisah desimal dengan urutan digit yang
    /// dipertahankan (termasuk tanpa pemisah), lalu pilih kombinasi
    /// gabungan yang rata-ratanya cocok dengan AVG dalam toleransi
    /// pembulatan tampil meter. Di antara kombinasi yang cocok,
    /// pilih yang gerakannya paling kecil dari bacaan apa adanya.
    /// Gagal (nil) kalau tidak ada kombinasi yang cocok — digit yang
    /// hilang/rusak tidak bisa diperbaiki dari sini dan tetap tampil
    /// apa adanya untuk koreksi manual. Internal supaya dipakai
    /// bersama oleh koreksi semua mesin.
    static func commaRepair(phaseTexts: [String], avg: Double, avgText: String)
    -> (values: [Double], texts: [String])? {
        struct Candidate { var text: String; var value: Double; var move: Int }
        var perRow: [[Candidate]] = []
        for text in phaseTexts {
            let digits = text.filter { $0.isNumber }
            guard !digits.isEmpty else { return nil }
            // Posisi koma asal: jumlah digit sebelum pemisah; kalau
            // tak ada pemisah, posisi asal = ujung (bilangan bulat).
            let origin: Int
            if let sep = text.firstIndex(where: { $0 == "," || $0 == "." }) {
                origin = text[..<sep].filter { $0.isNumber }.count
            } else {
                origin = digits.count
            }
            let d = Array(digits)
            var candidates: [Candidate] = []
            for k in 0...d.count {
                var s = String(d[0..<k])
                if k < d.count { s += "," + String(d[k...]) }
                let normalized = s.replacingOccurrences(of: ",", with: ".")
                guard let value = Double(normalized), value.isFinite else { continue }
                candidates.append(Candidate(text: s, value: value, move: abs(k - origin)))
            }
            guard !candidates.isEmpty else { return nil }
            perRow.append(candidates)
        }
        guard perRow.count == 3 else { return nil }
        // Toleransi perbaikan: setengah satuan terakhir AVG ditambah
        // setengah satuan terakhir fasa (pembulatan tampil meter),
        // dibatasi toleransi cek AVG. Epsilon 1e-9 menjaga batas
        // yang persis sama (mis. selisih 0,1 pada toleransi 0,1)
        // tetap ditolak — batas yang ambigu lebih aman jatuh ke
        // koreksi manual daripada cocok secara kebetulan.
        let dAvg = MeterReading.decimals(of: avgText)
        let cap = MeterReading.avgTolerance(phaseTexts: phaseTexts)
        var best: (values: [Double], texts: [String], move: Int, diff: Double)?
        for a in perRow[0] {
            for b in perRow[1] {
                for c in perRow[2] {
                    let texts = [a.text, b.text, c.text]
                    let values = [a.value, b.value, c.value]
                    let mean = (values[0] + values[1] + values[2]) / 3
                    let diff = abs(mean - avg)
                    let dPhase = texts.map(MeterReading.decimals(of:)).max() ?? 2
                    let repairTol = min(cap, 0.5 * pow(10.0, Double(-dAvg)) + 0.5 * pow(10.0, Double(-dPhase)))
                    guard diff + 1e-9 < repairTol else { continue }
                    let move = a.move + b.move + c.move
                    if let current = best {
                        if move > current.move { continue }
                        if move == current.move, diff >= current.diff { continue }
                    }
                    best = (values, texts, move, diff)
                }
            }
        }
        guard let best else { return nil }
        return (best.values, best.texts)
    }

    /// Semua varian satu digit dari teks angka ("8852" -> "9852",
    /// "6852", dst.), pemisah desimal dipertahankan posisinya.
    /// Internal supaya dipakai bersama oleh koreksi semua mesin.
    static func digitVariants(of text: String) -> [(text: String, value: Double)] {
        let swaps: [Character: [Character]] = [
            "8": ["9", "6", "0"], "9": ["8", "3"], "6": ["8", "5", "0"],
            "5": ["6", "9"], "1": ["7"], "7": ["1"], "0": ["8", "6", "9"],
            "3": ["9", "8"], "2": ["3"],
        ]
        var out: [(text: String, value: Double)] = []
        let chars = Array(text)
        for (idx, ch) in chars.enumerated() {
            guard let alts = swaps[ch] else { continue }
            for alt in alts {
                var trial = chars
                trial[idx] = alt
                let trialText = String(trial)
                let normalized = trialText.replacingOccurrences(of: ",", with: ".")
                if let value = Double(normalized), value.isFinite {
                    out.append((trialText, value))
                }
            }
        }
        return out
    }
}

// MARK: - Olah gambar (salinan sementara saja; foto asli tak tersentuh)

enum MeterImagePrep {
    /// Render tegak (orientasi dinormalisasi) pada skala 1:1.
    static func uprightCGImage(_ image: UIImage) -> CGImage? {
        guard let cg = image.cgImage else { return nil }
        if image.imageOrientation == .up { return cg }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: image.size, format: format)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: image.size))
        }.cgImage
    }

    /// Crop longgar ke wilayah bingkai pandu (fraksi dari gambar tegak).
    /// Sengaja longgar: pemilih baris Vision mentolerir konten lebih.
    static func cropLoose(_ cg: CGImage) -> CGImage? {
        let rect = CGRect(x: 0.07, y: 0.26, width: 0.86, height: 0.48)
        let w = CGFloat(cg.width), h = CGFloat(cg.height)
        let r = CGRect(x: rect.minX * w, y: rect.minY * h,
                       width: rect.width * w, height: rect.height * h).integral
        return cg.cropping(to: r)
    }

    static func jpegData(_ cgImage: CGImage, quality: CGFloat = 0.85) -> Data? {
        UIImage(cgImage: cgImage).jpegData(compressionQuality: quality)
    }
}

// MARK: - Kamera (burst + bingkai pandu)

/// Pegangan sesi kamera untuk pratinjau + burst. Sesi dibangun di
/// antrean latar dan dimatikan saat tampilan pergi, jadi kamera tidak
/// pernah menyala setelah sheet ditutup (pola QRScannerView).
final class MeterCameraHandle: NSObject, ObservableObject {
    private var session: AVCaptureSession?
    private var photoOutput: AVCapturePhotoOutput?
    private var device: AVCaptureDevice?
    private weak var previewView: MeterPreviewView?
    private var previewSessionPending = false

    private var framesWanted = 0
    private var framesAttempted = 0
    private var framesGot = 0
    private var frameHandler: ((CGImage) -> Void)?
    private var doneHandler: (() -> Void)?

    var onReady: (() -> Void)?
    var onError: (() -> Void)?

    func attachPreview(_ view: MeterPreviewView) {
        previewView = view
        if let session {
            view.bind(session: session)
        } else {
            previewSessionPending = true
        }
    }

    func start() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
                  let input = try? AVCaptureDeviceInput(device: device) else {
                DispatchQueue.main.async { [weak self] in self?.onError?() }
                return
            }
            let session = AVCaptureSession()
            session.beginConfiguration()
            session.sessionPreset = .photo
            guard session.canAddInput(input) else {
                session.commitConfiguration()
                DispatchQueue.main.async { [weak self] in self?.onError?() }
                return
            }
            session.addInput(input)
            let output = AVCapturePhotoOutput()
            guard session.canAddOutput(output) else {
                session.commitConfiguration()
                DispatchQueue.main.async { [weak self] in self?.onError?() }
                return
            }
            session.addOutput(output)
            session.commitConfiguration()
            self.device = device
            self.session = session
            self.photoOutput = output
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if self.previewSessionPending {
                    self.previewView?.bind(session: session)
                    self.previewSessionPending = false
                }
                self.onReady?()
            }
            session.startRunning()
        }
    }

    func stop() {
        let session = self.session
        let device = self.device
        DispatchQueue.global(qos: .userInitiated).async {
            if let device { Self.restoreAutoModes(device: device) }
            session?.stopRunning()
        }
    }

    func setTorch(_ on: Bool) {
        guard let device, device.hasTorch else { return }
        do {
            try device.lockForConfiguration()
            device.torchMode = on ? .on : .off
            device.unlockForConfiguration()
        } catch {
            // Senter tidak tersedia; pemotretan tetap jalan.
        }
    }

    /// Jepret `count` frame beruntun; tiap frame yang jadi dikirim ke
    /// onFrame. Display yang angkanya berubah tiap detik hampir pasti
    /// punya frame bersih di antara burst-nya.
    func captureBurst(count: Int, onFrame: @escaping (CGImage) -> Void, onDone: @escaping () -> Void) {
        guard let output = photoOutput, framesWanted == 0 else { return }
        framesWanted = count
        framesAttempted = 0
        framesGot = 0
        frameHandler = onFrame
        doneHandler = onDone
        // Kunci fokus + exposure sebelum burst supaya kelima frame
        // memakai setelan yang sama: tanpa kunci, AF/AE bisa berburu
        // antar-frame di display LCD yang berkedip/ghosting dan tiap
        // frame dapat kecerahan/fokus berbeda.
        lockExposureAndFocus { [weak self] in
            guard let self else { return }
            self.captureNext(output: output)
        }
    }

    /// Kunci fokus + exposure perangkat (kalau didukung), lalu panggil
    /// completion di main. Gagal mengunci bukan kegagalan burst:
    /// jepretan tetap jalan dengan setelan yang sedang berjalan.
    private func lockExposureAndFocus(completion: @escaping () -> Void) {
        guard let device else { completion(); return }
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try device.lockForConfiguration()
                if device.isExposureModeSupported(.locked) { device.exposureMode = .locked }
                if device.isFocusModeSupported(.locked) { device.focusMode = .locked }
                device.unlockForConfiguration()
            } catch {
                // Perangkat sedang dipakai konfigurasi lain; lanjut
                // tanpa kunci, burst tidak boleh gagal karenanya.
            }
            DispatchQueue.main.async { completion() }
        }
    }

    /// Kembalikan AF/AE kontinu saat sesi berhenti, supaya sesi
    /// berikutnya mulai dari konvergensi segar, bukan setelan lama
    /// yang terkunci dari sesi sebelumnya.
    private static func restoreAutoModes(device: AVCaptureDevice) {
        do {
            try device.lockForConfiguration()
            if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
            if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }
            device.unlockForConfiguration()
        } catch {
            // Sesi sudah berhenti; tidak ada yang perlu dipulihkan.
        }
    }

    private func captureNext(output: AVCapturePhotoOutput) {
        let settings = AVCapturePhotoSettings()
        settings.flashMode = .off
        output.capturePhoto(with: settings, delegate: self)
    }

    private func finishIfDone(output: AVCapturePhotoOutput) {
        // Berhenti begitu kuota jepretan habis — termasuk yang gagal
        // jadi — supaya burst yang semua framenya gagal tidak
        // mengulang tanpa henti.
        if framesGot >= framesWanted || framesAttempted >= framesWanted {
            framesWanted = 0
            let done = doneHandler
            doneHandler = nil
            frameHandler = nil
            done?()
        } else {
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.25) { [weak self] in
                self?.captureNext(output: output)
            }
        }
    }
}

extension MeterCameraHandle: AVCapturePhotoCaptureDelegate {
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        framesAttempted += 1
        defer { finishIfDone(output: output) }
        guard error == nil,
              let data = photo.fileDataRepresentation(),
              let image = UIImage(data: data),
              let cg = MeterImagePrep.uprightCGImage(image) else { return }
        framesGot += 1
        frameHandler?(cg)
    }
}

/// Pratinjau kamera: layer-nya adalah AVCaptureVideoPreviewLayer.
// Sengaja BUKAN private: MeterCameraHandle.attachPreview (internal)
// memakai tipe ini sebagai parameter, dan Swift melarang method
// internal memakai tipe private (gagal compile v1.2.69).
final class MeterPreviewView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    private var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }

    func bind(session: AVCaptureSession) {
        previewLayer.session = session
        previewLayer.videoGravity = .resizeAspectFill
    }
}

private struct MeterCameraPreview: UIViewRepresentable {
    var handle: MeterCameraHandle

    func makeUIView(context: Context) -> MeterPreviewView {
        let view = MeterPreviewView()
        handle.attachPreview(view)
        return view
    }

    func updateUIView(_ view: MeterPreviewView, context: Context) {}
}

// MARK: - Alur foto -> konfirmasi -> isi

private enum MeterFlowStep {
    case camera
    case reading
    case confirm(reading: MeterReading, preview: UIImage, cropData: Data?)
    case failed(message: String)
}

struct MeterOCRFlowView: View {
    var card: MeterCardRef
    var settings: BrowserSettings
    /// Foto yang sudah jadi (dari Site Photo halaman): kalau ada,
    /// kamera tidak dibuka — foto ini langsung dibaca.
    var initialImage: UIImage? = nil
    var onFinish: ([String]?) -> Void

    @StateObject private var camera = MeterCameraHandle()
    @State private var cameraStatus: CameraStatus = .checking
    @State private var torchOn = false
    @State private var step: MeterFlowStep = .camera
    @State private var pickerItem: PhotosPickerItem?
    @State private var initialStarted = false

    private enum CameraStatus { case checking, denied, unavailable, ready }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            switch cameraStatus {
            case .ready:
                MeterCameraPreview(handle: camera).ignoresSafeArea()
                guideFrame
            case .denied:
                permissionDeniedView
            case .unavailable:
                unavailableView
            case .checking:
                ProgressView().tint(.white)
            }
            if case .reading = step {
                Color.black.opacity(0.45).ignoresSafeArea()
                VStack(spacing: 12) {
                    ProgressView().tint(.white)
                    Text("Membaca display…").foregroundStyle(.white).font(.subheadline)
                }
            }
            VStack {
                headerBar
                Spacer()
                if cameraStatus == .ready, case .camera = step {
                    captureControls
                }
                if case .failed(let message) = step {
                    Text(message)
                        .font(.subheadline).foregroundStyle(.white)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(Color.black.opacity(0.6), in: Capsule())
                        .padding(.bottom, 12)
                }
            }
        }
        .onAppear {
            if initialImage != nil {
                // Foto Site Photo: baca langsung, kamera tak dibuka.
                if !initialStarted {
                    initialStarted = true
                    if let initialImage { startFromImage(initialImage) }
                }
            } else {
                checkPermission()
            }
        }
        .onDisappear { camera.stop() }
        .sheet(item: $confirmSheet) { sheet in
            MeterConfirmView(
                cardTitle: card.title,
                reading: sheet.reading,
                preview: sheet.preview,
                cropData: sheet.cropData,
                settings: settings,
                onFill: { values in onFinish(values) },
                onCancel: { onFinish(nil) }
            )
            // Sheet tidak boleh di-swipe-tutup: penutup tanpa callback
            // akan membuat tombol halaman terkunci selamanya.
            .interactiveDismissDisabled()
        }
        .onChange(of: pickerItem) { _ in loadPickedPhoto() }
    }

    // MARK: Tampilan

    private var headerBar: some View {
        HStack {
            Button("Batal") { onFinish(nil) }
                .foregroundStyle(.white)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(Color.black.opacity(0.45), in: Capsule())
            Spacer()
            Text("Baca Meter")
                .font(.headline).foregroundStyle(.white)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(Color.black.opacity(0.45), in: Capsule())
            Spacer()
            Button { torchOn.toggle(); camera.setTorch(torchOn) } label: {
                Image(systemName: torchOn ? "bolt.fill" : "bolt.slash.fill")
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(Color.black.opacity(0.45), in: Circle())
            }
            .opacity(cameraStatus == .ready ? 1 : 0)
            .disabled(cameraStatus != .ready)
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    /// Bingkai pandu: display masuk ke dalam kotak ini. Crop longgar
    /// di kode memakai wilayah yang sama secara kasar.
    private var guideFrame: some View {
        ZStack {
            Color.black.opacity(0.45)
                .mask {
                    Rectangle()
                        .overlay {
                            RoundedRectangle(cornerRadius: 18)
                                .frame(width: 320, height: 190)
                                .blendMode(.destinationOut)
                        }
                        .compositingGroup()
                }
            RoundedRectangle(cornerRadius: 18)
                .stroke(Color.white, lineWidth: 2)
                .frame(width: 320, height: 190)
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }

    private var captureControls: some View {
        VStack(spacing: 12) {
            Text("Posisikan display di dalam kotak, tahan HP tetap stabil, nyalakan lampu ruangan, lalu jepret. Fokus & pencahayaan dikunci saat jepret; diambil 5 foto — yang paling bersih yang dibaca.")
                .font(.subheadline).foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(Color.black.opacity(0.45), in: Capsule())
            HStack(spacing: 20) {
                PhotosPicker(selection: $pickerItem, matching: .images) {
                    Label("Pilih Foto", systemImage: "photo")
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .background(Color.black.opacity(0.45), in: Capsule())
                }
                Button(action: startBurst) {
                    Circle()
                        .fill(Color.white)
                        .frame(width: 68, height: 68)
                        .overlay(Circle().stroke(Color.black.opacity(0.2), lineWidth: 2))
                }
                .accessibilityLabel("Jepret display meter")
                Color.clear.frame(width: 44, height: 44)
            }
            .padding(.bottom, 28)
        }
    }

    private var permissionDeniedView: some View {
        VStack(spacing: 14) {
            Image(systemName: "camera.fill").font(.largeTitle).foregroundStyle(.white)
            Text("Akses kamera ditolak.")
                .font(.headline).foregroundStyle(.white)
            Text("Aktifkan di Pengaturan → app ini → Kamera untuk membaca display meter.")
                .font(.subheadline).foregroundStyle(.white.opacity(0.8))
                .multilineTextAlignment(.center)
            Button("Buka Pengaturan") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(32)
    }

    private var unavailableView: some View {
        VStack(spacing: 14) {
            Image(systemName: "camera.fill").font(.largeTitle).foregroundStyle(.white)
            Text("Kamera tidak tersedia di perangkat ini.")
                .font(.headline).foregroundStyle(.white)
                .multilineTextAlignment(.center)
        }
        .padding(32)
    }

    // MARK: Sheet konfirmasi (dibungkus Identifiable)

    private struct ConfirmSheet: Identifiable {
        var id = UUID()
        var reading: MeterReading
        var preview: UIImage
        var cropData: Data?
    }

    @State private var confirmSheet: ConfirmSheet?

    // MARK: Logika

    /// Baca satu foto yang sudah jadi (Site Photo / galeri): jalurnya
    /// sama dengan burst — crop longgar + Vision + cek AVG — hanya
    /// satu frame, tanpa kamera.
    private func startFromImage(_ image: UIImage) {
        step = .reading
        guard let cg = MeterImagePrep.uprightCGImage(image) else {
            step = .failed(message: "Foto tidak bisa dibaca. Coba foto lain.")
            return
        }
        evaluate(frames: [cg])
    }

    private func checkPermission() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            cameraStatus = .ready
            camera.onReady = {}
            camera.onError = { cameraStatus = .unavailable }
            camera.start()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                Task { @MainActor in
                    if granted {
                        cameraStatus = .ready
                        camera.onError = { cameraStatus = .unavailable }
                        camera.start()
                    } else {
                        cameraStatus = .denied
                    }
                }
            }
        case .denied, .restricted:
            cameraStatus = .denied
        @unknown default:
            cameraStatus = .denied
        }
    }

    private func startBurst() {
        guard case .camera = step else { return }
        step = .reading
        var frames: [CGImage] = []
        camera.captureBurst(count: 5, onFrame: { cg in
            frames.append(cg)
        }, onDone: {
            evaluate(frames: frames)
        })
    }

    private func loadPickedPhoto() {
        guard let item = pickerItem else { return }
        pickerItem = nil
        step = .reading
        Task {
            guard let data = try? await item.loadTransferable(type: Data.self),
                  let image = UIImage(data: data),
                  let cg = MeterImagePrep.uprightCGImage(image) else {
                await MainActor.run { step = .failed(message: "Foto tidak bisa dibaca. Coba foto lain.") }
                return
            }
            evaluate(frames: [cg])
        }
    }

    /// Nilai tiap frame dengan dua mesin: model 7-segmen (utama,
    /// dari foto utuh — parser menemukan display-nya sendiri) dan
    /// Vision (pendapat kedua, dari crop longgar). Di tiap mesin
    /// diambil frame skor tertinggi (lolos cek AVG dulu, lalu
    /// keyakinan); antar-mesin, prioritasnya: model yang lolos AVG >
    /// Vision yang lolos AVG > model apa pun > Vision apa pun.
    /// Pengaturan `meterUseModel` mematikan mesin model (Vision saja).
    private func evaluate(frames: [CGImage]) {
        let useModel = settings.meterUseModel
        Task.detached(priority: .userInitiated) {
            let modelReader = CoreMLMeterReader()
            let visionReader = VisionMeterReader()
            typealias Candidate = (reading: MeterReading, preview: UIImage, cropData: Data?)
            var bestModel: Candidate?
            var bestModelScore = -1.0
            var bestVision: Candidate?
            var bestVisionScore = -1.0
            func score(_ reading: MeterReading) -> Double {
                let base = reading.avgChecked ? 100 : (reading.status == .corrected ? 70 : 30)
                return Double(base) + reading.meanConfidence
            }
            for frame in frames {
                if useModel, let result = modelReader.readFull(image: frame) {
                    let s = score(result.reading)
                    if s > bestModelScore {
                        bestModelScore = s
                        bestModel = (result.reading, UIImage(cgImage: result.displayCrop),
                                     MeterImagePrep.jpegData(result.displayCrop))
                    }
                }
                let cropped = MeterImagePrep.cropLoose(frame) ?? frame
                if let reading = visionReader.read(image: cropped) {
                    let s = score(reading)
                    if s > bestVisionScore {
                        bestVisionScore = s
                        bestVision = (reading, UIImage(cgImage: cropped),
                                      MeterImagePrep.jpegData(cropped))
                    }
                }
            }
            let best: Candidate?
            if let m = bestModel, m.reading.avgChecked {
                best = m
            } else if let v = bestVision, v.reading.avgChecked {
                best = v
            } else if let m = bestModel {
                best = m
            } else {
                best = bestVision
            }
            await MainActor.run {
                if let best {
                    // Aturan tampil per jenis kartu (tegangan: 3 digit;
                    // arus: tanpa nol depan) diterapkan di sini, sekali
                    // untuk semua mesin, sebelum layar konfirmasi.
                    let reading = best.reading.normalized(isVoltage: MeterReading.isVoltageTitle(card.title))
                    step = .confirm(reading: reading, preview: best.preview, cropData: best.cropData)
                    confirmSheet = ConfirmSheet(reading: reading, preview: best.preview, cropData: best.cropData)
                } else {
                    step = .failed(message: "Tidak ada angka yang terbaca. Dekatkan display, terangi, lalu coba lagi.")
                }
            }
        }
    }
}

// MARK: - Layar konfirmasi (AVG hanya ditampilkan, tidak diisi)

private struct MeterConfirmView: View {
    var cardTitle: String
    var reading: MeterReading
    var preview: UIImage
    var cropData: Data?
    var settings: BrowserSettings
    var onFill: ([String]) -> Void
    var onCancel: () -> Void

    @State private var fields: [String]
    @State private var aiState: AIState = .idle
    @State private var currentReading: MeterReading
    @State private var aiError = ""

    private enum AIState { case idle, loading, done }

    init(cardTitle: String, reading: MeterReading, preview: UIImage, cropData: Data?,
         settings: BrowserSettings, onFill: @escaping ([String]) -> Void, onCancel: @escaping () -> Void) {
        self.cardTitle = cardTitle
        self.reading = reading
        self.preview = preview
        self.cropData = cropData
        self.settings = settings
        self.onFill = onFill
        self.onCancel = onCancel
        _fields = State(initialValue: reading.phaseStrings)
        _currentReading = State(initialValue: reading)
    }

    private var fieldsValid: Bool {
        fields.count == 3 && fields.allSatisfy { MeterReading.parseDisplayString($0) != nil }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Image(uiImage: preview)
                        .resizable()
                        .scaledToFit()
                        .cornerRadius(10)
                    Text("Periksa dulu angkanya sebelum diisi. AVG di bawah hanya untuk pencocokan — tidak akan diisi ke form.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("Fasa (A / B / C)") {
                    ForEach(0..<3, id: \.self) { i in
                        HStack {
                            Text(["Fasa A", "Fasa B", "Fasa C"][i])
                            Spacer()
                            TextField("0,00", text: $fields[i])
                                .keyboardType(.decimalPad)
                                .multilineTextAlignment(.trailing)
                                .frame(width: 120)
                        }
                    }
                }
                Section("Pemeriksaan AVG") {
                    HStack {
                        Text("Dibaca oleh")
                        Spacer()
                        Text(currentReading.source.label)
                            .foregroundStyle(.secondary)
                    }
                    if currentReading.source == .ai, let usage = currentReading.aiUsage, usage.hasData {
                        HStack {
                            Text("Token AI")
                            Spacer()
                            Text(aiUsageCaption(usage))
                                .foregroundStyle(.secondary)
                        }
                    }
                    HStack {
                        Text("AVG terbaca")
                        Spacer()
                        Text(currentReading.avgString ?? "-")
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("Rata-rata 3 fasa")
                        Spacer()
                        let mean = fields.compactMap { MeterReading.parseDisplayString($0) }
                        Text(mean.count == 3 ? MeterReading.displayString((mean[0] + mean[1] + mean[2]) / 3) : "-")
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("Status")
                        Spacer()
                        Text(statusText)
                            .foregroundStyle(statusColor)
                    }
                }
                if currentReading.source != .ai {
                    Section("Bacaan meragukan?") {
                        Button("Coba baca pakai AI") { runAIFallback() }
                            .disabled(aiState == .loading)
                        if aiState == .loading {
                            HStack { ProgressView(); Text("Mengirim potongan display ke AI…") }
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        if !aiError.isEmpty {
                            Text(aiError).font(.footnote).foregroundStyle(.red)
                        }
                        Text("Hanya potongan display yang dikirim, dan hanya kalau tombol ini ditekan. Memakai provider + kunci AI dari Pengaturan.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                Section {
                    Button("Isi ke Form") { onFill(fields) }
                        .disabled(!fieldsValid)
                    Button("Batal", role: .cancel) { onCancel() }
                }
            }
            .navigationTitle("Konfirmasi Meter")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private var statusText: String {
        switch currentReading.status {
        case .matched: return "Cocok dengan AVG ✓"
        case .corrected: return "Cocok setelah koreksi digit ⚠"
        case .commaRepaired: return "Cocok setelah perbaikan koma ⚠"
        case .unverified: return "Tidak cocok / belum terverifikasi ⚠"
        }
    }

    private var statusColor: Color {
        switch currentReading.status {
        case .matched: return .green
        case .corrected: return .orange
        case .commaRepaired: return .orange
        case .unverified: return .orange
        }
    }

    /// Baris token di sheet konfirmasi: total + rincian masuk/keluar,
    /// plus token berpikir kalau provider melaporkannya (Gemini).
    private func aiUsageCaption(_ usage: AIUsage) -> String {
        var text = "\(AIUsage.formatted(usage.totalTokens)) token (↑ \(AIUsage.formatted(usage.inputTokens)) · ↓ \(AIUsage.formatted(usage.outputTokens)))"
        if usage.reasoningTokens > 0 {
            text += " · berpikir \(AIUsage.formatted(usage.reasoningTokens))"
        }
        return text
    }

    private func runAIFallback() {
        guard let data = cropData else {
            aiError = "Tidak ada potongan gambar untuk dikirim."
            return
        }
        aiState = .loading
        aiError = ""
        Task {
            let result = await MeterAIFallback.read(imageData: data, settings: settings)
            await MainActor.run {
                aiState = .done
                switch result {
                case .success(let reading):
                    let normalized = reading.normalized(isVoltage: MeterReading.isVoltageTitle(cardTitle))
                    currentReading = normalized
                    fields = normalized.phaseStrings
                case .needsSetup(let message):
                    aiError = message
                case .failure(let message):
                    aiError = message
                }
            }
        }
    }
}

// MARK: - Fallback AI (hanya atas ketukan tombol, foto tidak keluar sendiri)

enum MeterAIFallback {
    enum Outcome {
        case success(MeterReading)
        case needsSetup(String)
        case failure(String)
    }

    /// Satu pertanyaan vision ke provider AI pengguna. Kunci tidak
    /// pernah ditulis ke log; gambar yang dikirim hanya potongan
    /// display yang di-crop.
    static func read(imageData: Data, settings: BrowserSettings) async -> Outcome {
        let provider = AIProvider(rawValue: settings.aiProvider) ?? .gemini
        if provider == .meta {
            return .needsSetup("Muse tidak punya API: pilih Gemini, ChatGPT, atau Claude di Pengaturan → AI dulu, lalu coba lagi.")
        }
        let model = settings.aiModels[provider.rawValue] ?? provider.defaultModel
        let apiKey = KeychainHelper.load(account: provider.rawValue) ?? ""
        if provider.needsKey && apiKey.isEmpty {
            return .needsSetup("API key \(provider.displayName) belum diisi — isinya di Pengaturan → AI (tersimpan di Keychain).")
        }
        if provider == .custom && settings.aiCustomEndpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .needsSetup("Endpoint Custom belum diisi di Pengaturan → AI.")
        }
        let attachment = AIAttachment.fromPickedData(fileName: "display.jpg", data: imageData)
        let question = """
        Baca display meter listrik di foto ini. Display menunjukkan 4 baris angka: 3 nilai fasa (baris 1-3) dan 1 nilai AVG (baris 4). \
        Kembalikan HANYA JSON ini, tanpa teks lain: {"rows": [nilai1, nilai2, nilai3, nilaiAVG]}. \
        Angka desimal pakai titik (contoh 88.52). Jangan sertakan satuan. Kalau ada baris yang tidak terbaca, isi null untuk baris itu.
        """
        let text = await askOneShot(provider: provider, model: model, apiKey: apiKey,
                                    endpoint: settings.aiCustomEndpoint,
                                    attachment: attachment, question: question)
        guard let rows = parseRows(from: text.text), rows.count == 4 else {
            return .failure("AI tidak mengembalikan 4 baris angka. Periksa lagi fotonya atau edit manual.")
        }
        let phases = [rows[0], rows[1], rows[2]].compactMap { $0 }
        guard phases.count == 3 else {
            return .failure("Ada baris fasa yang tidak terbaca AI. Edit manual nilainya.")
        }
        return .success(MeterReading.validate(phases: phases, avg: rows[3], source: .ai, confidence: 0, aiUsage: text.usage))
    }

    private static func askOneShot(provider: AIProvider, model: String, apiKey: String, endpoint: String,
                                   attachment: AIAttachment, question: String) async -> (text: String, usage: AIUsage?) {
        await withCheckedContinuation { (continuation: CheckedContinuation<(String, AIUsage?), Never>) in
            var accumulated = ""
            var capturedUsage: AIUsage?
            var resumed = false
            let task = AIClient.askChat(
                provider: provider, model: model, apiKey: apiKey, endpoint: endpoint,
                attachment: attachment,
                messages: [(role: "user", text: question)],
                systemPrompt: "Kamu pembaca display meter. Jawab HANYA dengan JSON yang diminta, tanpa penjelasan.",
                onToken: { accumulated += $0 },
                onDone: { doneText in
                    guard !resumed else { return }
                    resumed = true
                    continuation.resume(returning: (accumulated.isEmpty ? (doneText ?? "") : accumulated, capturedUsage))
                },
                onUsage: { capturedUsage = $0 }
            )
            // askChat mengembalikan Task tak terstruktur: melepas
            // referensinya tidak membatalkannya, jadi streaming
            // tetap jalan sampai onDone dipanggil.
            _ = task
        }
    }

    /// Ambil objek JSON pertama dari jawaban (toleran terhadap pagar
    /// kode markdown), terima angka maupun string angka.
    private static func parseRows(from text: String) -> [Double?]? {
        guard let start = text.firstIndex(of: "{"),
              let end = text.lastIndex(of: "}") else { return nil }
        let jsonText = String(text[start...end])
        guard let data = jsonText.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        func number(_ v: Any?) -> Double? {
            guard let v else { return nil }
            if let n = v as? NSNumber { return n.doubleValue }
            if let s = v as? String { return MeterReading.parseDisplayString(s) }
            return nil
        }
        if let rows = obj["rows"] as? [Any], rows.count == 4 {
            return rows.map { number($0) }
        }
        if let phases = obj["phases"] as? [Any], phases.count == 3 {
            var out = phases.map { number($0) }
            out.append(number(obj["avg"]))
            return out
        }
        return nil
    }
}

// MARK: - Penyaji alur + callback JS

enum MeterOCRFlow {
    private static var presenting = false

    /// Tampilkan alur baca meter di atas tab ini. Callback JS selalu
    /// dipanggil (isi atau selesai-batal) supaya tombol di halaman
    /// kembali aktif. `initialImage` diisi kalau halaman mengirim
    /// foto Site Photo yang sudah diunggah — kamera tidak dibuka.
    static func present(webView: WKWebView, card: MeterCardRef, settings: BrowserSettings, initialImage: UIImage? = nil) {
        guard !presenting else { return }
        presenting = true
        var top = webView.window?.rootViewController
        if top == nil {
            top = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap { $0.windows }
                .first { $0.isKeyWindow }?.rootViewController
        }
        while let presented = top?.presentedViewController { top = presented }
        guard let presenter = top else {
            presenting = false
            return
        }
        var host: UIHostingController<MeterOCRFlowView>!
        let view = MeterOCRFlowView(card: card, settings: settings, initialImage: initialImage) { values in
            presenting = false
            if let values {
                webView.evaluateJavaScript(fillScript(card: card, values: values), completionHandler: nil)
            } else {
                webView.evaluateJavaScript(doneScript(card: card), completionHandler: nil)
            }
            // dismiss() pada host HANYA menutup VC yang di-present
            // oleh host — yaitu sheet konfirmasi — bukan host itu
            // sendiri. Jadi kalau sheet masih tampil (ketukan "Isi
            // ke Form"/"Batal" dari sheet), tutup sheet dulu, lalu
            // host di completion-nya; kalau tidak ada sheet, tutup
            // host langsung. Tanpa rantai ini, layar hitam spinner
            // tertinggal selamanya setelah isi form (bug 2026-12-11).
            if host.presentedViewController != nil {
                host.dismiss(animated: true) { host.dismiss(animated: true) }
            } else {
                host.dismiss(animated: true)
            }
        }
        host = UIHostingController(rootView: view)
        host.modalPresentationStyle = .fullScreen
        presenter.present(host, animated: true)
    }

    /// Decode gambar dari data URL (data:image/jpeg;base64,...)
    /// yang dikirim halaman untuk foto Site Photo yang sudah
    /// diunggah. Gagal decode -> nil, pemanggil jatuh ke kamera.
    static func image(fromDataURL dataURL: String) -> UIImage? {
        guard let comma = dataURL.firstIndex(of: ",") else { return nil }
        let base64 = String(dataURL[dataURL.index(after: comma)...])
        guard let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters),
              let image = UIImage(data: data) else { return nil }
        return image
    }

    private static func fillScript(card: MeterCardRef, values: [String]) -> String {
        let args = values.map(jsStringLiteral).joined(separator: ",")
        return "window.__mjrMeterFill && window.__mjrMeterFill(\(jsStringLiteral(card.itemId)), \(card.cardIndex), [\(args)]);"
    }

    private static func doneScript(card: MeterCardRef) -> String {
        "window.__mjrMeterDone && window.__mjrMeterDone(\(jsStringLiteral(card.itemId)), \(card.cardIndex));"
    }

    /// Literal string JS yang aman (JSON): menangani kutip, backslash,
    /// dan baris baru pada id/titel kartu.
    private static func jsStringLiteral(_ s: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [s]),
              var text = String(data: data, encoding: .utf8) else {
            return "\"\""
        }
        text.removeFirst()
        text.removeLast()
        return text
    }
}
