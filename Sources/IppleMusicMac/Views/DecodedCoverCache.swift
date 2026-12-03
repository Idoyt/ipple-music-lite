import Accelerate
import AppKit
import ImageIO
import UniformTypeIdentifiers
import os

/// Immutable pixels shared by views and preloads. Presentation size belongs to the view,
/// not to a shared, mutable NSImage with its own drawing caches.
final class DecodedCoverBitmap: @unchecked Sendable {
    let cgImage: CGImage
    init(_ cgImage: CGImage) { self.cgImage = cgImage }
}

/// Thread-safe decoded cover cache backed by `OSAllocatedUnfairLock`.
/// Synchronous RAM lookups take ~30ns on any thread (including Main Thread), while disk reads,
/// network fetches, decoding, prefetching, and cache writes run 100% off `@MainActor`.
final class DecodedCoverCache: @unchecked Sendable {
    enum DecodeTiming: Hashable, Sendable {
        case onDisplay
        case immediate
        var cachesImmediately: Bool { self == .immediate }
    }

    struct Identity: Hashable, Sendable {
        var origin: String
        var accountID: String
        var sourceID: String
        var sourceVersion: Int64
        var coverID: String
        var revision: Int
    }

    private struct Key: Hashable, Sendable {
        let identity: Identity
        let pixels: Int
        let blurred: Bool
        let timing: DecodeTiming
    }

    private final class Entry {
        weak var image: DecodedCoverBitmap?
        var used: UInt64
        init(_ image: DecodedCoverBitmap, used: UInt64) {
            self.image = image
            self.used = used
        }
    }

