import AVFoundation
import AVKit
import SwiftUI
import UIKit

/// Spotify look: the music screens are always dark, Spotify-style
/// (near-black background, white text, Spotify green accent) —
/// regardless of the system's light/dark setting.
enum Spotify {
    static let background = Color(red: 0.07, green: 0.07, blue: 0.07) // #121212
    static let card = Color(red: 0.16, green: 0.16, blue: 0.16)       // #282828
    static let green = Color(red: 0.11, green: 0.72, blue: 0.33)      // #1DB954
    static let secondary = Color(red: 0.70, green: 0.70, blue: 0.70)  // #B3B3B3
}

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
    /// Artwork for the track now playing: the file's embedded
    /// cover for audio, shown in the now-playing sheet.
    @Published private(set) var currentArtwork: UIImage?
    @Published var shuffle = false
    @Published var repeatMode: RepeatMode = .off

    var audioTracks: [MediaTrack] { tracks.filter { $0.kind == .audio } }
    var videoTracks: [MediaTrack] { tracks.filter { $0.kind == .video } }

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

    /// Play one audio track, with `list` as the queue after it.
    /// Video files never enter the music queue — they open in the
    /// native video player via playVideo(_:) instead.
    func play(track: MediaTrack, in list: [MediaTrack]) {
        guard track.kind == .audio else { return }
        let audio = list.filter { $0.kind == .audio }
        guard !audio.isEmpty else { return }
        queue = audio
        queueIndex = audio.firstIndex(of: track) ?? 0
        loadCurrentAndPlay()
    }

    /// Play a whole list from the top (the big green play button).
    func playAll(_ list: [MediaTrack]) {
        let audio = list.filter { $0.kind == .audio }
        guard !audio.isEmpty else { return }
        queue = audio
        queueIndex = 0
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

    /// Artwork for one file: the embedded cover for audio, the
    /// first video frame for a video. Shared by the now-playing
    /// sheet and by the library rows (Spotify shows art per row).
    /// Nonisolated so it can run off the main thread — the video
    /// thumbnail generation is synchronous work and must never
    /// stutter playback or scrolling.
    nonisolated static func artworkImage(for track: MediaTrack) async -> UIImage? {
        if track.kind == .video {
            return await Task.detached {
                let asset = AVURLAsset(url: track.url)
                let gen = AVAssetImageGenerator(asset: asset)
                gen.appliesPreferredTrackTransform = true
                gen.maximumSize = CGSize(width: 600, height: 600)
                if let cg = try? gen.copyCGImage(at: CMTime(seconds: 1, preferredTimescale: 600), actualTime: nil) {
                    return UIImage(cgImage: cg)
                }
                return nil
            }.value
        }
        let asset = AVURLAsset(url: track.url)
        guard let items = try? await asset.load(.commonMetadata),
              let data = items.first(where: { $0.identifier == .commonIdentifierArtwork })?.dataValue else { return nil }
        return UIImage(data: data)
    }

    /// Artwork for the now-playing sheet (the Spotify album-art
    /// feel): an audio file's embedded cover when it has one.
    private func loadArtwork(for track: MediaTrack) {
        Task.detached { [weak self] in
            guard let image = await Self.artworkImage(for: track) else { return }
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

/// The Spotify-style mini player bar: dark, with the track's
/// artwork, title/artist, play/pause + next, and a thin progress
/// line along the bottom edge. Tap the track to open the full
/// player. Shown above the tab bar whenever something is playing
/// (or paused mid-track).
struct MiniPlayerView: View {
    @EnvironmentObject var player: MediaPlayer

    var body: some View {
        if let track = player.current {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Button { player.showFullPlayer = true } label: {
                        HStack(spacing: 12) {
                            TrackArtworkView(track: track, size: 44)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(track.title).lineLimit(1).font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                                Text(track.artist ?? "MDM").lineLimit(1).font(.caption).foregroundStyle(Spotify.secondary)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    Spacer()
                    Button { player.togglePlay() } label: {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill").font(.title3).foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                    Button { player.next() } label: {
                        Image(systemName: "forward.fill").font(.title3).foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Spotify.card)
                GeometryReader { geo in
                    Rectangle()
                        .fill(Color.white)
                        .frame(width: geo.size.width * progressFraction, height: 2)
                }
                .frame(height: 2)
            }
        }
    }

    private var progressFraction: CGFloat {
        guard player.duration > 0 else { return 0 }
        return CGFloat(min(max(player.currentTime / player.duration, 0), 1))
    }
}

/// The full now-playing sheet, Spotify-style: always dark, big
/// square artwork, title/artist left-aligned, white seek bar,
/// and a big white play button (black icon) with shuffle /
/// previous / next / repeat around it — active shuffle/repeat
/// glow Spotify green. The queue ("Berikutnya") sits below.
struct FullPlayerView: View {
    @EnvironmentObject var player: MediaPlayer
    @Environment(\.dismiss) var dismiss

    var body: some View {
        NavigationStack {
            ZStack {
                Spotify.background.ignoresSafeArea()
                VStack(spacing: 20) {
                    if let art = player.currentArtwork {
                        Image(uiImage: art)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 300, height: 300)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .padding(.top, 8)
                    } else {
                        RoundedRectangle(cornerRadius: 8)
                            .fill(LinearGradient(colors: [Spotify.green, Color(red: 0.05, green: 0.3, blue: 0.12)], startPoint: .topLeading, endPoint: .bottomTrailing))
                            .frame(width: 300, height: 300)
                            .overlay(Image(systemName: "music.note").font(.system(size: 80)).foregroundStyle(.white.opacity(0.9)))
                            .padding(.top, 8)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(player.current?.title ?? "Tidak ada lagu")
                            .font(.title2.weight(.bold)).foregroundStyle(.white).lineLimit(1)
                        Text(player.current?.artist ?? "MDM")
                            .font(.subheadline).foregroundStyle(Spotify.secondary).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    VStack(spacing: 6) {
                        Slider(value: Binding(get: { player.currentTime }, set: { player.seek(to: $0) }), in: 0...(player.duration > 0 ? player.duration : 1))
                            .tint(.white)
                        HStack {
                            Text(Self.timeString(player.currentTime))
                            Spacer()
                            Text(Self.timeString(player.duration))
                        }
                        .font(.caption.monospacedDigit()).foregroundStyle(Spotify.secondary)
                    }
                    HStack(spacing: 32) {
                        Button { player.toggleShuffle() } label: {
                            Image(systemName: "shuffle").font(.title2)
                                .foregroundStyle(player.shuffle ? Spotify.green : .white)
                        }
                        Button { player.previous() } label: {
                            Image(systemName: "backward.fill").font(.title).foregroundStyle(.white)
                        }
                        Button { player.togglePlay() } label: {
                            Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 28, weight: .bold))
                                .foregroundStyle(.black)
                                .frame(width: 72, height: 72)
                                .background(Color.white)
                                .clipShape(Circle())
                        }
                        Button { player.next() } label: {
                            Image(systemName: "forward.fill").font(.title).foregroundStyle(.white)
                        }
                        Button { player.cycleRepeat() } label: {
                            Image(systemName: repeatIcon).font(.title2)
                                .foregroundStyle(player.repeatMode == .off ? .white : Spotify.green)
                        }
                    }
                    .buttonStyle(.plain)
                    if !player.queue.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Berikutnya").font(.headline).foregroundStyle(.white)
                            List(player.queue) { track in
                                Button { player.play(track: track, in: player.queue) } label: {
                                    HStack {
                                        Text(track.title).lineLimit(1).foregroundStyle(track.id == player.current?.id ? Spotify.green : .white)
                                        Spacer()
                                        if track.id == player.current?.id {
                                            Image(systemName: "waveform").foregroundStyle(Spotify.green)
                                        }
                                    }
                                }
                                .buttonStyle(.plain)
                                .listRowBackground(Color.clear)
                            }
                            .listStyle(.plain)
                            .scrollContentBackground(.hidden)
                        }
                    }
                }
                .padding(.horizontal, 20)
            }
            .navigationTitle("Sedang diputar")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(Spotify.background, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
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

/// One row's artwork tile (Spotify shows art per row): the file's
/// embedded cover for audio, the first frame for a video; a
/// gradient music-note tile while loading (or when the file has
/// no art at all).
struct TrackArtworkView: View {
    var track: MediaTrack
    var size: CGFloat = 56
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                RoundedRectangle(cornerRadius: 8)
                    .fill(LinearGradient(colors: [Spotify.green, Color(red: 0.05, green: 0.3, blue: 0.12)], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .overlay(Image(systemName: track.kind == .audio ? "music.note" : "film").font(.system(size: size * 0.4)).foregroundStyle(.white.opacity(0.9)))
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .task(id: track.id) {
            image = await MediaPlayer.artworkImage(for: track)
        }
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
