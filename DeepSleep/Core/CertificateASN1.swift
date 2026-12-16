//
//  CertificateASN1.swift
//  Deep Sleep
//
//  证书工具用的最小 DER 编码器 / 解析器与 PEM 编解码。
//  只实现 X.509 需要的部分：SEQUENCE、SET、INTEGER、OID、BIT/OCTET STRING、
//  UTF8/Printable/IA5String、UTCTime/GeneralizedTime 与 context 标签。
//

import Foundation

public enum ASN1Error: LocalizedError, Equatable {
    case truncated
    case invalidLength
    case invalidTag
    case invalidInteger
    case invalidOID
    case invalidTime
    case unexpectedStructure

    public var errorDescription: String? {
        switch self {
        case .truncated:           return L10n.t("ASN.1 数据被截断")
        case .invalidLength:       return L10n.t("ASN.1 长度字段无效")
        case .invalidTag:          return L10n.t("ASN.1 标签无效")
        case .invalidInteger:      return L10n.t("ASN.1 整数无效")
        case .invalidOID:          return L10n.t("ASN.1 OID 无效")
        case .invalidTime:         return L10n.t("ASN.1 时间无效")
        case .unexpectedStructure: return L10n.t("ASN.1 结构不符合预期")
        }
    }
}

public enum ASN1 {

    public static let tagBoolean: UInt8 = 0x01
    public static let tagInteger: UInt8 = 0x02
    public static let tagBitString: UInt8 = 0x03
    public static let tagOctetString: UInt8 = 0x04
    public static let tagNull: UInt8 = 0x05
    public static let tagOID: UInt8 = 0x06
    public static let tagUTF8String: UInt8 = 0x0C
    public static let tagIA5String: UInt8 = 0x16
    public static let tagPrintableString: UInt8 = 0x13
    public static let tagUTCTime: UInt8 = 0x17
    public static let tagGeneralizedTime: UInt8 = 0x18
    public static let tagSequence: UInt8 = 0x30
    public static let tagSet: UInt8 = 0x31

    // MARK: 编码

    public static func length(_ count: Int) -> Data {
        if count < 128 {
            return Data([UInt8(count)])
        }
        var value = count
        var bytes: [UInt8] = []
        while value > 0 {
            bytes.insert(UInt8(value & 0xFF), at: 0)
            value >>= 8
        }
        return Data([0x80 | UInt8(bytes.count)] + bytes)
    }

    public static func tlv(_ tag: UInt8, _ content: Data) -> Data {
        var data = Data([tag])
        data.append(length(content.count))
        data.append(content)
        return data
    }

    public static func sequence(_ items: [Data]) -> Data {
        var content = Data()
        items.forEach { content.append($0) }
        return tlv(tagSequence, content)
    }

    public static func set(_ items: [Data]) -> Data {
        var content = Data()
        items.forEach { content.append($0) }
        return tlv(tagSet, content)
    }

    public static func integer(_ value: Int) -> Data {
        var int = value
        if int == 0 { return tlv(tagInteger, Data([0])) }
        var bytes: [UInt8] = []
        let negative = int < 0
        if negative { int = -int }
        while int > 0 {
            bytes.insert(UInt8(int & 0xFF), at: 0)
            int >>= 8
        }
        if negative {
            // 仅用于小负数（本工具里不写负整数）；补码形式。
            var carry = 1
            for index in bytes.indices.reversed() {
                let inverted = ~bytes[index]
                let sum = Int(inverted) + carry
                bytes[index] = UInt8(sum & 0xFF)
                carry = sum >> 8
            }
            if carrayNeedsHighBit(bytes) { bytes.insert(0xFF, at: 0) }
        } else if let first = bytes.first, first & 0x80 != 0 {
            bytes.insert(0, at: 0)
        }
        return tlv(tagInteger, Data(bytes))
    }

    private static func carrayNeedsHighBit(_ bytes: [UInt8]) -> Bool {
        guard let first = bytes.first else { return false }
        return first & 0x80 == 0
    }

