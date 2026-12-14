import Foundation

/// Small proto3 reader for the concrete usque.v1 schema. Keep field offsets into the
/// received bytes so a settings edit passes through repeated and unknown fields.
struct Wire: Sendable {
    private struct Field: Sendable {
        let number: Int
        let type: Int
        let encoded: Range<Int>
        let content: Range<Int>
        let value: UInt64
    }

    private(set) var data = Data()
    private var fields: [Field] = []

    init() {}

    init(data: Data) throws {
        self.data = data
        var cursor = data.startIndex
        while cursor < data.endIndex {
            let start = cursor
            let key = try Self.readVarint(data, &cursor)
            guard (1...0x1fff_ffff).contains(key >> 3), fields.count < 262_144 else {
                throw EngineError.invalidResponse
            }
            let type = Int(key & 7)
            let count: Int
            var value: UInt64 = 0
            switch type {
            case 0:
                value = try Self.readVarint(data, &cursor)
                count = 0
            case 1: count = 8
            case 2:
                let length = try Self.readVarint(data, &cursor)
                guard let size = Int(exactly: length) else { throw EngineError.invalidResponse }
                count = size
            case 5: count = 4
            default: throw EngineError.invalidResponse // proto3 has no groups
            }
            guard count <= data.endIndex - cursor else { throw EngineError.invalidResponse }
            let content = cursor..<(cursor + count)
            cursor += count
            fields.append(Field(number: Int(key >> 3), type: type, encoded: start..<cursor,
                                content: content, value: value))
        }
    }

    func has(_ field: Int) -> Bool {
        fields.contains { $0.number == field }
    }

    func int(_ field: Int) -> Int {
        let value = fields.last { $0.number == field && $0.type == 0 }?.value ?? 0
        return Int(truncatingIfNeeded: value)
    }

    func string(_ field: Int) -> String {
        guard let item = fields.last(where: { $0.number == field && $0.type == 2 }) else { return "" }
        return String(decoding: data[item.content], as: UTF8.self)
    }

    func strings(_ field: Int) -> [String] {
        fields.compactMap { item in
            guard item.number == field, item.type == 2 else { return nil }
            return String(decoding: data[item.content], as: UTF8.self)
        }
    }

    func message(_ field: Int) -> Wire? {
        guard let item = fields.last(where: { $0.number == field && $0.type == 2 }) else { return nil }
        return try? Wire(data: data.subdata(in: item.content))
    }

    func messages(_ field: Int) -> [Wire] {
        fields.compactMap { item in
            guard item.number == field, item.type == 2 else { return nil }
            return try? Wire(data: data.subdata(in: item.content))
        }
    }

    func removing(_ field: Int) -> Wire {
        guard has(field) else { return self }
        var result = Wire()
        for item in fields where item.number != field {
            let start = result.data.endIndex
            let offset = start - item.encoded.lowerBound
            result.data.append(data[item.encoded])
            let content = (item.content.lowerBound + offset)..<(item.content.upperBound + offset)
            result.fields.append(Field(number: item.number, type: item.type,
                                       encoded: start..<result.data.endIndex,
                                       content: content, value: item.value))
        }
        return result
    }

    func setting(_ field: Int, _ value: Int) -> Wire {
        var result = removing(field)
        let start = result.data.endIndex
        let bits = UInt64(truncatingIfNeeded: value)
        result.appendVarint(UInt64(field) << 3)
        result.appendVarint(bits)
        let end = result.data.endIndex
        result.fields.append(Field(number: field, type: 0, encoded: start..<end, content: end..<end, value: bits))
        return result
    }

    func setting(_ field: Int, _ value: String) -> Wire {
        removing(field).appending(field, value)
    }

    func setting(_ field: Int, _ value: Wire) -> Wire {
        removing(field).appending(field, value)
    }

    func appending(_ field: Int, _ value: String) -> Wire {
        appendingBytes(field, Data(value.utf8))
    }

    func appending(_ field: Int, _ value: Wire) -> Wire {
        appendingBytes(field, value.data)
    }

    private func appendingBytes(_ field: Int, _ payload: Data) -> Wire {
        var result = self
        let start = result.data.endIndex
        result.appendVarint(UInt64(field) << 3 | 2)
        result.appendVarint(UInt64(payload.count))
        let content = result.data.endIndex
        result.data.append(payload)
        let end = result.data.endIndex
        result.fields.append(Field(number: field, type: 2, encoded: start..<end, content: content..<end, value: 0))
        return result
    }

    private mutating func appendVarint(_ value: UInt64) {
        var remaining = value
        while remaining >= 128 {
            data.append(UInt8(remaining & 127) | 128)
            remaining >>= 7
        }
        data.append(UInt8(remaining))
    }

    private static func readVarint(_ data: Data, _ cursor: inout Int) throws -> UInt64 {
        var value: UInt64 = 0
        for shift in stride(from: 0, through: 63, by: 7) {
            guard cursor < data.endIndex else { throw EngineError.invalidResponse }
            let byte = data[cursor]
            cursor += 1
            guard shift < 63 || byte < 2 else { throw EngineError.invalidResponse }
            value |= UInt64(byte & 127) << shift
            if byte & 128 == 0 { return value }
        }
        throw EngineError.invalidResponse
    }
}
