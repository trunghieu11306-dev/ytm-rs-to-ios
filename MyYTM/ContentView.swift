import SwiftUI
import AVFoundation
import MediaPlayer

// MARK: - 1. Song Model
struct Song: Identifiable, Hashable {
    let id: String          // YouTube videoId
    let title: String
    let artist: String
    let thumbnailURL: URL?
}

// MARK: - 2. InnerTube API Client
final class InnerTubeClient {
    static let shared = InnerTubeClient()
    private init() {}

    /// Search YouTube Music using the WEB_REMIX client context
    func search(query: String) async throws -> [Song] {
        guard let url = URL(string: "https://music.youtube.com/youtubei/v1/search?prettyPrint=false") else {
            return []
        }

        let body: [String: Any] = [
            "context": [
                "client": [
                    "clientName": "WEB_REMIX",
                    "clientVersion": "1.20241010.01.00",
                    "hl": "en",
                    "gl": "US"
                ]
            ],
            "query": query,
            // Filter parameter for "Songs" on YouTube Music
            "params": "EgWKAQIIAWoKEAkQBRAKEAMQBA%3D%3D"
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, _) = try await URLSession.shared.data(for: request)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }

        return parseSearchResults(json: json)
    }

    /// Fetch a direct playable audio stream URL using the ANDROID_MUSIC client
    func fetchAudioURL(videoId: String) async throws -> URL? {
        guard let url = URL(string: "https://music.youtube.com/youtubei/v1/player?prettyPrint=false") else {
            return nil
        }

        let body: [String: Any] = [
            "context": [
                "client": [
                    "clientName": "ANDROID_MUSIC",
                    "clientVersion": "7.19.52",
                    "androidSdkVersion": 34,
                    "hl": "en",
                    "gl": "US"
                ]
            ],
            "videoId": videoId
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("com.google.android.apps.youtube.music/7.19.52 (Linux; U; Android 14)", forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, _) = try await URLSession.shared.data(for: request)
        guard
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let streamingData = json["streamingData"] as? [String: Any],
            let adaptiveFormats = streamingData["adaptiveFormats"] as? [[String: Any]]
        else {
            return nil
        }

        // Prefer m4a / mp4 audio because iOS AVPlayer handles it natively
        let audioFormats = adaptiveFormats.filter { format in
            guard let mimeType = format["mimeType"] as? String else { return false }
            return mimeType.hasPrefix("audio/mp4") && format["url"] is String
        }

        let sorted = audioFormats.sorted {
            ($0["bitrate"] as? Int ?? 0) > ($1["bitrate"] as? Int ?? 0)
        }

        if let urlString = sorted.first?["url"] as? String {
            return URL(string: urlString)
        }

        // Fallback to any direct audio URL
        for format in adaptiveFormats {
            if let mimeType = format["mimeType"] as? String,
               mimeType.hasPrefix("audio/"),
               let urlString = format["url"] as? String {
                return URL(string: urlString)
            }
        }
        return nil
    }

    /// Recursively walks the InnerTube JSON to find musicResponsiveListItemRenderer entries
    private func parseSearchResults(json: [String: Any]) -> [Song] {
        var songs: [Song] = []
        var seen = Set<String>()

        func walk(_ node: Any) {
            if let dict = node as? [String: Any] {
                if let renderer = dict["musicResponsiveListItemRenderer"] as? [String: Any] {
                    if let song = extractSong(from: renderer), !seen.contains(song.id) {
                        seen.insert(song.id)
                        songs.append(song)
                    }
                }
                for value in dict.values {
                    walk(value)
                }
            } else if let array = node as? [Any] {
                for item in array {
                    walk(item)
                }
            }
        }

        walk(json)
        return songs
    }

    private func extractSong(from renderer: [String: Any]) -> Song? {
        guard
            let playlistItemData = renderer["playlistItemData"] as? [String: Any],
            let videoId = playlistItemData["videoId"] as? String,
            let flexColumns = renderer["flexColumns"] as? [[String: Any]],
            !flexColumns.isEmpty
        else { return nil }

        func textFromColumn(_ index: Int) -> String {
            guard
                index < flexColumns.count,
                let columnRenderer = flexColumns[index]["musicResponsiveListItemFlexColumnRenderer"] as? [String: Any],
                let text = columnRenderer["text"] as? [String: Any],
                let runs = text["runs"] as? [[String: Any]]
            else { return "" }
            return runs.compactMap { $0["text"] as? String }.joined()
        }

        let title = textFromColumn(0)
        let rawSubtitle = textFromColumn(1)
        let artist = rawSubtitle.components(separatedBy: " • ").first ?? rawSubtitle

        var thumbURL: URL?
        if let thumbnail = renderer["thumbnail"] as? [String: Any],
           let musicThumbnail = thumbnail["musicThumbnailRenderer"] as? [String: Any],
           let innerThumbnail = musicThumbnail["thumbnail"] as? [String: Any],
           let thumbnails = innerThumbnail["thumbnails"] as? [[String: Any]],
           let lastURL = thumbnails.last?["url"] as? String {
            thumbURL = URL(string: lastURL)
        }

        guard !title.isEmpty else { return nil }
        return Song(id: videoId, title: title, artist: artist.isEmpty ? "Unknown Artist" : artist, thumbnailURL: thumbURL)
    }
}

// MARK: - 3. Background Audio Player Manager
@MainActor
final class AudioPlayerManager: ObservableObject {
    @Published var currentSong: Song?
    @Published var isPlaying = false
    @Published var isLoading = false
    @Published var errorMessage: String?

    private var player: AVPlayer?

    init() {
        configureAudioSession()
        setupRemoteCommands()
    }