    /// 正整数（大端）。会去掉多余的 0 前缀，并按 DER 规则在最高位为 1 时补 0。
    public static func integer(_ positiveData: Data) -> Data {
        var bytes = [UInt8](positiveData)
        while bytes.count > 1 && bytes.first == 0 { bytes.removeFirst() }
        if bytes.isEmpty { bytes = [0] }
        if bytes[0] & 0x80 != 0 { bytes.insert(0, at: 0) }
        return tlv(tagInteger, Data(bytes))
    }

    public static func boolean(_ value: Bool) -> Data {
        tlv(tagBoolean, Data([value ? 0xFF : 0x00]))
    }

    public static func null() -> Data {
        tlv(tagNull, Data())
    }

    public static func bitString(_ data: Data, unusedBits: UInt8 = 0) -> Data {
        var content = Data([unusedBits])
        content.append(data)
        return tlv(tagBitString, content)
    }

    public static func octetString(_ data: Data) -> Data {
        tlv(tagOctetString, data)
    }

    public static func utf8String(_ string: String) -> Data {
        tlv(tagUTF8String, Data(string.utf8))
    }

    public static func printableString(_ string: String) -> Data {
        tlv(tagPrintableString, Data(string.utf8))
    }

    public static func ia5String(_ string: String) -> Data {
        tlv(tagIA5String, Data(string.utf8))
    }

    public static func oid(_ components: [Int]) -> Data {
        guard let first = components.first, first >= 0 else {
            return tlv(tagOID, Data([0]))
        }
        var bytes: [UInt8] = []
        if components.count == 1 {
            bytes.append(UInt8(first * 40))
        } else {
            let second = components[1]
            encodeBase128(first * 40 + second, into: &bytes)
            for value in components.dropFirst(2) {
                encodeBase128(max(0, value), into: &bytes)
            }
        }
        return tlv(tagOID, Data(bytes))
    }

    public static func oid(_ string: String) -> Data? {
        let components = string.split(separator: ".").compactMap { Int($0) }
        guard !components.isEmpty else { return nil }
        return oid(components)
    }

    private static func encodeBase128(_ value: Int, into bytes: inout [UInt8]) {
        var value = max(0, value)
        var chunk: [UInt8] = [UInt8(value & 0x7F)]
        value >>= 7
        while value > 0 {
            chunk.insert(UInt8(value & 0x7F) | 0x80, at: 0)
            value >>= 7
        }
        bytes.append(contentsOf: chunk)
    }

    public static func explicit(_ tagNumber: UInt8, _ content: Data) -> Data {
        tlv(0xA0 | tagNumber, content)
    }

    public static func implicit(_ tagNumber: UInt8, _ content: Data) -> Data {
        tlv(0x80 | tagNumber, content)
    }

    public static func utcTime(_ date: Date) -> Data {
        let parts = calendarComponents(date)
        let year = parts.year % 100
        let text = String(format: "%02d%02d%02d%02d%02d%02dZ",
                          year, parts.month, parts.day, parts.hour, parts.minute, parts.second)
        return tlv(tagUTCTime, Data(text.utf8))
    }

    public static func generalizedTime(_ date: Date) -> Data {
        let parts = calendarComponents(date)
        let text = String(format: "%04d%02d%02d%02d%02d%02dZ",
                          parts.year, parts.month, parts.day, parts.hour, parts.minute, parts.second)
        return tlv(tagGeneralizedTime, Data(text.utf8))
    }

    public static func time(_ date: Date) -> Data {
        let year = calendarComponents(date).year
        if year >= 1950 && year <= 2049 {
            return utcTime(date)
        }
        return generalizedTime(date)
    }

    private static func calendarComponents(_ date: Date) -> (year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let components = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return (components.year ?? 1970, components.month ?? 1, components.day ?? 1,
                components.hour ?? 0, components.minute ?? 0, components.second ?? 0)
    }
}

// MARK: - DER 节点

public struct DERNode: Equatable, Sendable {
    public let tag: UInt8
    public let content: Data
    public let raw: Data

