import CryptoKit
import Foundation
import os

private struct LRCLIBRecordDTO: Decodable {
    let id: Int?
    let trackName: String?
    let artistName: String?
    let albumName: String?
    let duration: Double?
    let instrumental: Bool?
    let plainLyrics: String?
    let syncedLyrics: String?
}

actor LyricsCacheStore {
    static let shared = LyricsCacheStore()

    private let memoryCache = NSCache<NSString, CacheBox>()
    private let diskDirectory: URL
    private let maxDiskFiles = 400

    private final class CacheBox: NSObject, @unchecked Sendable {
        let record: CachedLyricsRecord
        init(record: CachedLyricsRecord) { self.record = record }
    }

    init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        self.diskDirectory = appSupport.appendingPathComponent("Aura/LyricsCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: diskDirectory, withIntermediateDirectories: true)
        memoryCache.countLimit = 80
    }

    func load(for cacheKey: String) -> CachedLyricsRecord? {
        if let box = memoryCache.object(forKey: cacheKey as NSString) {
            return box.record
        }
        let fileURL = fileURLForKey(cacheKey)
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode(CachedLyricsRecord.self, from: data) else {
            return nil
        }
        memoryCache.setObject(CacheBox(record: decoded), forKey: cacheKey as NSString)
        return decoded
    }

    func save(_ record: CachedLyricsRecord, for cacheKey: String) {
        memoryCache.setObject(CacheBox(record: record), forKey: cacheKey as NSString)
        let fileURL = fileURLForKey(cacheKey)
        if let data = try? JSONEncoder().encode(record) {
            try? data.write(to: fileURL, options: [.atomic])
            pruneIfNeeded()
        }
    }

    private func fileURLForKey(_ key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return diskDirectory.appendingPathComponent("\(hex).json")
    }

    private func pruneIfNeeded() {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: diskDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ), urls.count > maxDiskFiles else { return }

        let sorted = urls.sorted { lhs, rhs in
            let lDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return lDate < rDate
        }
        for url in sorted.prefix(urls.count - maxDiskFiles) {
            try? fm.removeItem(at: url)
        }
    }
}

@MainActor
final class LyricsService: ObservableObject {
    private nonisolated static let logger = Logger(subsystem: "com.aura.nowplaying", category: "Lyrics")

    @Published private(set) var content: LyricsContent = .idle
    @Published private(set) var kineticTimeline: KineticTimeline = KineticTimeline(lines: [], lineEndTimes: [], flatWords: [])
    @Published private(set) var currentTrackKey: String = ""

    private var activeTask: Task<Void, Never>?
    private var prefetchTasks: [String: Task<CachedLyricsRecord?, Never>] = [:]

    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 5.0
        config.timeoutIntervalForResource = 5.0
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    func updateTrack(_ track: TrackInfo?) {
        guard let track, track.hasMeaningfulMetadata, track.kind != .ad, track.kind != .local else {
            activeTask?.cancel()
            currentTrackKey = ""
            content = .idle
            kineticTimeline = KineticTimeline(lines: [], lineEndTimes: [], flatWords: [])
            return
        }

        let key = Self.cacheKey(for: track)
        if key == currentTrackKey, content != .idle {
            return
        }

        currentTrackKey = key
        activeTask?.cancel()
        content = .loading
        kineticTimeline = KineticTimeline(lines: [], lineEndTimes: [], flatWords: [])

        activeTask = Task { [weak self] in
            guard let self else { return }
            let resolved = await self.fetchOrLoadLyrics(for: track, cacheKey: key)
            guard !Task.isCancelled, self.currentTrackKey == key else { return }
            if case .synced(let lines) = resolved {
                self.kineticTimeline = LRCParser.buildKineticTimeline(from: lines, trackDuration: track.duration)
            } else {
                self.kineticTimeline = KineticTimeline(lines: [], lineEndTimes: [], flatWords: [])
            }
            self.content = resolved
        }
    }

