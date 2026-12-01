import Foundation
import CryptoKit
import Compression

/// Authenticated history ciphertext. `AMZ1` compresses JSON with LZFSE before AES-GCM; `AMID` is the
/// legacy uncompressed envelope, still read so version 3 stores load and upgrade. Each marker is the AAD.
enum HistoryEnvelope {
    static let legacyMagic = Data("AMID".utf8)
    static let compressedMagic = Data("AMZ1".utf8)
    /// Authenticated plaintext above this bound fails closed instead of being materialized.
    static let maximumPlaintextBytes = 64 * 1024 * 1024
    static func hasKnownMagic(_ data: Data) -> Bool {
        let magic = data.prefix(4)
        return magic == legacyMagic || magic == compressedMagic
    }
    static func seal(_ plain: Data, using key: SymmetricKey) throws -> Data {
        // Never commit a payload this reader would refuse.
        guard plain.count <= maximumPlaintextBytes else { throw HistoryStorageError.invalidEnvelope }
        let packed = try (plain as NSData).compressed(using: .lzfse) as Data
        return compressedMagic + (try AES.GCM.seal(packed, using: key, authenticating: compressedMagic).combined!)
    }
    static func open(_ data: Data, using key: SymmetricKey, limit: Int = maximumPlaintextBytes) throws -> Data {
        let magic = data.prefix(4)
        if magic == legacyMagic {
            return try AES.GCM.open(AES.GCM.SealedBox(combined: data.dropFirst(4)), using: key, authenticating: legacyMagic)
        }
        guard magic == compressedMagic else { throw HistoryStorageError.invalidEnvelope }
        let packed = try AES.GCM.open(AES.GCM.SealedBox(combined: data.dropFirst(4)), using: key, authenticating: compressedMagic)
        return try inflate(packed, limit: limit)
    }
    /// Verifies the marker and AES-GCM tag without decompressing or decoding the payload.
    static func authenticate(_ data: Data, using key: SymmetricKey) throws {
        let magic = data.prefix(4)
        guard magic == legacyMagic || magic == compressedMagic else { throw HistoryStorageError.invalidEnvelope }
        _ = try AES.GCM.open(AES.GCM.SealedBox(combined: data.dropFirst(4)), using: key, authenticating: magic)
    }
    /// Streams LZFSE output and stops as soon as it would exceed `limit`, so a hostile frame cannot force a large allocation.
    static func inflate(_ packed: Data, limit: Int) throws -> Data {
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { stream.deallocate() }
        guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_LZFSE) == COMPRESSION_STATUS_OK else { throw HistoryStorageError.invalidEnvelope }
        defer { compression_stream_destroy(stream) }
        let chunk = 64 * 1024
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunk)
        defer { buffer.deallocate() }
        var output = Data()
        try packed.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
            guard let base = source.bindMemory(to: UInt8.self).baseAddress else { throw HistoryStorageError.invalidEnvelope }
            stream.pointee.src_ptr = base; stream.pointee.src_size = source.count
            while true {
                let pending = stream.pointee.src_size
                stream.pointee.dst_ptr = buffer; stream.pointee.dst_size = chunk
                let status = compression_stream_process(stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let produced = chunk - stream.pointee.dst_size
                guard status != COMPRESSION_STATUS_ERROR, produced <= limit - output.count else { throw HistoryStorageError.invalidEnvelope }
                output.append(buffer, count: produced)
                if status == COMPRESSION_STATUS_END { return }
                // Truncated input makes no progress under FINALIZE: fail closed rather than spin.
                guard produced > 0 || stream.pointee.src_size < pending else { throw HistoryStorageError.invalidEnvelope }
            }
        }
        return output
    }
}