    public init(tag: UInt8, content: Data, raw: Data) {
        self.tag = tag
        self.content = content
        self.raw = raw
    }

    public init(tag: UInt8, content: Data) {
        self.init(tag: tag, content: content, raw: ASN1.tlv(tag, content))
    }

    public var isConstructed: Bool { tag & 0x20 != 0 }

    public func children() throws -> [DERNode] {
        guard isConstructed else { throw ASN1Error.unexpectedStructure }
        return try DERParser.parseAll(content)
    }

    public func integerValue() throws -> Int {
        let bytes = try positiveIntegerBytes()
        guard bytes.count <= 8 else { throw ASN1Error.invalidInteger }
        var value = 0
        for byte in bytes { value = (value << 8) | Int(byte) }
        return value
    }

    public func positiveIntegerBytes() throws -> Data {
        guard tag == ASN1.tagInteger, !content.isEmpty else { throw ASN1Error.invalidInteger }
        var bytes = content
        if bytes.first == 0xFF {
            // 负整数不在证书的结构化字段里；只返回去掉前缀的值。
            while bytes.count > 1 && bytes.first == 0xFF { bytes.removeFirst() }
            return bytes
        }
        while bytes.count > 1 && bytes.first == 0 { bytes.removeFirst() }
        return bytes
    }

    public func boolValue() throws -> Bool {
        guard tag == ASN1.tagBoolean, content.count == 1 else { throw ASN1Error.unexpectedStructure }
        return content[0] != 0
    }

    public func stringValue() throws -> String {
        guard tag == ASN1.tagUTF8String || tag == ASN1.tagPrintableString || tag == ASN1.tagIA5String else {
            throw ASN1Error.unexpectedStructure
        }
        guard let value = String(data: content, encoding: .utf8) else { throw ASN1Error.unexpectedStructure }
        return value
    }

    public func oidString() throws -> String {
        guard tag == ASN1.tagOID, !content.isEmpty else { throw ASN1Error.invalidOID }
        let bytes = [UInt8](content)
        var components: [Int] = []
        var index = 0
        var firstValue = 0
        while index < bytes.count {
            let byte = bytes[index]
            index += 1
            firstValue = (firstValue << 7) | Int(byte & 0x7F)
            if byte & 0x80 == 0 { break }
        }
        if firstValue < 40 {
            components = [0, firstValue]
        } else if firstValue < 80 {
            components = [1, firstValue - 40]
        } else {
            components = [2, firstValue - 80]
        }
        while index < bytes.count {
            var value = 0
            var byte: UInt8 = 0
            repeat {
                byte = bytes[index]
                index += 1
                value = (value << 7) | Int(byte & 0x7F)
                if value > Int.max >> 8 { throw ASN1Error.invalidOID }
            } while byte & 0x80 != 0 && index < bytes.count
            components.append(value)
        }
        return components.map(String.init).joined(separator: ".")
    }

    public func bitStringBytes() throws -> (unusedBits: UInt8, bytes: Data) {
        guard tag == ASN1.tagBitString, !content.isEmpty else { throw ASN1Error.unexpectedStructure }
        let unused = content[content.startIndex]
        guard unused <= 7 else { throw ASN1Error.unexpectedStructure }
        let bytes = content.dropFirst()
        return (unused, Data(bytes))
    }

