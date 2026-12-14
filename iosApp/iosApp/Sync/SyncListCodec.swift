import Foundation
import zlib

/// The envelope has a constant size. Reserve the last eighth of each
/// budget for revocation records so a full list can still lose a device.
enum SyncListCodec {
    private static let magic = Data("SL02".utf8)
    private static let paddedSize = 131_072 - 28
    private static let maximum = 1_048_576

    static func pack(_ data: Data) -> Data {
        let bytes = [UInt8](data)
        var ids = [Data: UInt16]()
        var packed = Data()
        var i = 0
        while i < bytes.count {
            if bytes[i] == 34, i + 24 <= bytes.count, bytes[i + 23] == 34,
               let id = try? Data(syncEncoded: String(decoding: bytes[(i+1)..<(i+23)], as: UTF8.self), length: 16) {
                packed.append(255)
                if let index = ids[id] {
                    packed.append(.syncBE(index))
                } else {
                    ids[id] = UInt16(ids.count)
                    packed.append(contentsOf: [255, 255])
                    packed.append(id)
                }
                i += 24
            } else {
                if bytes[i] == 255 { packed.append(contentsOf: [255, 255, 254]) }
                else { packed.append(bytes[i]) }
                i += 1
            }
        }
        return packed
    }

    static func unpack(_ packed: Data, expected: Int) throws -> Data {
        let bytes = [UInt8](packed)
        var ids = [Data]()
        var output = Data()
        var i = 0
        while i < bytes.count {
            guard output.count < expected else { throw SyncFailure.malformed }
            defer { i += 1 }
            if bytes[i] != 255 {
                output.append(bytes[i])
                continue
            }
            guard i + 2 < bytes.count else { throw SyncFailure.malformed }
            let index = Int(bytes[i + 1]) * 256 + Int(bytes[i + 2])
            i += 2
            if index == 65534 {
                output.append(255)
            } else if index == 65535 {
                guard i + 16 < bytes.count else { throw SyncFailure.malformed }
                let id = Data(bytes[(i + 1)...(i + 16)]).syncEncoded
                let quoted = Data("\"\(id)\"".utf8)
                ids.append(quoted)
                output.append(quoted)
                i += 16
            } else {
                guard index < ids.count else { throw SyncFailure.malformed }
                output.append(ids[index])
            }
        }
        guard output.count == expected else { throw SyncFailure.malformed }
        return output
    }

    private static func rawDeflate(_ data: Data, decode: Bool, capacity: Int) throws -> Data {
        var stream = z_stream()
        let size = Int32(MemoryLayout<z_stream>.size)
        let status = decode ? inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, size)
            : deflateInit2_(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, -MAX_WBITS, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, size)
        guard status == Z_OK else { throw SyncFailure.unavailable }
        defer {
            if decode { inflateEnd(&stream) } else { deflateEnd(&stream) }
        }
        var output = Data(count: capacity + 1)
        let result = data.withUnsafeBytes { input in
            output.withUnsafeMutableBytes { destination in
                stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: Bytef.self).baseAddress)
                stream.avail_in = uInt(input.count)
                stream.next_out = destination.bindMemory(to: Bytef.self).baseAddress
                stream.avail_out = uInt(destination.count)
                return decode ? inflate(&stream, Z_FINISH) : deflate(&stream, Z_FINISH)
            }
        }
        guard result == Z_STREAM_END, stream.avail_in == 0, stream.total_out <= capacity
        else { throw decode ? SyncFailure.malformed : SyncFailure.tooLarge }
        return output.prefix(Int(stream.total_out))
    }

    #if !os(tvOS)
    // Only immutable bytes cross executors. Decode the projection input here
    // so no nested Foundation objects are shared with the editor.
    static func admitSnapshot(_ bytes: Data, revoking: Bool) async throws -> Data {
        try await Task.detached {
            let padded = try pad(bytes, revoking: revoking)
            if !revoking { try checkRemovals(bytes.syncObject) }
            return padded
        }.value
    }

    static func admitted(_ list: SyncJSON, revoking: Bool = false) throws -> Data {
        let padded = try pad(list.syncData, revoking: revoking)
        if !revoking { try checkRemovals(list) }
        return padded
    }

    /// A removal also copies every current and historical person ID into
    /// its record. The compressed cost depends on which device is removed.
    private static func checkRemovals(_ list: SyncJSON) throws {
        let appOwners = Set(list.mergeRows("openers").filter { $0.mergeText("type") == "app-key" }
            .compactMap { $0["device"] as? String })
        let now = SyncPlatform.now
        for device in try list.syncObjects("devices") {
            let id = try device.syncString("id")
            if device.mergeText("kind") == "tv", device["token_hash"] == nil, device["wrap_key"] == nil,
               device.mergeRows("keys").isEmpty, device.mergeRows("past_keys").isEmpty, !appOwners.contains(id) {
                continue
            }
            var projected = list
            try SyncDeviceRemoval.apply(to: &projected, own: "", removing: id, openers: [], now: now)
            projected["version"] = try list.syncNumber("version") + 1
            _ = try pad(projected.syncData, revoking: true)
        }
    }
    #endif

    static func pad(_ json: Data, revoking: Bool = false) throws -> Data {
        let limit = revoking ? maximum : 917_504
        guard json.count <= limit else { throw SyncFailure.tooLarge }
        let packed = pack(json)
        guard packed.count <= limit else { throw SyncFailure.tooLarge }
        let compressed = try rawDeflate(packed, decode: false, capacity: revoking ? paddedSize - 16 : 114_644)
        var body = magic
        for length in [compressed.count, packed.count, json.count] { body.append(.syncBE(UInt32(length))) }
        body.append(compressed)
        body.append(Data(count: paddedSize - body.count))
        return body
    }

    static func unpad(_ body: Data) throws -> Data {
        func number(_ offset: Int) -> Int {
            Int(body.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self).bigEndian })
        }
        if body.count == 65_536 - 28 {
            let count = number(0)
            guard count <= body.count - 4, body.dropFirst(4 + count).allSatisfy({ $0 == 0 })
            else { throw SyncFailure.malformed }
            return Data(body.dropFirst(4).prefix(count))
        }
        guard body.count == paddedSize, body.starts(with: magic) else { throw SyncFailure.unsupported }
        let compressed = number(4)
        let packed = number(8)
        let expected = number(12)
        guard compressed <= paddedSize - 16, packed <= maximum, expected <= maximum,
              body.dropFirst(16 + compressed).allSatisfy({ $0 == 0 }) else { throw SyncFailure.malformed }
        let bytes = try rawDeflate(Data(body.dropFirst(16).prefix(compressed)), decode: true, capacity: packed)
        guard bytes.count == packed else { throw SyncFailure.malformed }
        return try unpack(bytes, expected: expected)
    }
}
