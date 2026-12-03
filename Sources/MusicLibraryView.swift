import SwiftUI

/// The Musik library (inside Tools): the downloaded music + video
/// library, built by an automatic scan of the Downloads folder (no
/// manual importing). Tap a song to play it in the Spotify-style
/// player; tap a video to open it in the native Apple player.
struct MusicLibraryView: View {
    @EnvironmentObject var player: MediaPlayer
    @EnvironmentObject var store: DownloadStore
    @State private var segment = 0 // 0 = Musik, 1 = Video

    private var shownTracks: [MediaTrack] {
        segment == 0 ? player.musicTracks : player.videoTracks
    }

    // No NavigationStack of its own: this view is pushed from the
    // Tools hub's NavigationStack, which supplies the nav bar + back
    // button. (The Musik tab was removed at the user's request —
    // the player lives inside Tools now.)
    var body: some View {
        VStack(spacing: 0) {
                Picker("Jenis", selection: $segment) {
                    Text("Musik").tag(0)
                    Text("Video").tag(1)
                }
                .pickerStyle(.segmented)
                .padding()
                if shownTracks.isEmpty {
                    // Plain VStack, not ContentUnavailableView: the
                    // app's deployment target is iOS 16.0 and that
                    // view needs iOS 17+ (run #361 failed on it).
                    VStack(spacing: 12) {
                        Image(systemName: segment == 0 ? "music.note" : "film")
                            .font(.system(size: 48))
                            .foregroundStyle(.secondary)
                        Text(segment == 0 ? "Belum ada musik" : "Belum ada video")
                            .font(.headline)
                        Text("Download lagu atau video dulu — begitu selesai, file-nya langsung muncul di sini.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 32)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(shownTracks) { track in
                        Button {
                            // Musik segment: a video plays as audio in
                            // the Spotify-style player (its soundtrack
                            // is the song). Video segment: the native
                            // video player.
                            if segment == 1 { player.playVideo(track) }
                            else { player.play(track: track, in: shownTracks) }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: track.kind == .audio ? "music.note" : "film")
                                    .font(.title3)
                                    .frame(width: 44, height: 44)
                                    .background(Color.accentColor.opacity(0.15))
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(track.title).lineLimit(1).font(.subheadline.weight(.semibold))
                                    Text("\(track.artist ?? (track.kind == .audio ? "Audio" : "Video")) · \(Self.prettyBytes(track.fileSize))")
                                        .lineLimit(1).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if track.id == player.current?.id && player.isPlaying {
                                    Image(systemName: "waveform").foregroundStyle(Color.accentColor)
                                } else {
                                    Image(systemName: "play.circle").foregroundStyle(.secondary)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    .listStyle(.plain)
                    .refreshable { player.scan() }
                }
            }
            .navigationTitle("Musik")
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
