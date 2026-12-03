import AVFoundation
import AVKit
import SwiftUI
import UIKit

/// One playable file found by the library auto-scan.
struct MediaTrack: Identifiable, Equatable {
    enum Kind { case audio, video }
    let id: URL
    var url: URL { id }
    var title: String
    var kind: Kind
    var fileSize: Int64
    var modifiedAt: Date
    var artist: String?
}

/// The music + video player: a Spotify-style now-playing bar and
/// full player for audio, and the native Apple video player
/// (AVPlayerViewController) for video. One shared instance, owned
/// by ContentView and passed down as an environment object.
@MainActor
final class MediaPlayer: ObservableObject {
    static let audioExtensions: Set<String> = ["mp3", "m4a", "aac", "flac", "wav"]
    static let videoExtensions: Set<String> = ["mp4", "mov", "m4v"]

    enum RepeatMode { case off, all, one }

    @Published private(set) var tracks: [MediaTrack] = []
    @Published private(set) var current: MediaTrack?
    @Published private(set) var isPlaying = false
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var queue: [MediaTrack] = []
    @Published var showFullPlayer = false
    @Published var videoTrack: MediaTrack?
    /// Artwork for the track now playing: the video's first frame
    /// for a music video, the file's embedded cover for audio.
    @Published private(set) var currentArtwork: UIImage?
    @Published var shuffle = false
    @Published var repeatMode: RepeatMode = .off

    var audioTracks: [MediaTrack] { tracks.filter { $0.kind == .audio } }
    var videoTracks: [MediaTrack] { tracks.filter { $0.kind == .video } }
    /// Audio + video files, both playable as audio: a music video's
    /// soundtrack is a song. This is what the Musik segment lists —
    /// a library of downloaded music videos showed as empty before
    /// because only audio-only files were listed.
    var musicTracks: [MediaTrack] { tracks.filter { $0.kind == .audio || $0.kind == .video } }

    private var player: AVPlayer?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var queueIndex = 0
    private var audioSessionConfigured = false

