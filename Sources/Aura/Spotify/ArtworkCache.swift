import AppKit
import CryptoKit
import Foundation

final class CachedArtworkEntry: NSObject, @unchecked Sendable {
    let image: NSImage
    let palette: ArtworkPalette

    init(image: NSImage, palette: ArtworkPalette) {
        self.image = image
        self.palette = palette
    }
}

actor ArtworkCache {
    static let shared = ArtworkCache()

    private let memoryCache: NSCache<NSString, CachedArtworkEntry> = {
        let cache = NSCache<NSString, CachedArtworkEntry>()
        cache.countLimit = 40
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()

    private var inFlightTasks: [String: Task<CachedArtworkEntry?, Never>] = [:]
    private let diskDirectory: URL
    private let session: URLSession
    private let maxDiskFiles = 120

    init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        self.diskDirectory = caches.appendingPathComponent("Aura/Artwork", isDirectory: true)
        try? FileManager.default.createDirectory(at: diskDirectory, withIntermediateDirectories: true)

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 12
        config.requestCachePolicy = .returnCacheDataElseLoad
        config.urlCache = URLCache(memoryCapacity: 8 * 1024 * 1024, diskCapacity: 40 * 1024 * 1024)
        self.session = URLSession(configuration: config)
    }

    func cachedInMemory(for urlString: String) -> (NSImage, ArtworkPalette)? {
        guard !urlString.isEmpty,
              let entry = memoryCache.object(forKey: urlString as NSString) else {
            return nil
        }
        return (entry.image, entry.palette)
    }

    func prefetch(urlString: String) {
        guard !urlString.isEmpty else { return }
        if cachedInMemory(for: urlString) != nil { return }
        Task(priority: .utility) {
            _ = await fetch(urlString: urlString)
        }
    }

    func fetch(urlString: String) async -> (NSImage, ArtworkPalette)? {
        guard !urlString.isEmpty else { return nil }
        if let hit = cachedInMemory(for: urlString) {
            return hit
        }

        if let existing = inFlightTasks[urlString] {
            guard let entry = await existing.value else { return nil }
            return (entry.image, entry.palette)
        }

        let task = Task<CachedArtworkEntry?, Never>(priority: .userInitiated) { [weak self] in
            guard let self else { return nil }
            return await self.loadAndDecode(urlString: urlString)
        }
        inFlightTasks[urlString] = task
        let entry = await task.value
        inFlightTasks[urlString] = nil
        guard let entry else { return nil }
        return (entry.image, entry.palette)
    }

    private func loadAndDecode(urlString: String) async -> CachedArtworkEntry? {
        let diskURL = cacheFileURL(for: urlString)

        if let data = try? Data(contentsOf: diskURL),
           let decoded = decodeAndExtract(data: data) {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: diskURL.path)
            let entry = storeInMemory(urlString: urlString, image: decoded.0, palette: decoded.1, byteCount: data.count)
            return entry
        }

        guard let url = URL(string: urlString) else { return nil }
        do {
            let (data, response) = try await session.data(from: url)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                return nil
            }
            guard let decoded = decodeAndExtract(data: data) else { return nil }
            try? data.write(to: diskURL, options: [.atomic])
            let entry = storeInMemory(urlString: urlString, image: decoded.0, palette: decoded.1, byteCount: data.count)
            pruneDiskCacheIfNeeded()
            return entry
        } catch {
            return nil
        }
    }

    private func decodeAndExtract(data: Data) -> (NSImage, ArtworkPalette)? {
        guard let image = NSImage(data: data), image.isValid else { return nil }
        let palette = ArtworkPalette.extract(from: image)
        return (image, palette)
    }

    @discardableResult
    private func storeInMemory(urlString: String, image: NSImage, palette: ArtworkPalette, byteCount: Int) -> CachedArtworkEntry {
        let cost = max(byteCount, 256 * 1024)
        let entry = CachedArtworkEntry(image: image, palette: palette)
        memoryCache.setObject(entry, forKey: urlString as NSString, cost: cost)
        return entry
    }

    private func cacheFileURL(for urlString: String) -> URL {
        let digest = SHA256.hash(data: Data(urlString.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return diskDirectory.appendingPathComponent("\(hex).img")
    }

    private func pruneDiskCacheIfNeeded() {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: diskDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ), urls.count > maxDiskFiles else {
            return
        }

        let sorted = urls.sorted { lhs, rhs in
            let lDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return lDate < rDate
        }

        let removeCount = urls.count - maxDiskFiles
        for url in sorted.prefix(removeCount) {
            try? fm.removeItem(at: url)
        }
    }
}