    public func timeValue() throws -> Date {
        guard let text = String(data: content, encoding: .ascii) else { throw ASN1Error.invalidTime }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let trimmed = text.hasSuffix("Z") ? String(text.dropLast()) : text
        var year = 0
        var remainder = trimmed
        if tag == ASN1.tagUTCTime {
            guard remainder.count >= 12, let yy = Int(remainder.prefix(2)) else { throw ASN1Error.invalidTime }
            year = yy >= 50 ? 1900 + yy : 2000 + yy
            remainder = String(remainder.dropFirst(2))
        } else if tag == ASN1.tagGeneralizedTime {
            guard remainder.count >= 14, let yyyy = Int(remainder.prefix(4)) else { throw ASN1Error.invalidTime }
            year = yyyy
            remainder = String(remainder.dropFirst(4))
        } else {
            throw ASN1Error.invalidTime
        }
        // 只支持到秒；带小数秒时丢弃小数部分。
        if let dot = remainder.firstIndex(of: ".") { remainder = String(remainder[..<dot]) }
        guard remainder.count >= 10,
              let month = Int(remainder.prefix(2)) else { throw ASN1Error.invalidTime }
        remainder = String(remainder.dropFirst(2))
        guard remainder.count >= 8, let day = Int(remainder.prefix(2)) else { throw ASN1Error.invalidTime }
        remainder = String(remainder.dropFirst(2))
        guard remainder.count >= 6, let hour = Int(remainder.prefix(2)) else { throw ASN1Error.invalidTime }
        remainder = String(remainder.dropFirst(2))
        guard remainder.count >= 4, let minute = Int(remainder.prefix(2)) else { throw ASN1Error.invalidTime }
        remainder = String(remainder.dropFirst(2))
        guard remainder.count >= 2, let second = Int(remainder.prefix(2)) else { throw ASN1Error.invalidTime }
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = second
        guard let date = calendar.date(from: components) else { throw ASN1Error.invalidTime }
        return date
    }
}

// MARK: - DER 解析

public enum DERParser {

    public static func parse(_ data: Data) throws -> DERNode {
        let nodes = try parseAll(data)
        guard nodes.count == 1 else { throw ASN1Error.unexpectedStructure }
        return nodes[0]
    }

    public static func parseAll(_ data: Data) throws -> [DERNode] {
        let normalized = Data(data)
        let bytes = [UInt8](normalized)
        var index = 0
        var nodes: [DERNode] = []
        while index < bytes.count {
            let node = try parseNode(bytes, normalized: normalized, index: &index)
            nodes.append(node)
        }
        return nodes
    }

    private static func parseNode(_ bytes: [UInt8], normalized: Data, index: inout Int) throws -> DERNode {
        guard index < bytes.count else { throw ASN1Error.truncated }
        let start = index
        let tag = bytes[index]
        index += 1
        guard index < bytes.count else { throw ASN1Error.truncated }
        let lengthByte = bytes[index]
        index += 1
        var length = 0
        if lengthByte & 0x80 == 0 {
            length = Int(lengthByte)
        } else {
            let count = Int(lengthByte & 0x7F)
            guard count > 0, count <= 4, index + count <= bytes.count else { throw ASN1Error.invalidLength }
            for _ in 0..<count {
                length = (length << 8) | Int(bytes[index])
                index += 1
            }
        }
        guard length >= 0, index + length <= bytes.count else { throw ASN1Error.truncated }
        let content = normalized.subdata(in: index..<(index + length))
        let raw = normalized.subdata(in: start..<(index + length))
        let node = DERNode(tag: tag, content: content, raw: raw)
        index += length
        return node
    }
}

// MARK: - PEM

public struct PEMBlock: Equatable, Sendable {
    public let label: String
    public let der: Data

    public init(label: String, der: Data) {
        self.label = label
        self.der = der
    }
}

public enum PEM {

    public static func encode(_ der: Data, label: String) -> String {
        let base64 = der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return "-----BEGIN \(label)-----\n\(base64)\n-----END \(label)-----\n"
    }

    public static func decode(_ text: String) -> [PEMBlock] {
        var blocks: [PEMBlock] = []
        var currentLabel: String?
        var bodyLines: [String] = []
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("-----BEGIN ") && line.hasSuffix("-----") {
                let label = String(line.dropFirst("-----BEGIN ".count).dropLast("-----".count))
                currentLabel = label
                bodyLines = []
            } else if line.hasPrefix("-----END ") && line.hasSuffix("-----") {
                if let label = currentLabel,
                   let der = Data(base64Encoded: bodyLines.joined(), options: [.ignoreUnknownCharacters]) {
                    blocks.append(PEMBlock(label: label, der: der))
                }
                currentLabel = nil
                bodyLines = []
            } else if currentLabel != nil {
                bodyLines.append(line)
            }
        }
        return blocks
    }
}