    /// Auto-scan: rebuilds the library from the files actually on
    /// disk in the Downloads folder (newest first). Called when the
    /// Musik tab appears, when a download finishes, on pull to
    /// refresh, and from the "Pindai ulang" button — so files
    /// downloaded by any means show up without manual importing.
    func scan() {
        let dir = DownloadStore.downloadsDirectory()
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey], options: [.skipsHiddenFiles]) else {
            tracks = []
            return
        }
        var found: [MediaTrack] = []
        for url in urls {
            let ext = url.pathExtension.lowercased()
            let kind: MediaTrack.Kind?
            if Self.audioExtensions.contains(ext) { kind = .audio }
            else if Self.videoExtensions.contains(ext) { kind = .video }
            else { kind = nil }
            guard let kind else { continue }
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            found.append(MediaTrack(
                id: url,
                title: url.deletingPathExtension().lastPathComponent,
                kind: kind,
                fileSize: Int64(values?.fileSize ?? 0),
                modifiedAt: values?.contentModificationDate ?? .distantPast
            ))
        }
        tracks = found.sorted { $0.modifiedAt > $1.modifiedAt }
    }

    /// Play one track, with `list` as the queue after it. Video
    /// files play as audio here (their soundtrack) — the native
    /// video player is only used via playVideo(_:).
    func play(track: MediaTrack, in list: [MediaTrack]) {
        guard !list.isEmpty else { return }
        queue = list
        queueIndex = list.firstIndex(of: track) ?? 0
        loadCurrentAndPlay()
    }

    /// Play a single file (from a Downloads detail "Putar" button):
    /// if it is already in the scanned library, play from the
    /// library queue; otherwise play it on its own. Video opens the
    /// native player instead.
    func playFile(url: URL, kind: MediaTrack.Kind) {
        let track = MediaTrack(id: url, title: url.deletingPathExtension().lastPathComponent, kind: kind, fileSize: 0, modifiedAt: Date())
        if kind == .video {
            playVideo(track)
            return
        }
        if let idx = audioTracks.firstIndex(of: track) {
            play(track: audioTracks[idx], in: audioTracks)
        } else {
            play(track: track, in: [track])
        }
    }

    /// Open a video in the native Apple player (AVPlayerViewController).
    func playVideo(_ track: MediaTrack) {
        pauseAudio()
        videoTrack = track
    }

    func togglePlay() {
        guard let player, current != nil else { return }
        if isPlaying { player.pause(); isPlaying = false }
        else { player.play(); isPlaying = true }
    }

    func pauseAudio() {
        player?.pause()
        isPlaying = false
    }

    func next() {
        guard !queue.isEmpty else { return }
        if shuffle, queue.count > 1 {
            var next = queueIndex
            while next == queueIndex { next = Int.random(in: 0..<queue.count) }
            queueIndex = next
        } else {
            queueIndex = (queueIndex + 1) % queue.count
        }
        loadCurrentAndPlay()
    }

    func previous() {
        guard !queue.isEmpty else { return }
        if currentTime > 3 { seek(to: 0); return }
        queueIndex = (queueIndex - 1 + queue.count) % queue.count
        loadCurrentAndPlay()
    }

    func seek(to seconds: Double) {
        player?.seek(to: CMTime(seconds: seconds, preferredTimescale: 600))
        currentTime = seconds
    }

    func toggleShuffle() { shuffle.toggle() }

    func cycleRepeat() {
        switch repeatMode {
        case .off: repeatMode = .all
        case .all: repeatMode = .one
        case .one: repeatMode = .off
        }
    }

    private func loadCurrentAndPlay() {
        guard !queue.isEmpty else { current = nil; isPlaying = false; return }
        let track = queue[queueIndex]
        current = track
        currentTime = 0
        duration = 0
        configureAudioSession()
        if player == nil {
            let p = AVPlayer()
            let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
            timeObserver = p.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
                Task { @MainActor in
                    guard let self else { return }
                    self.currentTime = time.seconds
                    if let d = self.player?.currentItem?.duration.seconds, d.isFinite { self.duration = d }
                }
            }
            endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main) { [weak self] note in
                Task { @MainActor in
                    guard let self, let item = note.object as? AVPlayerItem, item == self.player?.currentItem else { return }
                    self.itemDidFinish()
                }
            }
            player = p
        }
        player?.replaceCurrentItem(with: AVPlayerItem(url: track.url))
        player?.play()
        isPlaying = true
        currentArtwork = nil
        Task { await loadMetadata(for: track) }
        loadArtwork(for: track)
    }

    private func itemDidFinish() {
        switch repeatMode {
        case .one:
            player?.seek(to: .zero)
            player?.play()
            isPlaying = true
        case .all:
            next()
        case .off:
            if queueIndex + 1 < queue.count { next() }
            else { player?.pause(); isPlaying = false }
        }
    }

    private func configureAudioSession() {
        guard !audioSessionConfigured else { return }
        audioSessionConfigured = true
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default)
        try? session.setActive(true)
    }

    /// Artwork for the now-playing sheet (the Spotify album-art
    /// feel): a music video gets its first frame as a thumbnail,
    /// an audio file gets its embedded cover when it has one.
    /// The thumbnail generation runs off the main thread so a
    /// large video file never stutters playback.
    private func loadArtwork(for track: MediaTrack) {
        Task.detached { [weak self] in
            var image: UIImage?
            if track.kind == .video {
                let asset = AVURLAsset(url: track.url)
                let gen = AVAssetImageGenerator(asset: asset)
                gen.appliesPreferredTrackTransform = true
                gen.maximumSize = CGSize(width: 600, height: 600)
                if let cg = try? gen.copyCGImage(at: CMTime(seconds: 1, preferredTimescale: 600), actualTime: nil) {
                    image = UIImage(cgImage: cg)
                }
            } else {
                let asset = AVURLAsset(url: track.url)
                if let items = try? await asset.load(.commonMetadata),
                   let data = items.first(where: { $0.identifier == .commonIdentifierArtwork })?.dataValue {
                    image = UIImage(data: data)
                }
            }
            guard let image else { return }
            await MainActor.run {
                guard let self, self.current?.id == track.id else { return }
                self.currentArtwork = image
            }
        }
    }

    /// Real song title/artist from the file's own metadata when it
    /// has any (most downloaded MP3/M4A files do); otherwise the
    /// filename stays as the title.
    private func loadMetadata(for track: MediaTrack) async {
        let asset = AVURLAsset(url: track.url)
        guard let items = try? await asset.load(.commonMetadata) else { return }
        let title = items.first(where: { $0.identifier == .commonIdentifierTitle })?.stringValue
        let artist = items.first(where: { $0.identifier == .commonIdentifierArtist })?.stringValue
        guard title != nil || artist != nil else { return }
        if var cur = current, cur.id == track.id {
            if let title { cur.title = title }
            cur.artist = artist
            current = cur
        }
        if let i = tracks.firstIndex(where: { $0.id == track.id }) {
            if let title { tracks[i].title = title }
            tracks[i].artist = artist
        }
    }
}

/// The Spotify-style mini player bar: current track, play/pause,
/// next, tap to open the full player. Shown above the tab bar
/// whenever something is playing (or paused mid-track).
struct MiniPlayerView: View {
    @EnvironmentObject var player: MediaPlayer