    func prefetch(for track: TrackInfo) {
        guard track.hasMeaningfulMetadata, track.kind != .ad, track.kind != .local else { return }
        let key = Self.cacheKey(for: track)
        if prefetchTasks[key] != nil { return }

        let task = Task<CachedLyricsRecord?, Never>(priority: .utility) { [weak self] in
            guard let self else { return nil }
            if let cached = await LyricsCacheStore.shared.load(for: key) {
                return cached
            }
            return await self.queryAndCacheFromLRCLIB(for: track, cacheKey: key)
        }
        prefetchTasks[key] = task
        Task { @MainActor [weak self] in
            _ = await task.value
            self?.prefetchTasks[key] = nil
        }
    }

    private func fetchOrLoadLyrics(for track: TrackInfo, cacheKey: String) async -> LyricsContent {
        if let cached = await LyricsCacheStore.shared.load(for: cacheKey) {
            return Self.content(from: cached)
        }

        if let inFlight = prefetchTasks[cacheKey], let record = await inFlight.value {
            return Self.content(from: record)
        }

        if let fetched = await queryAndCacheFromLRCLIB(for: track, cacheKey: cacheKey) {
            return Self.content(from: fetched)
        }
        return .notFound
    }

    private func queryAndCacheFromLRCLIB(for track: TrackInfo, cacheKey: String) async -> CachedLyricsRecord? {
        let cleanedTitle = LRCParser.cleanTrackTitle(track.name)
        let primaryArtist = Self.primaryArtistName(from: track.artist)

        do {
            if let exact = try await fetchExact(
                artist: primaryArtist,
                trackName: cleanedTitle,
                albumName: track.album,
                duration: track.duration
            ) {
                let record = CachedLyricsRecord(
                    artist: primaryArtist,
                    trackName: cleanedTitle,
                    albumName: track.album,
                    duration: track.duration,
                    instrumental: exact.instrumental ?? false,
                    syncedLyrics: exact.syncedLyrics,
                    plainLyrics: exact.plainLyrics,
                    isNotFound: false,
                    cachedAt: Date()
                )
                await LyricsCacheStore.shared.save(record, for: cacheKey)
                Self.logger.info("LRCLIB exact match for \(cleanedTitle, privacy: .public)")
                return record
            }

            // Fallback to /api/search when /api/get returns 404
            if let searched = try await fetchSearchFallback(
                artist: primaryArtist,
                trackName: cleanedTitle,
                duration: track.duration
            ) {
                let record = CachedLyricsRecord(
                    artist: primaryArtist,
                    trackName: cleanedTitle,
                    albumName: track.album,
                    duration: track.duration,
                    instrumental: searched.instrumental ?? false,
                    syncedLyrics: searched.syncedLyrics,
                    plainLyrics: searched.plainLyrics,
                    isNotFound: false,
                    cachedAt: Date()
                )
                await LyricsCacheStore.shared.save(record, for: cacheKey)
                Self.logger.info("LRCLIB search match for \(cleanedTitle, privacy: .public)")
                return record
            }

            // Definitive 404 / no match from server — cache negative result so offline repeats stay instant
            let emptyRecord = CachedLyricsRecord(
                artist: primaryArtist,
                trackName: cleanedTitle,
                albumName: track.album,
                duration: track.duration,
                instrumental: false,
                syncedLyrics: nil,
                plainLyrics: nil,
                isNotFound: true,
                cachedAt: Date()
            )
            await LyricsCacheStore.shared.save(emptyRecord, for: cacheKey)
            Self.logger.info("LRCLIB no lyrics found for \(cleanedTitle, privacy: .public)")
            return emptyRecord
        } catch {
            // Network/timeout failure — do NOT overwrite cache with permanent notFound
            Self.logger.warning("LRCLIB request failed for \(cleanedTitle, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private func fetchExact(
        artist: String,
        trackName: String,
        albumName: String,
        duration: TimeInterval
    ) async throws -> LRCLIBRecordDTO? {
        var components = URLComponents(string: "https://lrclib.net/api/get")!
        var items = [
            URLQueryItem(name: "artist_name", value: artist),
            URLQueryItem(name: "track_name", value: trackName)
        ]
        if !albumName.isEmpty {
            items.append(URLQueryItem(name: "album_name", value: albumName))
        }
        if duration > 0 {
            items.append(URLQueryItem(name: "duration", value: String(Int(duration.rounded()))))
        }
        components.queryItems = items

        guard let url = components.url else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 5.0
        request.setValue("Aura/1.0 (macOS)", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { return nil }
        if http.statusCode == 404 {
            return nil
        }
        guard (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(LRCLIBRecordDTO.self, from: data)
    }

    private func fetchSearchFallback(
        artist: String,
        trackName: String,
        duration: TimeInterval
    ) async throws -> LRCLIBRecordDTO? {
        var components = URLComponents(string: "https://lrclib.net/api/search")!
        let query = artist.isEmpty ? trackName : "\(artist) \(trackName)"
        components.queryItems = [URLQueryItem(name: "q", value: query)]

        guard let url = components.url else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 5.0
        request.setValue("Aura/1.0 (macOS)", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { return nil }
        if http.statusCode == 404 {
            return nil
        }
        guard (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }

        let candidates = try JSONDecoder().decode([LRCLIBRecordDTO].self, from: data)
        guard !candidates.isEmpty else { return nil }

        // Pick best match within 3 seconds of track duration
        let matchingDuration: [LRCLIBRecordDTO]
        if duration > 0 {
            matchingDuration = candidates.filter { item in
                guard let d = item.duration else { return false }
                return abs(d - duration) <= 3.0
            }
        } else {
            matchingDuration = candidates
        }

        guard !matchingDuration.isEmpty else { return nil }

        return matchingDuration.min { lhs, rhs in
            let lScore = priorityScore(lhs, targetDuration: duration)
            let rScore = priorityScore(rhs, targetDuration: duration)
            return lScore < rScore
        }
    }

    private func priorityScore(_ dto: LRCLIBRecordDTO, targetDuration: TimeInterval) -> Double {
        let hasSynced = !(dto.syncedLyrics ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasPlain = !(dto.plainLyrics ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let isInst = dto.instrumental == true

        let tierPenalty: Double
        if hasSynced {
            tierPenalty = 0.0
        } else if isInst {
            tierPenalty = 10.0
        } else if hasPlain {
            tierPenalty = 20.0
        } else {
            tierPenalty = 100.0
        }

        let durDiff = (targetDuration > 0 && dto.duration != nil) ? abs((dto.duration ?? 0) - targetDuration) : 0
        return tierPenalty + durDiff
    }

    private static func content(from record: CachedLyricsRecord) -> LyricsContent {
        if record.instrumental {
            return .instrumental
        }
        if let synced = record.syncedLyrics, !synced.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let parsed = LRCParser.parse(synced)
            if !parsed.isEmpty {
                return .synced(parsed)
            }
        }
        if let plain = record.plainLyrics, !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let lines = plain
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            if lines.contains(where: { !$0.isEmpty }) {
                return .plain(lines)
            }
        }
        return .notFound
    }

    static func cacheKey(for track: TrackInfo) -> String {
        let cleanTitle = LRCParser.cleanTrackTitle(track.name).lowercased()
        let artist = primaryArtistName(from: track.artist).lowercased()
        let dur = Int(track.duration.rounded())
        return "\(artist)|\(cleanTitle)|\(dur)"
    }

    private static func primaryArtistName(from artist: String) -> String {
        // Spotify sometimes returns "Artist A, Artist B"; keep trimmed full or first artist if needed
        let trimmed = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        if let commaRange = trimmed.range(of: ",") {
            let first = String(trimmed[..<commaRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !first.isEmpty { return first }
        }
        return trimmed
    }
}