    /// Cancellation marks demand immediately, even before the request map is updated.
    private final class Demand: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock<Set<UUID>>(initialState: [])
        var isNeeded: Bool { lock.withLock { !$0.isEmpty } }
        func add(_ id: UUID) { _ = lock.withLock { $0.insert(id) } }
        func addIfNeeded(_ id: UUID) -> Bool {
            lock.withLock { consumers in
                guard !consumers.isEmpty else { return false }
                consumers.insert(id)
                return true
            }
        }
        func remove(_ id: UUID) { _ = lock.withLock { $0.remove(id) } }
        func clear() { lock.withLock { $0.removeAll() } }
    }

    private struct Request: Sendable {
        let id = UUID()
        let demand: Demand
        let task: Task<DecodedCoverBitmap?, Never>
    }

    private struct State: @unchecked Sendable {
        var images: [Key: Entry] = [:]
        var retainedMedium: [Key: (image: DecodedCoverBitmap, used: UInt64)] = [:]
        var retainedThumbnails: [Key: (image: DecodedCoverBitmap, used: UInt64)] = [:]
        var requests: [Key: Request] = [:]
        var useCounter: UInt64 = 0
    }

    static let shared = DecodedCoverCache(strongRetentionLimit: 96, thumbnailRetentionLimit: 1024)
    private let entryLimit: Int
    private let strongRetentionLimit: Int
    private let thumbnailRetentionLimit: Int
    private let state = OSAllocatedUnfairLock<State>(initialState: State())

    init(entryLimit: Int = 1_024, strongRetentionLimit: Int = 0, thumbnailRetentionLimit: Int? = nil) {
        self.entryLimit = max(1, entryLimit)
        self.strongRetentionLimit = max(0, strongRetentionLimit)
        self.thumbnailRetentionLimit = max(0, thumbnailRetentionLimit ?? strongRetentionLimit)
    }

    var indexedImageCount: Int { state.withLock { $0.images.count } }

    func cachedImage(
        for identity: Identity, maximumPixelSize: Int, timing: DecodeTiming = .immediate
    ) -> DecodedCoverBitmap? {
        let pixels = min(640, max(1, maximumPixelSize))
        let key = Key(identity: identity, pixels: pixels, blurred: false, timing: timing)
        return state.withLock { s in
            if let hit = lookupRetained(key, in: &s) {
                return hit
            }
            if let entry = s.images[key], let image = entry.image {
                s.useCounter &+= 1
                entry.used = s.useCounter
                retainIfEligible(key, image: image, in: &s)
                return image
            }
            return nil
        }
    }

    func image(
        for identity: Identity, maximumPixelSize: Int, timing: DecodeTiming = .immediate,
        highPriority: Bool = false,
        loadPreScaled: (@Sendable () async -> Data?)? = nil,
        storePreScaled: (@Sendable (Data) async -> Void)? = nil,
        load: @escaping @Sendable () async throws -> Data
    ) async -> DecodedCoverBitmap? {
        // Keep list thumbnails separate from the 640 px covers used by the two animated players.
        let pixels = min(640, max(1, maximumPixelSize))
        let priority: TaskPriority = highPriority ? .userInitiated : .utility
        return await sharedImage(
            for: Key(identity: identity, pixels: pixels, blurred: false, timing: timing),
            priority: priority
        ) {
            demand in
            // Fast path: pre-scaled thumbnail already persisted in secondary disk cache (~2KB, ~8x faster decode).
            if pixels <= 96, let loadPreScaled, let thumbData = await loadPreScaled(),
               !Task.isCancelled, demand.isNeeded
            {
                let acquired = await DecodeLimiter.shared.acquire(highPriority: highPriority)
                guard acquired else { return nil }
                let decoded: CGImage?
                if !Task.isCancelled && demand.isNeeded {
                    decoded = autoreleasepool {
                        demand.isNeeded
                            ? decodedCoverDirect(thumbData, maximumPixelSize: pixels, timing: timing)
                            : nil
                    }
                } else {
                    decoded = nil
                }
                await DecodeLimiter.shared.release()
                if !Task.isCancelled, demand.isNeeded, let decoded {
                    return DecodedCoverBitmap(decoded)
                }
            }

            guard let data = try? await load(), !Task.isCancelled, demand.isNeeded else { return nil }
            let acquired = await DecodeLimiter.shared.acquire(highPriority: highPriority)
            guard acquired else { return nil }
            let decoded: CGImage?
            if !Task.isCancelled && demand.isNeeded {
                decoded = autoreleasepool {
                    demand.isNeeded ? decodedCoverThumbnail(data, maximumPixelSize: pixels, timing: timing) : nil
                }
            } else {
                decoded = nil
            }
            await DecodeLimiter.shared.release()
            guard !Task.isCancelled, demand.isNeeded, let decoded else { return nil }

            // Off-critical-path: persist the pre-scaled thumbnail for future cold launches & large playlists.
            if pixels <= 96, let storePreScaled {
                Task.detached(priority: .background) {
                    let encoded: Data? = autoreleasepool { encodedThumbnailData(decoded) }
                    if let encoded {
                        await storePreScaled(encoded)
                    }
                }
            }
            return DecodedCoverBitmap(decoded)
        }
    }

    func blurredImage(for identity: Identity, original: DecodedCoverBitmap) async -> DecodedCoverBitmap? {
        await sharedImage(
            for: Key(identity: identity, pixels: 256, blurred: true, timing: .immediate),
            priority: Task.currentPriority
        ) { demand in
            let sharp = original.cgImage
            let acquired = await DecodeLimiter.shared.acquire()
            guard acquired else { return nil }
            let decoded: CGImage?
            if !Task.isCancelled && demand.isNeeded {
                decoded = autoreleasepool {
                    demand.isNeeded ? fastBlurredCGImage(sharp, maxDimension: 256, kernelWidth: 27) : nil
                }
            } else {
                decoded = nil
            }
            await DecodeLimiter.shared.release()
            guard !Task.isCancelled, demand.isNeeded, let decoded else { return nil }
            return DecodedCoverBitmap(decoded)
        }
    }

    func reset() {
        let activeRequests: [Request] = state.withLock { s in
            let reqs = Array(s.requests.values)
            s.requests.removeAll()
            s.images.removeAll()
            s.retainedMedium.removeAll()
            s.retainedThumbnails.removeAll()
            return reqs
        }
        for request in activeRequests {
            request.demand.clear()
            request.task.cancel()
        }
    }

    private func lookupRetained(_ key: Key, in s: inout State) -> DecodedCoverBitmap? {
        if key.pixels <= 96 {
            if let hit = s.retainedThumbnails[key] {
                s.useCounter &+= 1
                s.retainedThumbnails[key] = (hit.image, s.useCounter)
                return hit.image
            }
            return nil
        }
        if let hit = s.retainedMedium[key] {
            s.useCounter &+= 1
            s.retainedMedium[key] = (hit.image, s.useCounter)
            return hit.image
        }
        return nil
    }

    private func retainIfEligible(_ key: Key, image: DecodedCoverBitmap, in s: inout State) {
        guard !key.blurred, key.pixels <= 360 else { return }
        s.useCounter &+= 1
        if key.pixels <= 96 {
            guard thumbnailRetentionLimit > 0 else { return }
            s.retainedThumbnails[key] = (image, s.useCounter)
            if s.retainedThumbnails.count > thumbnailRetentionLimit + 64 {
                let ordered = s.retainedThumbnails.sorted { $0.value.used < $1.value.used }
                let dropCount = s.retainedThumbnails.count - thumbnailRetentionLimit
                for entry in ordered.prefix(dropCount) {
                    s.retainedThumbnails.removeValue(forKey: entry.key)
                }
            }
        } else {
            guard strongRetentionLimit > 0 else { return }
            s.retainedMedium[key] = (image, s.useCounter)
            if s.retainedMedium.count > strongRetentionLimit,
               let oldest = s.retainedMedium.min(by: { $0.value.used < $1.value.used })?.key
            {
                s.retainedMedium.removeValue(forKey: oldest)
            }
        }
    }

    private func sharedImage(
        for key: Key,
        priority: TaskPriority,
        load: @escaping @Sendable (Demand) async -> DecodedCoverBitmap?
    ) async -> DecodedCoverBitmap? {
        guard !Task.isCancelled else { return nil }
        let consumer = UUID()
        enum Lookup {
            case hit(DecodedCoverBitmap)
            case flight(Request, cancelledPrevious: Task<DecodedCoverBitmap?, Never>?)
        }
        let lookup: Lookup = state.withLock { s in
            s.useCounter &+= 1
            if let retained = lookupRetained(key, in: &s) {
                return .hit(retained)
            }
            if let entry = s.images[key], let image = entry.image {
                entry.used = s.useCounter
                retainIfEligible(key, image: image, in: &s)
                return .hit(image)
            }
            if let existing = s.requests[key], !existing.task.isCancelled, existing.demand.addIfNeeded(consumer) {
                return .flight(existing, cancelledPrevious: nil)
            }
            let prev = s.requests[key]?.task
            let demand = Demand()
            demand.add(consumer)
            let req = Request(
                demand: demand,
                task: Task.detached(priority: priority) {
                    guard demand.isNeeded, !Task.isCancelled else { return nil }
                    return await load(demand)
                })
            s.requests[key] = req
            return .flight(req, cancelledPrevious: prev)
        }
        switch lookup {
        case .hit(let image):
            return image
        case .flight(let request, let cancelledPrevious):
            cancelledPrevious?.cancel()
            let image = await withTaskCancellationHandler {
                await request.task.value
            } onCancel: { [weak self] in
                request.demand.remove(consumer)
                self?.cancelIfUnneeded(key, requestID: request.id)
            }
            defer { request.demand.remove(consumer) }
            if Task.isCancelled {
                request.demand.remove(consumer)
                cancelIfUnneeded(key, requestID: request.id)
                return nil
            }
            state.withLock { s in
                if s.requests[key]?.id == request.id {
                    s.requests[key] = nil
                    if let image, !request.task.isCancelled {
                        if s.images.count >= entryLimit {
                            s.images = s.images.filter { $0.value.image != nil }
                            if s.images.count >= entryLimit,
                               let oldest = s.images.min(by: { $0.value.used < $1.value.used })?.key
                            {
                                s.images[oldest] = nil
                            }
                        }
                        s.useCounter &+= 1
                        s.images[key] = Entry(image, used: s.useCounter)
                        retainIfEligible(key, image: image, in: &s)
                    }
                }
            }
            return request.task.isCancelled ? nil : image
        }
    }

    private func cancelIfUnneeded(_ key: Key, requestID: UUID) {
        let taskToCancel: Task<DecodedCoverBitmap?, Never>? = state.withLock { s in
            guard let request = s.requests[key], request.id == requestID, !request.demand.isNeeded else { return nil }
            s.requests[key] = nil
            return request.task
        }
        taskToCancel?.cancel()
    }
}