    var body: some View {
        if let track = player.current {
            HStack(spacing: 12) {
                Button { player.showFullPlayer = true } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "music.note")
                            .font(.title3)
                            .frame(width: 44, height: 44)
                            .background(Color.accentColor.opacity(0.2))
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(track.title).lineLimit(1).font(.subheadline.weight(.semibold))
                            Text(track.artist ?? "MDM").lineLimit(1).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .buttonStyle(.plain)
                Spacer()
                Button { player.togglePlay() } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill").font(.title3)
                }
                .buttonStyle(.plain)
                Button { player.next() } label: {
                    Image(systemName: "forward.fill").font(.title3)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial)
        }
    }
}

/// The full now-playing sheet: big artwork placeholder, title +
/// artist, seek bar with elapsed/total, shuffle / previous /
/// play / next / repeat, and the queue below (tap any song to
/// jump to it).
struct FullPlayerView: View {
    @EnvironmentObject var player: MediaPlayer
    @Environment(\.dismiss) var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                if let art = player.currentArtwork {
                    Image(uiImage: art)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 260, height: 260)
                        .clipShape(RoundedRectangle(cornerRadius: 20))
                        .padding(.top, 8)
                } else {
                    RoundedRectangle(cornerRadius: 20)
                        .fill(LinearGradient(colors: [.accentColor, .purple], startPoint: .topLeading, endPoint: .bottomTrailing))
                        .frame(width: 260, height: 260)
                        .overlay(Image(systemName: "music.note").font(.system(size: 72)).foregroundStyle(.white.opacity(0.9)))
                        .padding(.top, 8)
                }
                VStack(spacing: 4) {
                    Text(player.current?.title ?? "Tidak ada lagu").font(.title2.weight(.bold)).lineLimit(2).multilineTextAlignment(.center)
                    Text(player.current?.artist ?? "MDM").font(.subheadline).foregroundStyle(.secondary)
                }
                VStack(spacing: 6) {
                    Slider(value: Binding(get: { player.currentTime }, set: { player.seek(to: $0) }), in: 0...(player.duration > 0 ? player.duration : 1))
                    HStack {
                        Text(Self.timeString(player.currentTime))
                        Spacer()
                        Text(Self.timeString(player.duration))
                    }
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 4)
                HStack(spacing: 36) {
                    Button { player.toggleShuffle() } label: {
                        Image(systemName: "shuffle").font(.title2)
                            .foregroundStyle(player.shuffle ? Color.accentColor : Color.primary)
                    }
                    Button { player.previous() } label: {
                        Image(systemName: "backward.fill").font(.title)
                    }
                    Button { player.togglePlay() } label: {
                        Image(systemName: player.isPlaying ? "pause.circle.fill" : "play.circle.fill").font(.system(size: 68))
                    }
                    Button { player.next() } label: {
                        Image(systemName: "forward.fill").font(.title)
                    }
                    Button { player.cycleRepeat() } label: {
                        Image(systemName: repeatIcon).font(.title2)
                            .foregroundStyle(player.repeatMode == .off ? Color.primary : Color.accentColor)
                    }
                }
                .buttonStyle(.plain)
                if !player.queue.isEmpty {
                    List(player.queue) { track in
                        Button { player.play(track: track, in: player.queue) } label: {
                            HStack {
                                Text(track.title).lineLimit(1)
                                Spacer()
                                if track.id == player.current?.id {
                                    Image(systemName: "waveform").foregroundStyle(Color.accentColor)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    .listStyle(.plain)
                }
            }
            .padding(.horizontal, 20)
            .navigationTitle("Sedang diputar")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Tutup") { dismiss() }
                }
            }
        }
    }

    private var repeatIcon: String {
        switch player.repeatMode {
        case .off: return "repeat"
        case .all: return "repeat"
        case .one: return "repeat.1"
        }
    }

    private static func timeString(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds)
        return "\(total / 60):\(String(format: "%02d", total % 60))"
    }
}

/// Full-screen video with an always-visible close button. The
/// native player's own Done control is not reachable in the
/// fullscreen landscape chrome (reported on-device: once a video
/// is playing there is no way out), so this overlay X is the way
/// out — it pauses and dismisses. It sits below the player's own
/// top chrome so the two never overlap.
struct VideoPlayerScreen: View {
    @EnvironmentObject var player: MediaPlayer
    var track: MediaTrack

    var body: some View {
        ZStack(alignment: .topLeading) {
            NativeVideoPlayerView(url: track.url)
                .ignoresSafeArea()
            Button { player.videoTrack = nil } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(Color.black.opacity(0.6))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .padding(.top, 56)
            .padding(.leading, 16)
        }
    }
}

/// The native Apple video player (AVPlayerViewController): system
/// playback controls, AirPlay, picture-in-picture, Done button.
struct NativeVideoPlayerView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = AVPlayer(url: url)
        controller.player?.play()
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {}

    static func dismantleUIViewController(_ controller: AVPlayerViewController, coordinator: ()) {
        controller.player?.pause()
        controller.player = nil
    }
}
