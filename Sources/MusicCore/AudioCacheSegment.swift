import Foundation

public enum AudioCacheSlot: String, Sendable { case prefix, interrupted }

/// Absolute byte ranges preserve the source timeline; these bytes are never treated as a standalone song.
public struct AudioCacheSegment: Codable, Sendable, Equatable {
    private static let binaryMagic: [UInt8] = [0x49, 0x50, 0x41, 0x43] // "IPAC"
    private struct Header: Codable {
        let offset: Int64
        let totalLength: Int64
        let contentType: String
        let validator: String?
    }

    public let offset: Int64
    public let totalLength: Int64
    public let contentType: String
    public let validator: String?
    public let data: Data
    public init(offset: Int64, totalLength: Int64, contentType: String, validator: String?, data: Data) {
        self.offset = offset
        self.totalLength = totalLength
        self.contentType = contentType
        self.validator = validator
        self.data = data
    }
    public var isValid: Bool {
        Self.isValidMetadata(
            offset: offset, totalLength: totalLength, contentType: contentType, payloadLength: data.count)
    }
    public func matches(_ other: AudioCacheSegment) -> Bool {
        totalLength == other.totalLength && contentType == other.contentType
            && (validator == nil || other.validator == nil || validator == other.validator)
    }

    private static func isValidMetadata(
        offset: Int64, totalLength: Int64, contentType: String, payloadLength: Int
    ) -> Bool {
        offset >= 0 && totalLength > 0 && offset < totalLength && payloadLength > 0
            && payloadLength <= 32 * 1_024 * 1_024 && Int64(payloadLength) <= totalLength - offset
            && (contentType.hasPrefix("audio/")
                || ["application/ogg", "application/octet-stream"].contains(contentType))
    }

    /// Encodes header JSON + raw audio bytes directly (zero Base64 overhead).
    public func encodeBinary() throws -> Data {
        let header = try JSONEncoder().encode(
            Header(offset: offset, totalLength: totalLength, contentType: contentType, validator: validator))
        var length = UInt32(header.count).bigEndian
        var out = Data(capacity: 8 + header.count + data.count)
        out.append(contentsOf: Self.binaryMagic)
        withUnsafeBytes(of: &length) { out.append(contentsOf: $0) }
        out.append(header)
        out.append(data)
        return out
    }

    /// Decodes binary-framed segments and falls back to legacy Base64 JSON segments.
    public static func decode(from raw: Data) -> AudioCacheSegment? {
        if let parsed = parseBinaryHeader(raw) {
            let payload = Data(raw[parsed.payloadStart...])
            return AudioCacheSegment(
                offset: parsed.header.offset, totalLength: parsed.header.totalLength,
                contentType: parsed.header.contentType, validator: parsed.header.validator, data: payload)
        }
        return try? JSONDecoder().decode(AudioCacheSegment.self, from: raw)
    }

    /// Validates binary segments by checking only the small JSON header without copying audio bytes.
    public static func isValidEncoded(_ raw: Data) -> Bool {
        if let parsed = parseBinaryHeader(raw) {
            return isValidMetadata(
                offset: parsed.header.offset, totalLength: parsed.header.totalLength,
                contentType: parsed.header.contentType, payloadLength: raw.count - parsed.payloadStart)
        }
        return (try? JSONDecoder().decode(AudioCacheSegment.self, from: raw))?.isValid == true
    }

    private static func parseBinaryHeader(_ raw: Data) -> (header: Header, payloadStart: Int)? {
        guard raw.count >= 8 else { return nil }
        let start = raw.startIndex
        guard raw[start] == binaryMagic[0], raw[start + 1] == binaryMagic[1],
            raw[start + 2] == binaryMagic[2], raw[start + 3] == binaryMagic[3]
        else { return nil }
        let headerLength =
            (Int(raw[start + 4]) << 24) | (Int(raw[start + 5]) << 16)
            | (Int(raw[start + 6]) << 8) | Int(raw[start + 7])
        guard headerLength > 0, headerLength <= 64 * 1_024, 8 + headerLength <= raw.count else { return nil }
        let headerEnd = start + 8 + headerLength
        guard let header = try? JSONDecoder().decode(Header.self, from: raw[(start + 8)..<headerEnd]) else {
            return nil
        }
        return (header, headerEnd)
    }
}
