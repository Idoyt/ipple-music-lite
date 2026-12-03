import CryptoKit
import Foundation
import ImageIO

public enum MediaCacheKind: String, Sendable, CaseIterable { case cover, lyrics, audio }

private final class MediaCacheEpoch: @unchecked Sendable {
    private let lock = NSLock()
    private var revision = 0
    var value: Int { lock.withLock { revision } }
    func advance() { lock.withLock { revision += 1 } }
}

/// One disk budget and one LRU for covers, complete lyrics and bounded audio segments.
public actor MediaDiskCache {
    public static let bytesPerMegabyte: Int64 = 1_048_576
    public static let defaultBytes: Int64 = 5 * 1_073_741_824
    public static let maximumBytes: Int64 = 1_099_511_627_776
    public struct Statistics: Sendable {
        public let usedBytes: Int64
        public let limitBytes: Int64
        public let count: Int
        public let coverBytes: Int64
        public let lyricsBytes: Int64
        public let audioBytes: Int64
    }
    private struct Configuration: Codable {
        var version = 3
        var limitBytes: Int64
    }
    private struct Entry {
        var kind: MediaCacheKind
        var size: Int64
        var accessed: Date
    }
    private struct Flight {
        var id = UUID()
        var task: Task<Data, any Error>
    }
    private struct LyricFlight {
        var id = UUID()
        var task: Task<SourceLyrics, any Error>
    }
    private let directory: URL
    private let legacyDirectory: URL?
    private var entries: [String: Entry] = [:]
    private var flights: [String: Flight] = [:]
    private var lyricFlights: [String: LyricFlight] = [:]
    private var ownerKeyCache: [String: String] = [:]
    private var limitBytes = defaultBytes
    private var usedBytes: Int64 = 0
    private var loaded = false
    private var revision = 0
    private nonisolated let epoch = MediaCacheEpoch()
    public nonisolated func token() -> Int { epoch.value }

    public init(directory: URL, legacyDirectory: URL? = nil) {
        self.directory = directory
        self.legacyDirectory = legacyDirectory
    }

    public func statistics() throws -> Statistics {
        try load()
        func bytes(_ kind: MediaCacheKind) -> Int64 {
            entries.values.filter { $0.kind == kind }.reduce(0) { $0 + $1.size }
        }
        return Statistics(
            usedBytes: usedBytes, limitBytes: limitBytes, count: entries.count,
            coverBytes: bytes(.cover), lyricsBytes: bytes(.lyrics), audioBytes: bytes(.audio))
    }
    public func setLimit(bytes: Int64) throws {
        guard (0...Self.maximumBytes).contains(bytes) else {
            throw MusicAPIError(status: 0, code: "INVALID_CACHE_LIMIT")
        }
        try load()
        try JSONEncoder().encode(Configuration(limitBytes: bytes)).write(
            to: directory.appendingPathComponent("config.json"), options: .atomic)
        limitBytes = bytes
        cancelPending()
        try trim(to: bytes)
    }
    public func clear() throws {
        try load()
        cancelPending()
        for key in Array(entries.keys) { try remove(key) }
    }
    private nonisolated static func hexString(_ digest: SHA256.Digest) -> String {
        let hex: [UInt8] = Array("0123456789abcdef".utf8)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(64)
        for byte in digest {
            bytes.append(hex[Int(byte >> 4)])
            bytes.append(hex[Int(byte & 0x0F)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    public nonisolated static func ownerKey(server: String, account: String) -> String {
        hexString(SHA256.hash(data: Data((server + "\u{0}" + account).utf8)))
    }

    public func clear(owner: String) throws {
        guard owner.count == 64, owner.allSatisfy(\.isHexDigit) else { throw MusicAPIError(status: 400, code: "INVALID_INPUT") }
        try load()
        cancelPending()
        // Pre-ownership cache files cannot be attributed after logout. The confirmation explains their removal.
        for key in Array(entries.keys) where !key.contains("-") || key.hasPrefix(owner + "-") {
            try remove(key)
        }
    }

    private func cancelPending() {
        revision += 1
        epoch.advance()
        for value in flights.values { value.task.cancel() }
        flights = [:]
        for value in lyricFlights.values { value.task.cancel() }
        lyricFlights = [:]
    }

    /// Fast read-only probe for an already-persisted entry (used by secondary thumbnail cache).
    public func cachedData(kind: MediaCacheKind = .cover, namespace: [String]) -> Data? {
        do { try load() } catch { return nil }
        guard let key = try? key(kind, namespace) else { return nil }
        return try? read(key, kind: kind)
    }

    /// Persists a derived asset (e.g., pre-scaled 76px cover thumbnail) if the cache epoch has not changed.
    public func storeDerived(
        _ data: Data, kind: MediaCacheKind = .cover, namespace: [String], expectedToken: Int
    ) {
        guard expectedToken == epoch.value, !data.isEmpty else { return }
        do { try load() } catch { return }
        guard expectedToken == epoch.value, limitBytes > 0 else { return }
        guard kind == .cover ? Self.hasValidCoverHeader(data) : valid(data, kind: kind) else { return }
        guard let key = try? key(kind, namespace), entries[key] == nil else { return }
        try? insert(data, key: key, kind: kind)
    }

    public func data(
        kind: MediaCacheKind = .cover, namespace: [String], replacing: Bool = false, token: Int? = nil,
        load loader: @escaping @Sendable () async throws -> Data
    ) async throws -> Data {
        if let token, token != revision { throw CancellationError() }
        do { try load() } catch { return try await loader() }
        let key = try key(kind, namespace)
        if !replacing, let data = try? read(key, kind: kind) { return data }
        if let flight = flights[key] {
            if !replacing, !flight.task.isCancelled {
                if kind == .audio {
                    return try await withTaskCancellationHandler {
                        try await flight.task.value
                    } onCancel: {
                        flight.task.cancel()
                    }
                }
                return try await flight.task.value
            }
            flight.task.cancel()
        }
        let expected = revision
        let flight = Flight(task: Task { try await loader() })
        flights[key] = flight
        do {
            let data: Data
            if kind == .audio {
                data = try await withTaskCancellationHandler {
                    try await flight.task.value
                } onCancel: {
                    flight.task.cancel()
                }
            } else {
                data = try await flight.task.value
            }
            let ownsFlight = flights[key]?.id == flight.id
            if ownsFlight { flights[key] = nil }
            if ownsFlight, revision == expected, !flight.task.isCancelled, valid(data, kind: kind) {
                try? insert(data, key: key, kind: kind)
            }
            return data
        } catch {
            if flights[key]?.id == flight.id { flights[key] = nil }
            throw error
        }
    }

    /// Cache complete lyrics without double-decoding on hits or re-decoding on misses.
    public func lyrics(
        namespace: [String], load loader: @escaping @Sendable () async throws -> SourceLyrics
    ) async throws -> SourceLyrics {
        do { try load() } catch { return try await loader() }
        let key = try key(.lyrics, namespace)
        if let data = try? read(key, kind: .lyrics, validating: false) {
            if let lyric = try? MusicJSON.decoder().decode(SourceLyrics.self, from: data),
                !lyric.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                return lyric
            }
            try? remove(key)
        }
        if let flight = lyricFlights[key], !flight.task.isCancelled {
            return try await flight.task.value
        }
        let expected = revision
        let flight = LyricFlight(task: Task { try await loader() })
        lyricFlights[key] = flight
        do {
            let lyric = try await flight.task.value
            let ownsFlight = lyricFlights[key]?.id == flight.id
            if ownsFlight { lyricFlights[key] = nil }
            if ownsFlight, revision == expected, !flight.task.isCancelled,
                !lyric.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                let encoded = try? MusicJSON.encoder().encode(lyric),
                !encoded.isEmpty, encoded.count <= 16 * 1_024 * 1_024
            {
                try? insert(encoded, key: key, kind: .lyrics)
            }
            return lyric
        } catch {
            if lyricFlights[key]?.id == flight.id { lyricFlights[key] = nil }
            throw error
        }
    }

    public func audioSegments(namespace: [String]) throws -> [AudioCacheSegment] {
        try load()
        return try [AudioCacheSlot.prefix, .interrupted].compactMap { slot in
            let key = try key(.audio, namespace + [slot.rawValue])
            // Decode/validate the bounded payload once, rather than once in read() and again here.
            guard let data = try read(key, kind: .audio, validating: false) else { return nil }
            guard let segment = AudioCacheSegment.decode(from: data), segment.isValid else {
                try? remove(key)
                return nil
            }
            return segment
        }
    }
    public func invalidateAudio(namespace: [String]) throws {
        try load()
        for slot in [AudioCacheSlot.prefix, .interrupted] { try remove(key(.audio, namespace + [slot.rawValue])) }
    }
    public func canStoreAudio() throws -> Bool {
        try load()
        return limitBytes > 0
    }

    private func read(_ key: String, kind: MediaCacheKind, validating: Bool = true) throws -> Data? {
        guard let existing = entries[key] else { return nil }
        guard let data = try? Data(contentsOf: file(key)), !data.isEmpty,
            data.count <= (kind == .audio ? 48 : 16) * 1_024 * 1_024,
            !validating || (kind == .cover ? Self.hasValidCoverHeader(data) : valid(data, kind: kind))
        else {
            try? remove(key)
            return nil
        }
        let now = Date()
        entries[key]?.accessed = now
        if now.timeIntervalSince(existing.accessed) >= 60 {
            try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file(key).path)
        }
        return data
    }

    private func cachedOwnerKey(server: String, account: String) -> String {
        let lookup = server + "\u{0}" + account
        if let cached = ownerKeyCache[lookup] { return cached }
        let computed = Self.hexString(SHA256.hash(data: Data(lookup.utf8)))
        ownerKeyCache[lookup] = computed
        return computed
    }

    private func key(_ kind: MediaCacheKind, _ namespace: [String]) throws -> String {
        let digest = Self.hexString(SHA256.hash(data: try JSONEncoder().encode(namespace)))
        let legacy = digest + "." + kind.rawValue
        guard namespace.count >= 2 else { return legacy }
        let scoped = cachedOwnerKey(server: namespace[0], account: namespace[1]) + "-" + legacy
        if let entry = entries[legacy], entries[scoped] == nil {
            try FileManager.default.moveItem(at: file(legacy), to: file(scoped))
            entries[legacy] = nil
            entries[scoped] = entry
        }
        return scoped
    }
    private func file(_ key: String) -> URL { directory.appendingPathComponent(key, isDirectory: false) }
    private func fileSize(_ url: URL) throws -> Int64 {
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .totalFileAllocatedSizeKey])
        return Int64(max(values.fileSize ?? 0, values.totalFileAllocatedSize ?? 0))
    }
    private nonisolated static func hasValidCoverHeader(_ data: Data) -> Bool {
        guard data.count >= 12 else { return false }
        return data.withUnsafeBytes { raw -> Bool in
            guard let b = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
            // JPEG: FF D8 FF
            if b[0] == 0xFF && b[1] == 0xD8 && b[2] == 0xFF { return true }
            // PNG: 89 50 4E 47 0D 0A 1A 0A
            if b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E && b[3] == 0x47
                && b[4] == 0x0D && b[5] == 0x0A && b[6] == 0x1A && b[7] == 0x0A { return true }
            // WebP: RIFF....WEBP
            if b[0] == 0x52 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x46
                && b[8] == 0x57 && b[9] == 0x45 && b[10] == 0x42 && b[11] == 0x50 { return true }
            // GIF87a / GIF89a
            if b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x38
                && (b[4] == 0x37 || b[4] == 0x39) && b[5] == 0x61 { return true }
            // ISO BMFF (HEIC / AVIF): ....ftyp
            if b[4] == 0x66 && b[5] == 0x74 && b[6] == 0x79 && b[7] == 0x70 { return true }
            // BMP / TIFF
            if (b[0] == 0x42 && b[1] == 0x4D)
                || (b[0] == 0x49 && b[1] == 0x49 && b[2] == 0x2A && b[3] == 0x00)
                || (b[0] == 0x4D && b[1] == 0x4D && b[2] == 0x00 && b[3] == 0x2A) { return true }
            return false
        }
    }
    private func valid(_ data: Data, kind: MediaCacheKind) -> Bool {
        guard !data.isEmpty, data.count <= (kind == .audio ? 48 : 16) * 1_024 * 1_024 else { return false }
        switch kind {
        case .cover:
            return CGImageSourceCreateWithData(data as CFData, nil).map { CGImageSourceGetCount($0) > 0 } ?? false
        case .lyrics:
            guard let lyric = try? MusicJSON.decoder().decode(SourceLyrics.self, from: data) else { return false }
            return !lyric.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .audio: return AudioCacheSegment.isValidEncoded(data)
        }
    }
    private func load() throws {
        guard !loaded else { return }
        let fm = FileManager.default
        if !fm.fileExists(atPath: directory.path), let legacyDirectory, fm.fileExists(atPath: legacyDirectory.path) {
            try fm.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: legacyDirectory, to: directory)
        }
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let configURL = directory.appendingPathComponent("config.json")
        var needsConfigWrite = true
        if let data = try? Data(contentsOf: configURL),
            let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let limit = raw["limitBytes"] as? NSNumber
        {
            let old = limit.int64Value
            let version = (raw["version"] as? NSNumber)?.intValue ?? 1
            if version < 3, (version == 1 && old == 2_000_000_000) || (version == 2 && old == 5_000_000_000) {
                limitBytes = Self.defaultBytes
            } else if version < 3, old >= 0, old <= 1_000_000_000_000, old % 1_000_000 == 0 {
                limitBytes = min((old / 1_000_000) * Self.bytesPerMegabyte, Self.maximumBytes)
            } else {
                limitBytes = min(max(old, 0), Self.maximumBytes)
                if version == 3 && limitBytes == old { needsConfigWrite = false }
            }
        }
        entries = [:]
        usedBytes = 0
        let scanKeys: Set<URLResourceKey> = [
            .isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey,
            .fileSizeKey, .totalFileAllocatedSizeKey,
        ]
        for url in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(scanKeys)) {
            let values = try url.resourceValues(forKeys: scanKeys)
            guard values.isRegularFile == true, values.isSymbolicLink != true else { continue }
            if url.pathExtension == "partial" {
                try? fm.removeItem(at: url)
                continue
            }
            guard let kind = MediaCacheKind(rawValue: url.pathExtension),
                [64, 129].contains(url.deletingPathExtension().lastPathComponent.count)
            else { continue }
            let size = Int64(max(values.fileSize ?? 0, values.totalFileAllocatedSize ?? 0))
            entries[url.lastPathComponent] = Entry(
                kind: kind, size: size, accessed: values.contentModificationDate ?? .distantPast)
            usedBytes += size
        }
        try trim(to: limitBytes)
        if needsConfigWrite {
            try JSONEncoder().encode(Configuration(limitBytes: limitBytes)).write(to: configURL, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
        }
        loaded = true
    }
    private func insert(_ data: Data, key: String, kind: MediaCacheKind) throws {
        let reservation = Int64(data.count) + 16_384
        guard limitBytes > 0, reservation <= limitBytes else { return }
        try trim(to: limitBytes - reservation)
        try remove(key)
        let url = file(key)
        do {
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            let size = try fileSize(url)
            entries[key] = Entry(kind: kind, size: size, accessed: Date())
            usedBytes += size
            try trim(to: limitBytes)
        } catch {
            if entries[key] == nil { try? FileManager.default.removeItem(at: url) }
            throw error
        }
    }
    private func trim(to target: Int64) throws {
        guard usedBytes > target else { return }
        for (key, _) in entries.sorted(by: { $0.value.accessed < $1.value.accessed }) {
            guard usedBytes > target else { break }
            try remove(key)
        }
    }
    private func remove(_ key: String) throws {
        guard let entry = entries[key] else { return }
        if FileManager.default.fileExists(atPath: file(key).path) { try FileManager.default.removeItem(at: file(key)) }
        entries[key] = nil
        usedBytes -= entry.size
    }
}
