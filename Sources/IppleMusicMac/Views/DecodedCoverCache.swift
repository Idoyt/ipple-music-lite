import Accelerate
import AppKit
import ImageIO

/// Immutable pixels shared by views and preloads. Presentation size belongs to the view,
/// not to a shared, mutable NSImage with its own drawing caches.
@MainActor
final class DecodedCoverBitmap {
    let cgImage: CGImage
    init(_ cgImage: CGImage) { self.cgImage = cgImage }
}

/// Views and the small playback preloader own the pixels. This index only shares those live images.
@MainActor
final class DecodedCoverCache {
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

    @MainActor private final class Result {
        let image: DecodedCoverBitmap
        init(_ image: DecodedCoverBitmap) { self.image = image }
    }

    /// Cancellation marks demand immediately, even before the main actor can remove the request.
    private final class Demand: @unchecked Sendable {
        private let lock = NSLock()
        private var consumers: Set<UUID> = []
        var isNeeded: Bool { lock.withLock { !consumers.isEmpty } }
        func add(_ id: UUID) { _ = lock.withLock { consumers.insert(id) } }
        func addIfNeeded(_ id: UUID) -> Bool {
            lock.withLock {
                guard !consumers.isEmpty else { return false }
                consumers.insert(id)
                return true
            }
        }
        func remove(_ id: UUID) { _ = lock.withLock { consumers.remove(id) } }
        func clear() { lock.withLock { consumers.removeAll() } }
    }

    private struct Request: Sendable {
        let id = UUID()
        let demand: Demand
        let task: Task<Result?, Never>
    }

    static let shared = DecodedCoverCache(strongRetentionLimit: 96)
    private let entryLimit: Int
    private let strongRetentionLimit: Int
    private var images: [Key: Entry] = [:]
    private var retainedOrder: [Key] = []
    private var retainedImages: [Key: DecodedCoverBitmap] = [:]
    private var requests: [Key: Request] = [:]
    private var useCounter: UInt64 = 0

    init(entryLimit: Int = 1_024, strongRetentionLimit: Int = 0) {
        self.entryLimit = max(1, entryLimit)
        self.strongRetentionLimit = max(0, strongRetentionLimit)
    }
    var indexedImageCount: Int { images.count }

    func cachedImage(
        for identity: Identity, maximumPixelSize: Int, timing: DecodeTiming = .immediate
    ) -> DecodedCoverBitmap? {
        let pixels = min(640, max(1, maximumPixelSize))
        let key = Key(identity: identity, pixels: pixels, blurred: false, timing: timing)
        if let retained = retainedImages[key] {
            touchRetained(key, image: retained)
            return retained
        }
        if let entry = images[key], let image = entry.image {
            useCounter &+= 1
            entry.used = useCounter
            retainIfEligible(key, image: image)
            return image
        }
        return nil
    }

    func image(
        for identity: Identity, maximumPixelSize: Int, timing: DecodeTiming = .immediate,
        load: @escaping @MainActor () async throws -> Data
    ) async -> DecodedCoverBitmap? {
        // Keep list thumbnails separate from the 640 px covers used by the two animated players.
        let pixels = min(640, max(1, maximumPixelSize))
        return await sharedImage(
            for: Key(identity: identity, pixels: pixels, blurred: false, timing: timing)
        ) {
            demand in
            guard let data = try? await load(), !Task.isCancelled, demand.isNeeded else { return nil }
            let acquired = await DecodeLimiter.shared.acquire()
            guard acquired else { return nil }
            let decoded: CGImage?
            if !Task.isCancelled && demand.isNeeded {
                decoded = await Task.detached(priority: Task.currentPriority) {
                    autoreleasepool {
                        demand.isNeeded ? decodedCoverThumbnail(data, maximumPixelSize: pixels, timing: timing) : nil
                    }
                }.value
            } else {
                decoded = nil
            }
            await DecodeLimiter.shared.release()
            guard !Task.isCancelled, demand.isNeeded, let decoded else { return nil }
            return DecodedCoverBitmap(decoded)
        }
    }