    private func configureAudioSession() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default)
            try session.setActive(true)
        } catch {
            print("Audio session error: \(error)")
        }
    }

    private func setupRemoteCommands() {
        let commandCenter = MPRemoteCommandCenter.shared()

        commandCenter.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                self?.player?.play()
                self?.isPlaying = true
                self?.updateNowPlayingInfo()
            }
            return .success
        }

        commandCenter.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                self?.player?.pause()
                self?.isPlaying = false
                self?.updateNowPlayingInfo()
            }
            return .success
        }

        commandCenter.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                self?.togglePlayPause()
            }
            return .success
        }
    }

    func play(song: Song) async {
        currentSong = song
        isLoading = true
        errorMessage = nil

        do {
            guard let streamURL = try await InnerTubeClient.shared.fetchAudioURL(videoId: song.id) else {
                errorMessage = "Could not extract audio stream for this track."
                isLoading = false
                return
            }

            let playerItem = AVPlayerItem(url: streamURL)
            if player == nil {
                player = AVPlayer(playerItem: playerItem)
            } else {
                player?.replaceCurrentItem(with: playerItem)
            }
            player?.play()
            isPlaying = true
            isLoading = false
            updateNowPlayingInfo()
        } catch {
            errorMessage = "Playback failed: \(error.localizedDescription)"
            isLoading = false
        }
    }

    func togglePlayPause() {
        guard let player = player else { return }
        if isPlaying {
            player.pause()
            isPlaying = false
        } else {
            player.play()
            isPlaying = true
        }
        updateNowPlayingInfo()
    }

    private func updateNowPlayingInfo() {
        guard let song = currentSong else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: song.title,
            MPMediaItemPropertyArtist: song.artist,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0
        ]
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info

        if let url = song.thumbnailURL {
            Task {
                if let (data, _) = try? await URLSession.shared.data(from: url),
                   let image = UIImage(data: data) {
                    let artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                    info[MPMediaItemPropertyArtwork] = artwork
                    MPNowPlayingInfoCenter.default().nowPlayingInfo = info
                }
            }
        }
    }
}

// MARK: - 4. Main SwiftUI View
struct ContentView: View {
    @StateObject private var audioPlayer = AudioPlayerManager()
    @State private var query = ""
    @State private var results: [Song] = []
    @State private var isSearching = false
    @State private var searchError: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Search Bar
                HStack {
                    Image(systemName: "magnifyingglass")
                        .foregroundColor(.secondary)
                    TextField("Search songs on YouTube Music...", text: $query)
                        .submitLabel(.search)
                        .autocorrectionDisabled()
                        .onSubmit {
                            performSearch()
                        }
                    if !query.isEmpty {
                        Button {
                            query = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundColor(.secondary)
                        }
                    }
                }
                .padding(10)
                .background(Color(.secondarySystemBackground))
                .cornerRadius(12)
                .padding(.horizontal)
                .padding(.top, 8)

                // Error Banner
                if let error = searchError ?? audioPlayer.errorMessage {
                    Text(error)
                        .font(.caption)
                        .foregroundColor(.red)
                        .padding(.horizontal)
                        .padding(.top, 6)
                }

                // Results List
                if isSearching {
                    Spacer()
                    ProgressView("Searching...")
                    Spacer()
                } else if results.isEmpty {
                    Spacer()
                    VStack(spacing: 10) {
                        Image(systemName: "music.note.list")
                            .font(.system(size: 48))
                            .foregroundColor(.red.opacity(0.8))
                        Text("Search for a song to start playing")
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                } else {
                    List(results) { song in
                        Button {
                            Task {
                                await audioPlayer.play(song: song)
                            }
                        } label: {
                            HStack(spacing: 12) {
                                AsyncImage(url: song.thumbnailURL) { image in
                                    image
                                        .resizable()
                                        .aspectRatio(contentMode: .fill)
                                } placeholder: {
                                    Color.gray.opacity(0.3)
                                }
                                .frame(width: 50, height: 50)
                                .cornerRadius(8)

                                VStack(alignment: .leading, spacing: 3) {
                                    Text(song.title)
                                        .font(.headline)
                                        .foregroundColor(audioPlayer.currentSong?.id == song.id ? .red : .primary)
                                        .lineLimit(1)
                                    Text(song.artist)
                                        .font(.subheadline)
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                            }
                            .padding(.vertical, 2)
                        }
                    }
                    .listStyle(.plain)
                }

                // Mini Player Bar
                if let current = audioPlayer.currentSong {
                    Divider()
                    HStack(spacing: 12) {
                        AsyncImage(url: current.thumbnailURL) { image in
                            image
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                        } placeholder: {
                            Color.gray.opacity(0.3)
                        }
                        .frame(width: 44, height: 44)
                        .cornerRadius(6)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(current.title)
                                .font(.subheadline)
                                .fontWeight(.semibold)
                                .lineLimit(1)
                            Text(current.artist)
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }

                        Spacer()

                        if audioPlayer.isLoading {
                            ProgressView()
                                .padding(.trailing, 8)
                        } else {
                            Button {
                                audioPlayer.togglePlayPause()
                            } label: {
                                Image(systemName: audioPlayer.isPlaying ? "pause.fill" : "play.fill")
                                    .font(.title2)
                                    .foregroundColor(.primary)
                                    .padding(.trailing, 8)
                            }
                        }
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial)
                }
            }
            .navigationTitle("MyYTM")
        }
    }

    private func performSearch() {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        isSearching = true
        searchError = nil

        Task {
            do {
                results = try await InnerTubeClient.shared.search(query: trimmed)
                isSearching = false
            } catch {
                searchError = "Search failed: \(error.localizedDescription)"
                isSearching = false
            }
        }
    }
}
