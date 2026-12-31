import Foundation

enum PlaybackState: String, Equatable {
    case stopped
    case playing
    case paused

    init(spotifyValue: String) {
        switch spotifyValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "playing", "kpsp":
            self = .playing
        case "paused", "kpsp_paused", "kpsp ", "paused\u{00}":
            self = .paused
        default:
            if spotifyValue.lowercased().contains("play") {
                self = .playing
            } else if spotifyValue.lowercased().contains("paus") {
                self = .paused
            } else {
                self = .stopped
            }
        }
    }
}

enum TrackKind: Equatable {
    case track
    case podcast
    case ad
    case local

    static func classify(trackID: String, artworkURL: String, artist: String, name: String) -> TrackKind {
        let lowerID = trackID.lowercased()
        if lowerID.hasPrefix("spotify:ad:") || (name.lowercased() == "advertisement" && artworkURL.isEmpty) {
            return .ad
        }
        if lowerID.hasPrefix("spotify:episode:") || lowerID.hasPrefix("spotify:show:") {
            return .podcast
        }
        if lowerID.hasPrefix("spotify:local:") || (artworkURL.isEmpty && !name.isEmpty && artist.isEmpty == false) {
            return lowerID.hasPrefix("spotify:local:") ? .local : .track
        }
        return .track
    }
}

struct TrackInfo: Equatable {
    let id: String
    let name: String
    let artist: String
    let album: String
    let artworkURL: String
    let duration: TimeInterval
    let kind: TrackKind

    var hasMeaningfulMetadata: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var displayTitle: String {
        switch kind {
        case .ad:
            return name.isEmpty ? "Advertisement" : name
        default:
            return name.isEmpty ? "Unknown Track" : name
        }
    }

    var displaySubtitle: String {
        switch kind {
        case .ad:
            return "Spotify"
        case .local:
            return artist.isEmpty ? "Local File" : artist
        default:
            if !artist.isEmpty && !album.isEmpty {
                return "\(artist) — \(album)"
            }
            return artist.isEmpty ? album : artist
        }
    }

    var shortArtist: String {
        switch kind {
        case .ad:
            return "Spotify"
        case .local:
            return artist.isEmpty ? "Local File" : artist
        default:
            return artist.isEmpty ? (album.isEmpty ? "Spotify" : album) : artist
        }
    }

    static func formatDuration(_ seconds: TimeInterval) -> String {
        let clamped = max(0, Int(seconds.rounded(.down)))
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        let secs = clamped % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }
}
