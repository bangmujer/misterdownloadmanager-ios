import Foundation

// Aturan auto-capture untuk ekstensi upstream (pesan {rules: true}).
// Bentuk balasan sama persis dengan yang dibaca ekstensi (background.js):
// {types, capture, captureOff, excludedSites, excludedAddresses, opened,
// minKb, torrents, magnets}. `types` = daftar bawaan upstream
// (DEFAULT_TYPES, 291 ekstensi) supaya file yang ditangkap sama seperti
// app upstream. Disimpan di native-rules.json; situs yang dikecualikan
// (showSite/hideSite/excludeSite/includeSite) mengubah excludedSites.
final class NativeRulesStore: @unchecked Sendable {
    // @unchecked Sendable: semua akses state (`rules`) dijaga `lock` (NSLock).
    static let shared = NativeRulesStore()

    struct Rules: Codable {
        var types: String
        var capture: Bool
        var captureOff: String
        var excludedSites: String
        var excludedAddresses: [String]
        var opened: Bool
        var minKb: Int
        var torrents: Bool
        var magnets: Bool
    }

    static let defaultTypes = "00* 3DM 3DS 3GP 3MF 7Z AAB AAC ABC ACE AFDESIGN AFPHOTO AI AIF AIFF APE APK APKM APKS APPIMAGE APPX APPXBUNDLE ARJ ARROW ARW ASF AU AVI AVRO AZW AZW3 BAK BAM BIN BLEND BZ BZ2 C4D CAB CAF CBR CBZ CCD CHD CKPT CPIO CR2 CR3 CRAM CSO DAE DAT DCM DDS DEB DFF DIVX DJVU DMG DNG DOC DOCX DSF DWG DXF EPS EPUB EXE EXR F3D F4V FASTA FASTQ FB2 FBX FEATHER FIG FITS FLAC FLATPAK FQ GCODE GCZ GEM GGML GGUF GLB GLTF GPKG GRIB GRIB2 GZ GZIP H5 HDF5 HDR IGES IGS IMG INDD IPA ISO ISZ JAR JOBLIB JSONL KERAS KRA LAS LAZ LLAMAFILE LWO LZ LZ4 LZH LZMA M2T M2TS M2V M4A M4B M4V MA MAT MAX MB MBTILES MDF MDS MID MIDI MKA MKV MLMODEL MOBI MOV MP3 MP4 MPA MPE MPEG MPG MSI MSIX MSIXBUNDLE MSP MSU MTS MXF NC NDJSON NEF NEMO NII NPY NPZ NRG NSP NSZ NUPKG OBJ ODP ODS ODT OGG OGM OGV ONNX OPUS ORC ORF OTF OVA OVF PAK PARQUET PB PBF PDF PICKLE PK3 PK4 PKG PKL PLJ PLY POTX PPS PPSX PPT PPTX PSB PSD PT PTH QCOW QCOW2 QT R0* R1* R2* R3* R4* R5* R6* R7* R8* R9* RA RAF RAR RDS RM RMVB RPM RTF RUN RVZ RW2 SAFETENSORS SEA SF2 SFZ SHP SIT SITX SKETCH SKP SLDASM SLDPRT SNAP SQLITE SQLITE3 STEP STL STP TAR TBZ TBZ2 TFLITE TGA TGZ TIF TIFF TLZ TORRENT TTA TTC TTF TXZ TZST UNITYPACKAGE USD USDA USDC USDZ VDB VDI VHD VHDX VMDK VOB VPK VSIX WAV WBFS WEBM WHL WIM WMA WMV WRL WTV WUA WV X3D XAPK XCF XCI XLS XLSB XLSM XLSX XZ Z Z0* ZIP ZIPX ZPR ZST ZTL"

    private var file: URL {
        NativeDownloadIntake.supportDir.appendingPathComponent("native-rules.json")
    }

    private let lock = NSLock()
    private var rules: Rules

    private init() {
        // `file` is a computed property on self — it cannot be read
        // before all stored properties are initialized. Build the URL
        // from the static support dir instead.
        let rulesURL = NativeDownloadIntake.supportDir.appendingPathComponent("native-rules.json")
        if let data = try? Data(contentsOf: rulesURL),
           let loaded = try? JSONDecoder().decode(Rules.self, from: data) {
            rules = loaded
        } else {
            rules = Rules(
                types: Self.defaultTypes, capture: true, captureOff: "",
                excludedSites: "", excludedAddresses: [], opened: false,
                minKb: 0, torrents: true, magnets: true)
        }
    }

    // Kamus balasan untuk pesan {rules: true} dari ekstensi.
    func dictionary() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        return [
            "ok": true,
            "types": rules.types,
            "capture": rules.capture,
            "captureOff": rules.captureOff,
            "excludedSites": rules.excludedSites,
            "excludedAddresses": rules.excludedAddresses,
            "opened": rules.opened,
            "minKb": rules.minKb,
            "torrents": rules.torrents,
            "magnets": rules.magnets,
        ]
    }

    // Apakah host ini dikecualikan (cocok persis atau subdomain, seperti
    // yang dilakukan ekstensi upstream)?
    func isExcluded(_ host: String) -> Bool {
        let clean = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !clean.isEmpty else { return false }
        lock.lock()
        defer { lock.unlock() }
        for pattern in rules.excludedSites.split(separator: " ").map(String.init) {
            if pattern.isEmpty { continue }
            if clean == pattern { return true }
            if !pattern.hasPrefix("*") && clean.hasSuffix("." + pattern) { return true }
            if pattern.hasPrefix("*.") && clean.hasSuffix(String(pattern.dropFirst())) { return true }
        }
        return false
    }

    // showSite/includeSite -> hapus dari pengecualian; hideSite/excludeSite
    // -> tambah ke pengecualian (daftar dipisah spasi, seperti upstream).
    @discardableResult
    func setSiteExcluded(_ host: String, excluded: Bool) -> Bool {
        let clean = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !clean.isEmpty, !clean.contains(" ") else { return false }
        lock.lock()
        defer { lock.unlock() }
        var sites = rules.excludedSites.split(separator: " ").map(String.init)
        if excluded {
            if !sites.contains(clean) { sites.append(clean) }
        } else {
            sites.removeAll { $0 == clean }
        }
        rules.excludedSites = sites.joined(separator: " ")
        saveLocked()
        return true
    }

    private func saveLocked() {
        try? FileManager.default.createDirectory(at: NativeDownloadIntake.supportDir, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(rules) else { return }
        try? data.write(to: file, options: [.atomic])
    }
}