private func decodedCoverDirect(
    _ data: Data, maximumPixelSize: Int, timing: DecodedCoverCache.DecodeTiming
) -> CGImage? {
    guard
        let source = CGImageSourceCreateWithData(
            data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
    else { return nil }
    guard let raw = CGImageSourceCreateImageAtIndex(
        source, 0,
        [kCGImageSourceShouldCache: false] as CFDictionary)
    else { return nil }
    let maxSide = max(raw.width, raw.height)
    guard maxSide > 0, maxSide <= maximumPixelSize + 4 else {
        return decodedCoverThumbnail(data, maximumPixelSize: maximumPixelSize, timing: timing)
    }
    // Eagerly decode into a plain BGRA8888 bitmap off the main thread so CoreAnimation
    // never invokes AppleJPEGReadPlugin::copyIOSurfaceImp during CA::Transaction::commit.
    let w = raw.width
    let h = raw.height
    let bytesPerRow = ((w * 4) + 15) & ~15
    let colorSpace = raw.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    guard let ctx = CGContext(
        data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: bytesPerRow,
        space: colorSpace, bitmapInfo: bitmapInfo)
    else { return raw }
    ctx.draw(raw, in: CGRect(x: 0, y: 0, width: w, height: h))
    return ctx.makeImage() ?? raw
}

private func encodedThumbnailData(_ image: CGImage) -> Data? {
    let hasAlpha: Bool
    switch image.alphaInfo {
    case .none, .noneSkipFirst, .noneSkipLast:
        hasAlpha = false
    default:
        hasAlpha = true
    }
    let uti = (hasAlpha ? UTType.png : UTType.jpeg).identifier as CFString
    let out = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(out, uti, 1, nil) else { return nil }
    let opts: CFDictionary? = hasAlpha
        ? nil
        : ([kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
    CGImageDestinationAddImage(dest, image, opts)
    guard CGImageDestinationFinalize(dest), out.length > 0 else { return nil }
    return out as Data
}

private func decodedCoverThumbnail(
    _ data: Data, maximumPixelSize: Int, timing: DecodedCoverCache.DecodeTiming
) -> CGImage? {
    guard
        let source = CGImageSourceCreateWithData(
            data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
    else { return nil }
    return CGImageSourceCreateThumbnailAtIndex(
        source, 0,
        [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: timing.cachesImmediately,
            kCGImageSourceThumbnailMaxPixelSize: maximumPixelSize,
        ] as CFDictionary)
}

/// Bounds concurrent ImageIO / vImage cover decodes so startup bursts don't saturate every CPU core,
/// while letting visible on-screen covers jump ahead of background prefetch tasks.
private actor DecodeLimiter {
    static let shared = DecodeLimiter(limit: 4)
    private let limit: Int
    private var active = 0
    private var waiters: [(id: UUID, highPriority: Bool, continuation: CheckedContinuation<Bool, Never>)] = []

    init(limit: Int) { self.limit = max(1, limit) }

    func acquire(highPriority: Bool = false) async -> Bool {
        if Task.isCancelled { return false }
        if active < limit {
            active += 1
            return true
        }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                } else if active < limit {
                    active += 1
                    continuation.resume(returning: true)
                } else if highPriority {
                    if let firstLow = waiters.firstIndex(where: { !$0.highPriority }) {
                        waiters.insert((id, true, continuation), at: firstLow)
                    } else {
                        waiters.append((id, true, continuation))
                    }
                } else {
                    waiters.append((id, false, continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    private func cancelWaiter(_ id: UUID) {
        if let index = waiters.firstIndex(where: { $0.id == id }) {
            let waiter = waiters.remove(at: index)
            waiter.continuation.resume(returning: false)
        }
    }

    func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.continuation.resume(returning: true)
            return
        }
        active = max(0, active - 1)
    }
}

/// Pure Accelerate 3-pass box blur approximating Gaussian blur in <1 ms without initializing
/// CoreImage / Metal shader libraries on startup.
func fastBlurredCGImage(_ source: CGImage, maxDimension: Int = 256, kernelWidth: Int = 27) -> CGImage? {
    let maxSide = max(source.width, source.height)
    guard maxSide > 0 else { return nil }
    let scale = min(1.0, CGFloat(maxDimension) / CGFloat(maxSide))
    let width = max(1, Int((CGFloat(source.width) * scale).rounded()))
    let height = max(1, Int((CGFloat(source.height) * scale).rounded()))
    let bytesPerRow = width * 4
    let byteCount = bytesPerRow * height
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

    let bufA = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 16)
    let bufB = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 16)
    defer {
        bufA.deallocate()
        bufB.deallocate()
    }

    guard let drawContext = CGContext(
        data: bufA, width: width, height: height, bitsPerComponent: 8,
        bytesPerRow: bytesPerRow, space: colorSpace, bitmapInfo: bitmapInfo)
    else { return nil }
    drawContext.interpolationQuality = .low
    drawContext.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))

    var vA = vImage_Buffer(data: bufA, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: bytesPerRow)
    var vB = vImage_Buffer(data: bufB, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: bytesPerRow)
    let kernel = UInt32(max(3, min(width, height) > 3 ? (kernelWidth | 1) : 3))
    let flags = vImage_Flags(kvImageEdgeExtend)

    let tempSize = vImageBoxConvolve_ARGB8888(
        &vA, &vB, nil, 0, 0, kernel, kernel, nil, flags | vImage_Flags(kvImageGetTempBufferSize))
    guard tempSize >= 0 else { return nil }
    let temp = tempSize > 0 ? UnsafeMutableRawPointer.allocate(byteCount: tempSize, alignment: 16) : nil
    defer { temp?.deallocate() }

    guard vImageBoxConvolve_ARGB8888(&vA, &vB, temp, 0, 0, kernel, kernel, nil, flags) == kvImageNoError,
        vImageBoxConvolve_ARGB8888(&vB, &vA, temp, 0, 0, kernel, kernel, nil, flags) == kvImageNoError,
        vImageBoxConvolve_ARGB8888(&vA, &vB, temp, 0, 0, kernel, kernel, nil, flags) == kvImageNoError
    else { return nil }

    guard let outContext = CGContext(
        data: bufB, width: width, height: height, bitsPerComponent: 8,
        bytesPerRow: bytesPerRow, space: colorSpace, bitmapInfo: bitmapInfo)
    else { return nil }
    return outContext.makeImage()
}
