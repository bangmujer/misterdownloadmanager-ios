import SwiftUI

/// The Musik library (inside Tools), Spotify-style: always dark,
/// big green "Putar semua" button, rows with their own artwork,
/// white titles, grey artist lines. The Musik segment lists
/// audio-only files (a downloaded song); the Video segment lists
/// videos for watching in the native player. Built by an automatic
/// scan of the Downloads folder (no manual importing). Tap a song
/// to play it in the Spotify-style player; tap a video to open it
/// in the native Apple player.
struct MusicLibraryView: View {
    @EnvironmentObject var player: MediaPlayer
    @EnvironmentObject var store: DownloadStore
    @State private var segment = 0 // 0 = Musik, 1 = Video

    private var shownTracks: [MediaTrack] {
        segment == 0 ? player.audioTracks : player.videoTracks
    }

    // No NavigationStack of its own: this view is pushed from the
    // Tools hub's NavigationStack, which supplies the nav bar + back
    // button. (The Musik tab was removed at the user's request —
    // the player lives inside Tools now.)
    var body: some View {
        ZStack {
            Spotify.background.ignoresSafeArea()
            VStack(spacing: 0) {
                Picker("Jenis", selection: $segment) {
                    Text("Musik").tag(0)
                    Text("Video").tag(1)
                }
                .pickerStyle(.segmented)
                .colorScheme(.dark)
                .padding()
                if shownTracks.isEmpty {
                    // Plain VStack, not ContentUnavailableView: the
                    // app's deployment target is iOS 16.0 and that
                    // view needs iOS 17+ (run #361 failed on it).
                    VStack(spacing: 12) {
                        Image(systemName: segment == 0 ? "music.note" : "film")
                            .font(.system(size: 48))
                            .foregroundStyle(Spotify.secondary)
                        Text(segment == 0 ? "Belum ada musik" : "Belum ada video")
                            .font(.headline)
                            .foregroundStyle(.white)
                        Text(segment == 0
                             ? "Download lagu dulu — waktu download, pilih baris YouTube Audio supaya file-nya masuk ke sini."
                             : "Download video dulu — begitu selesai, file-nya langsung muncul di sini.")
                            .font(.subheadline)
                            .foregroundStyle(Spotify.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 32)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    HStack(spacing: 16) {
                        if segment == 0 {
                            Button { player.playAll(shownTracks) } label: {
                                Image(systemName: "play.fill")
                                    .font(.system(size: 24, weight: .bold))
                                    .foregroundStyle(.black)
                                    .frame(width: 56, height: 56)
                                    .background(Spotify.green)
                                    .clipShape(Circle())
                            }
                            .buttonStyle(.plain)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(segment == 0 ? "Semua lagu" : "Semua video")
                                .font(.headline).foregroundStyle(.white)
                            Text("\(shownTracks.count) file · diunduh di perangkat ini")
                                .font(.caption).foregroundStyle(Spotify.secondary)
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    List(shownTracks) { track in
                        Button {
                            if track.kind == .video { player.playVideo(track) }
                            else { player.play(track: track, in: shownTracks) }
                        } label: {
                            HStack(spacing: 12) {
                                TrackArtworkView(track: track, size: 56)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(track.title).lineLimit(1).font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                                    Text("\(track.artist ?? (track.kind == .audio ? "Audio" : "Video")) · \(Self.prettyBytes(track.fileSize))")
                                        .lineLimit(1).font(.caption).foregroundStyle(Spotify.secondary)
                                }
                                Spacer()
                                if track.id == player.current?.id && player.isPlaying {
                                    Image(systemName: "waveform").foregroundStyle(Spotify.green)
                                } else {
                                    Image(systemName: "play.circle").foregroundStyle(Spotify.secondary)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(Color.clear)
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .refreshable { player.scan() }
                }
            }
        }
        .navigationTitle("Musik")
        .toolbarBackground(Spotify.background, for: .navigationBar)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .tint(Spotify.green)
        .toolbar {
            Button("Pindai ulang") { player.scan() }
        }
        .onAppear { player.scan() }
        .onChange(of: store.items.filter { $0.state == .completed }.count) { _ in player.scan() }
    }

    private static func prettyBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
