import AppKit
import SwiftUI

struct MiniPlayerView: View {
    @ObservedObject var spotify: SpotifyService
    let onExpandAmbient: () -> Void
    let onCloseMiniMode: () -> Void

    @State private var isHovered: Bool = false
    @State private var isScrubbing: Bool = false
    @State private var scrubTime: TimeInterval = 0

    var body: some View {
        ZStack {
            VisualEffectView(material: .hudWindow, blendingMode: .behindWindow, cornerRadius: 18)
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            spotify.currentPalette.primaryColor.opacity(0.24),
                            spotify.currentPalette.secondaryColor.opacity(0.16),
                            Color.black.opacity(0.26)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )

            if spotify.isSpotifyRunning,
               let track = spotify.currentTrack,
               track.hasMeaningfulMetadata,
               spotify.playbackState != .stopped {
                activeContent(track: track)
            } else {
                idleContent
            }
        }
        .frame(width: 320, height: 108)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            spotify.currentPalette.vibrantColor.opacity(0.45),
                            Color.white.opacity(0.14)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1
                )
        )
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.16)) {
                isHovered = hovering
            }
        }
        .animation(.easeInOut(duration: 0.45), value: spotify.currentPalette)
    }

    private func activeContent(track: TrackInfo) -> some View {
        let duration = max(1.0, track.duration)
        let currentPos = isScrubbing ? scrubTime : min(duration, max(0, spotify.elapsedTime))
        let progress = track.duration > 0 ? min(1.0, max(0.0, currentPos / duration)) : 0.0

        return VStack(spacing: 10) {
            HStack(spacing: 12) {
                Group {
                    if let artwork = spotify.currentArtwork {
                        Image(nsImage: artwork)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    } else {
                        ZStack {
                            spotify.currentPalette.primaryColor.opacity(0.6)
                            Image(systemName: "music.note")
                                .font(.system(size: 18))
                                .foregroundStyle(.white.opacity(0.85))
                        }
                    }
                }
                .frame(width: 52, height: 52)
                .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.20), lineWidth: 0.75)
                )
                .onTapGesture {
                    onExpandAmbient()
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(track.displayTitle)
                        .font(.system(size: 13.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white.opacity(0.95))
                        .lineLimit(1)

                    Text(track.shortArtist)
                        .font(.system(size: 11.5, weight: .regular, design: .rounded))
                        .foregroundStyle(.white.opacity(0.68))
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                HStack(spacing: 4) {
                    MiniTransportButton(systemName: "backward.fill", size: 12) {
                        spotify.previousTrack()
                    }
                    MiniTransportButton(
                        systemName: spotify.playbackState == .playing ? "pause.fill" : "play.fill",
                        size: 14,
                        prominent: true
                    ) {
                        spotify.togglePlayPause()
                    }
                    MiniTransportButton(systemName: "forward.fill", size: 12) {
                        spotify.nextTrack()
                    }
                }
            }

            HStack(spacing: 8) {
                Text(TrackInfo.formatDuration(currentPos))
                    .font(.system(size: 10, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.55))
                    .frame(width: 34, alignment: .leading)

                MiniScrubberBar(
                    progress: progress,
                    isEnabled: track.duration > 0 && track.kind != .ad,
                    onScrubChanged: { ratio in
                        isScrubbing = true
                        scrubTime = ratio * duration
                    },
                    onScrubEnded: { ratio in
                        let target = ratio * duration
                        scrubTime = target
                        isScrubbing = false
                        spotify.seek(to: target)
                    }
                )

                Text(track.duration > 0 ? TrackInfo.formatDuration(track.duration) : "--:--")
                    .font(.system(size: 10, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.55))
                    .frame(width: 34, alignment: .trailing)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .overlay(alignment: .topTrailing) {
            if isHovered {
                hoverCornerControls
                    .padding(8)
                    .transition(.opacity)
            }
        }
    }

    private var idleContent: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(Color.white.opacity(0.10))
                Image(systemName: "waveform")
                    .font(.system(size: 20, weight: .light))
                    .foregroundStyle(.white.opacity(0.82))
            }
            .frame(width: 52, height: 52)

            VStack(alignment: .leading, spacing: 3) {
                Text(spotify.isSpotifyRunning ? "Nothing Playing" : "Spotify Closed")
                    .font(.system(size: 13.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.92))
                Text(spotify.isSpotifyRunning ? "Start a song to sync Aura" : "Open Spotify to begin")
                    .font(.system(size: 11.5, design: .rounded))
                    .foregroundStyle(.white.opacity(0.60))
            }

            Spacer()

            if !spotify.isSpotifyRunning {
                Button("Open") {
                    spotify.openSpotify()
                }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.white.opacity(0.18), in: Capsule())
            } else {
                Button {
                    onExpandAmbient()
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.85))
                        .frame(width: 28, height: 28)
                        .background(Color.white.opacity(0.14), in: Circle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .overlay(alignment: .topTrailing) {
            if isHovered {
                hoverCornerControls
                    .padding(8)
                    .transition(.opacity)
            }
        }
    }

    private var hoverCornerControls: some View {
        HStack(spacing: 6) {
            Button(action: onExpandAmbient) {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(.white.opacity(0.88))
                    .frame(width: 20, height: 20)
                    .background(Color.black.opacity(0.45), in: Circle())
            }
            .buttonStyle(.plain)
            .help("Open Fullscreen Ambient")

            Button(action: onCloseMiniMode) {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(.white.opacity(0.88))
                    .frame(width: 20, height: 20)
                    .background(Color.black.opacity(0.45), in: Circle())
            }
            .buttonStyle(.plain)
            .help("Hide Mini Mode")
        }
    }
}

private struct MiniTransportButton: View {
    let systemName: String
    let size: CGFloat
    var prominent: Bool = false
    let action: () -> Void

    @State private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(Color.white.opacity(isHovered ? 1.0 : 0.90))
                .frame(width: prominent ? 34 : 28, height: prominent ? 34 : 28)
                .background(
                    Circle()
                        .fill(Color.white.opacity(prominent ? (isHovered ? 0.26 : 0.15) : (isHovered ? 0.14 : 0.0)))
                )
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovered = hovering
            }
        }
    }
}

private struct MiniScrubberBar: View {
    let progress: Double
    let isEnabled: Bool
    let onScrubChanged: (Double) -> Void
    let onScrubEnded: (Double) -> Void

    @State private var isHovered: Bool = false
    @State private var isDragging: Bool = false

    var body: some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width)
            let clamped = min(1.0, max(0.0, progress))
            let barHeight: CGFloat = (isHovered || isDragging) ? 5.5 : 3.5

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.24))
                    .frame(height: barHeight)

                Capsule()
                    .fill(Color.white.opacity(0.92))
                    .frame(width: max(barHeight, width * clamped), height: barHeight)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard isEnabled else { return }
                        isDragging = true
                        onScrubChanged(min(1.0, max(0.0, Double(value.location.x / width))))
                    }
                    .onEnded { value in
                        guard isEnabled else { return }
                        isDragging = false
                        onScrubEnded(min(1.0, max(0.0, Double(value.location.x / width))))
                    }
            )
        }
        .frame(height: 14)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovered = hovering
            }
        }
    }
}
