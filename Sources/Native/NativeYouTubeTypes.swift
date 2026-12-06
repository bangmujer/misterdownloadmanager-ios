import Foundation

// Tipe-tipe yang dibutuhkan YouTubeExtraction di target Mac native.
// Disalin verbatim dari app iOS (Sources/Browser/VideoGrabber.swift
// dan Sources/Browser/MediaDetector.swift) — kedua file itu tidak bisa
// diikutkan utuh karena mengimpor WebKit/UIKit, sementara tipe-tipe ini
// murni Foundation. Kalau definisi aslinya berubah, salinan ini wajib
// ikut diperbarui.
struct GrabbedMedia: Identifiable, Hashable {
    var id = UUID()
    var url: String
    var kind: Kind
    var label: String
    var thumbURL: String? = nil
    /// Paired audio URL for split video+audio items (YouTube adaptive
    /// formats): the sheet downloads both and muxes them into one
    /// file. Nil for single-file items.
    var audioURL: String? = nil
    /// Page-supplied title (YouTube video title) for a readable file
    /// name. Nil when the page gave none.
    var videoTitle: String? = nil
    var isBlob: Bool { url.hasPrefix("blob:") }
    enum Kind { case video, playlist, image, audio, dash, youtube }
}

enum MediaDetector {
    enum YouTubeFormat {
        static let videoLabels: [String: String] = [
            "18": "360p", "22": "720p", "37": "1080p", "38": "3072p",
            "133": "240p", "134": "360p", "135": "480p", "136": "720p", "137": "1080p",
            "160": "144p", "264": "1440p", "266": "2160p", "298": "720p", "299": "1080p",
            "43": "360p", "44": "480p", "45": "720p", "46": "1080p",
            "242": "240p", "243": "360p", "244": "480p", "247": "720p", "248": "1080p",
            "271": "1440p", "272": "2160p", "278": "144p",
            "302": "720p", "303": "1080p", "308": "1440p", "313": "2160p", "315": "2160p",
            "330": "144p", "331": "240p", "332": "360p", "333": "480p", "334": "720p",
            "335": "1080p", "336": "1440p", "337": "2160p",
            "394": "144p", "395": "240p", "396": "360p", "397": "480p", "398": "720p",
            "399": "720p", "400": "1080p", "401": "1080p", "402": "1440p", "403": "1440p",
            "404": "2160p", "405": "2160p",
        ]
        static let audioRanks: [String: Int] = [
            "141": 0, "140": 1, "251": 2, "250": 3, "172": 4,
            "171": 5, "139": 6, "249": 7, "256": 8, "258": 9,
        ]

        static func videoLabel(itag: String, mime: String) -> String? {
            guard mime.hasPrefix("video/") else { return nil }
            return videoLabels[itag]
        }
    }
}

// Log diagnostik app native (versi iOS menulis ke DiagnosticLog;
// di sini cukup ke Console).
func MJRLog(_ message: String) {
    print("[MJR] \(message)")
}
