import Foundation

/// Decodes one entity's rows out of a decrypted generation without decoding the other ~200. A generation is a JSON array of
/// row objects that Amid wrote and that was just authenticated, so the wanted objects can be found by their encoded
/// `entityID` and decoded alone. Returns nil whenever anything is unexpected; the caller then decodes the whole array.
enum HistoryRowScanner {
    static func rows(entityID: String, in json: Data) -> [HistoryAggregate]? {
        // Quotes inside JSON strings are escaped, so this byte sequence can only be a real key and value.
        guard let encoded = try? JSONEncoder().encode(entityID) else { return nil }
        let needle = Data("\"entityID\":".utf8) + encoded
        guard let ranges = objects(containing: needle, in: json) else { return nil }
        var rows: [HistoryAggregate] = []
        for range in ranges {
            guard let row = try? JSONDecoder().decode(HistoryAggregate.self, from: json.subdata(in: range)), row.entityID == entityID else { return nil }
            rows.append(row)
        }
        return rows
    }
    /// Ranges of the top-level array's objects that contain `needle`, or nil when there is none or the shape differs.
    private static func objects(containing needle: Data, in json: Data) -> [Range<Int>]? {
        json.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> [Range<Int>]? in
            guard let base = bytes.baseAddress, bytes.first == UInt8(ascii: "["), bytes.last == UInt8(ascii: "]") else { return nil }
            func next(from offset: Int) -> Int? {
                needle.withUnsafeBytes { wanted in
                    memmem(base + offset, bytes.count - offset, wanted.baseAddress!, wanted.count).map { UnsafeRawPointer($0) - base }
                }
            }
            guard var match = next(from: 0) else { return nil }
            var found: [Range<Int>] = [], index = 1, depth = 0, start = 0
            while index < bytes.count {
                switch bytes[index] {
                case UInt8(ascii: "\""):
                    index += 1
                    while index < bytes.count, bytes[index] != UInt8(ascii: "\"") { index += bytes[index] == UInt8(ascii: "\\") ? 2 : 1 }
                case UInt8(ascii: "{"), UInt8(ascii: "["):
                    if depth == 0 { start = index }
                    depth += 1
                case UInt8(ascii: "}"), UInt8(ascii: "]"):
                    depth -= 1
                    guard depth >= 0 else { return nil }
                    if depth == 0, match < index {
                        guard match > start else { return nil }
                        found.append(start..<(index + 1))
                        guard let following = next(from: index + 1) else { return found }
                        match = following
                    }
                default: break
                }
                index += 1
            }
            return nil
        }
    }
}