    func blurredImage(for identity: Identity, original: DecodedCoverBitmap) async -> DecodedCoverBitmap? {
        await sharedImage(for: Key(identity: identity, pixels: 256, blurred: true, timing: .immediate)) { demand in
            let sharp = original.cgImage
            let acquired = await DecodeLimiter.shared.acquire()
            guard acquired else { return nil }
            let decoded: CGImage?
            if !Task.isCancelled && demand.isNeeded {
                decoded = await Task.detached(priority: Task.currentPriority) {
                    autoreleasepool { demand.isNeeded ? fastBlurredCGImage(sharp, maxDimension: 256, kernelWidth: 27) : nil }
                }.value
            } else {
                decoded = nil
            }
            await DecodeLimiter.shared.release()
            guard !Task.isCancelled, demand.isNeeded, let decoded else { return nil }
            return DecodedCoverBitmap(decoded)
        }
    }

    func reset() {
        for request in requests.values {
            request.demand.clear()
            request.task.cancel()
        }
        requests.removeAll()
        images.removeAll()
        retainedOrder.removeAll()
        retainedImages.removeAll()
    }

    private func retainIfEligible(_ key: Key, image: DecodedCoverBitmap) {
        guard strongRetentionLimit > 0, !key.blurred, key.pixels <= 360 else { return }
        touchRetained(key, image: image)
    }

    private func touchRetained(_ key: Key, image: DecodedCoverBitmap) {
        if retainedImages[key] != nil {
            if let idx = retainedOrder.firstIndex(of: key) {
                retainedOrder.remove(at: idx)
            }
        }
        retainedImages[key] = image
        retainedOrder.append(key)
        while retainedOrder.count > strongRetentionLimit {
            let evicted = retainedOrder.removeFirst()
            retainedImages.removeValue(forKey: evicted)
        }
    }

    private func sharedImage(for key: Key, load: @escaping @MainActor (Demand) async -> DecodedCoverBitmap?) async
        -> DecodedCoverBitmap?
    {
        guard !Task.isCancelled else { return nil }
        useCounter &+= 1
        if let retained = retainedImages[key] {
            touchRetained(key, image: retained)
            return retained
        }
        if let entry = images[key], let image = entry.image {
            entry.used = useCounter
            retainIfEligible(key, image: image)
            return image
        }
        let consumer = UUID()
        let request: Request
        if let existing = requests[key], !existing.task.isCancelled, existing.demand.addIfNeeded(consumer) {
            request = existing
        } else {
            requests[key]?.task.cancel()
            let demand = Demand()
            demand.add(consumer)
            request = Request(
                demand: demand,
                task: Task {
                    guard demand.isNeeded, !Task.isCancelled else { return nil }
                    return await load(demand).map(Result.init)
                })
        }
        requests[key] = request
        let result = await withTaskCancellationHandler {
            await request.task.value
        } onCancel: { [weak self] in
            request.demand.remove(consumer)
            Task { @MainActor [weak self] in self?.cancelIfUnneeded(key, requestID: request.id) }
        }
        defer { request.demand.remove(consumer) }
        if Task.isCancelled {
            request.demand.remove(consumer)
            cancelIfUnneeded(key, requestID: request.id)
            return nil
        }
        if requests[key]?.id == request.id {
            requests[key] = nil
            if let image = result?.image, !request.task.isCancelled {
                if images.count >= entryLimit {
                    images = images.filter { $0.value.image != nil }
                    if images.count >= entryLimit, let oldest = images.min(by: { $0.value.used < $1.value.used })?.key {
                        images[oldest] = nil
                    }
                }
                useCounter &+= 1
                images[key] = Entry(image, used: useCounter)
                retainIfEligible(key, image: image)
            }
        }
        return request.task.isCancelled ? nil : result?.image
    }

    private func cancelIfUnneeded(_ key: Key, requestID: UUID) {
        guard let request = requests[key], request.id == requestID, !request.demand.isNeeded else { return }
        requests[key] = nil
        request.task.cancel()
    }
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

/// Bounds concurrent ImageIO / vImage cover decodes so startup bursts don't saturate every CPU core.
private actor DecodeLimiter {
    static let shared = DecodeLimiter(limit: 3)
    private let limit: Int
    private var active = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    init(limit: Int) { self.limit = max(1, limit) }

    func acquire() async -> Bool {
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
                } else {
                    waiters.append((id, continuation))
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
