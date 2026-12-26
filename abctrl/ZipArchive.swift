import Foundation
import Compression
import zlib

/// Errors thrown when reading or writing ZIP archives in memory.
enum ZipArchiveError: LocalizedError {
    case invalidArchive(String)
    case unsupportedFeature(String)
    case compressionFailed(String)
    case checksumMismatch(String)

    var errorDescription: String? {
        switch self {
        case .invalidArchive(let detail):
            return "Invalid ZIP archive: \(detail)"
        case .unsupportedFeature(let detail):
            return "Unsupported ZIP feature: \(detail)"
        case .compressionFailed(let detail):
            return "ZIP compression/decompression failed: \(detail)"
        case .checksumMismatch(let name):
            return "CRC-32 checksum mismatch for ZIP entry '\(name)'."
        }
    }
}

/// An in-memory ZIP entry consisting of its relative path and uncompressed payload.
struct ZipEntry {
    let path: String
    let data: Data
}

/// In-memory PKZIP reader and writer backed by Apple's Compression framework and zlib.
enum ZipArchive {
    private static let localHeaderSignature: UInt32 = 0x04034b50
    private static let centralHeaderSignature: UInt32 = 0x02014b50
    private static let eocdSignature: UInt32 = 0x06054b50
    private static let zip64LocatorSignature: UInt32 = 0x07064b50
    private static let zip64EOCDSignature: UInt32 = 0x06064b50

    private static let utf8Flag: UInt16 = 0x0800
    private static let encryptedFlag: UInt16 = 0x0001
    private static let methodStored: UInt16 = 0
    private static let methodDeflate: UInt16 = 8

    // MARK: - Reading

    /// Unpacks a ZIP archive from raw in-memory bytes and returns all non-directory entries.
    static func readEntries(from archiveData: Data) throws -> [ZipEntry] {
        guard archiveData.count >= 22 else {
            throw ZipArchiveError.invalidArchive("Data is too small to be a ZIP archive.")
        }

        let eocdOffset = try findEOCDOffset(in: archiveData)
        let diskNumber = try archiveData.readUInt16LE(at: eocdOffset + 4)
        let cdDisk = try archiveData.readUInt16LE(at: eocdOffset + 6)
        guard diskNumber == 0, cdDisk == 0 else {
            throw ZipArchiveError.unsupportedFeature("Multi-disk ZIP archives are not supported.")
        }

        var entryCount = UInt64(try archiveData.readUInt16LE(at: eocdOffset + 10))
        var cdOffset = UInt64(try archiveData.readUInt32LE(at: eocdOffset + 16))

        // Handle Zip64 if standard EOCD fields use sentinel values.
        if entryCount == UInt64(UInt16.max) || cdOffset == UInt64(UInt32.max) {
            let locatorOffset = eocdOffset - 20
            guard locatorOffset >= 0,
                  (try? archiveData.readUInt32LE(at: locatorOffset)) == zip64LocatorSignature else {
                throw ZipArchiveError.invalidArchive("Zip64 sentinel present without Zip64 locator.")
            }
            let zip64EOCDOffsetRaw = try archiveData.readUInt64LE(at: locatorOffset + 8)
            guard let zip64EOCDOffset = Int(exactly: zip64EOCDOffsetRaw),
                  archiveData.count >= 56,
                  zip64EOCDOffset <= archiveData.count - 56,
                  try archiveData.readUInt32LE(at: zip64EOCDOffset) == zip64EOCDSignature else {
                throw ZipArchiveError.invalidArchive("Invalid Zip64 End of Central Directory record.")
            }
            entryCount = try archiveData.readUInt64LE(at: zip64EOCDOffset + 32)
            cdOffset = try archiveData.readUInt64LE(at: zip64EOCDOffset + 48)
        }

        guard var cursor = Int(exactly: cdOffset), cursor <= archiveData.count else {
            throw ZipArchiveError.invalidArchive("Central Directory offset is out of bounds.")
        }
        var entries: [ZipEntry] = []

        for _ in 0..<entryCount {
            guard cursor <= archiveData.count - 46,
                  try archiveData.readUInt32LE(at: cursor) == centralHeaderSignature else {
                throw ZipArchiveError.invalidArchive("Corrupt Central Directory header.")
            }

            let flags = try archiveData.readUInt16LE(at: cursor + 8)
            let method = try archiveData.readUInt16LE(at: cursor + 10)
            let expectedCRC = try archiveData.readUInt32LE(at: cursor + 16)
            var compressedSize = UInt64(try archiveData.readUInt32LE(at: cursor + 20))
            var uncompressedSize = UInt64(try archiveData.readUInt32LE(at: cursor + 24))
            let nameLength = Int(try archiveData.readUInt16LE(at: cursor + 28))
            let extraLength = Int(try archiveData.readUInt16LE(at: cursor + 30))
            let commentLength = Int(try archiveData.readUInt16LE(at: cursor + 32))
            var localHeaderOffset = UInt64(try archiveData.readUInt32LE(at: cursor + 42))

            let nameStart = cursor + 46
            let nameEnd = nameStart + nameLength
            let extraEnd = nameEnd + extraLength
            let nextCursor = extraEnd + commentLength

            guard nextCursor <= archiveData.count else {
                throw ZipArchiveError.invalidArchive("Central Directory entry extends beyond end of archive.")
            }

            let nameData = archiveData[nameStart..<nameEnd]
            let entryPath = decodeFileName(Data(nameData), isUTF8: (flags & utf8Flag) != 0)

            // Parse Zip64 extended information extra field if needed.
            if compressedSize == UInt64(UInt32.max) ||
                uncompressedSize == UInt64(UInt32.max) ||
                localHeaderOffset == UInt64(UInt32.max) {
                parseZip64ExtraField(
                    in: Data(archiveData[nameEnd..<extraEnd]),
                    compressedSize: &compressedSize,
                    uncompressedSize: &uncompressedSize,
                    localHeaderOffset: &localHeaderOffset
                )
            }

            cursor = nextCursor

            // Skip directories and macOS AppleDouble resource fork metadata.
            if entryPath.hasSuffix("/") || isAppleMetadataPath(entryPath) {
                continue
            }

            if (flags & encryptedFlag) != 0 {
                throw ZipArchiveError.unsupportedFeature("Encrypted ZIP entry '\(entryPath)' is not supported.")
            }

            guard let localOffset = Int(exactly: localHeaderOffset),
                  archiveData.count >= 30,
                  localOffset <= archiveData.count - 30,
                  try archiveData.readUInt32LE(at: localOffset) == localHeaderSignature else {
                throw ZipArchiveError.invalidArchive("Missing local file header for '\(entryPath)'.")
            }

            let localNameLen = Int(try archiveData.readUInt16LE(at: localOffset + 26))
            let localExtraLen = Int(try archiveData.readUInt16LE(at: localOffset + 28))
            let payloadStart = localOffset + 30 + localNameLen + localExtraLen
            guard payloadStart <= archiveData.count,
                  let compressedSizeInt = Int(exactly: compressedSize),
                  compressedSizeInt <= archiveData.count - payloadStart else {
                throw ZipArchiveError.invalidArchive("Compressed payload out of bounds for '\(entryPath)'.")
            }
            let payloadEnd = payloadStart + compressedSizeInt

            let compressedPayload = Data(archiveData[payloadStart..<payloadEnd])
            let uncompressedData: Data

            switch method {
            case methodStored:
                uncompressedData = compressedPayload
            case methodDeflate:
                guard let uncompressedSizeInt = Int(exactly: uncompressedSize) else {
                    throw ZipArchiveError.unsupportedFeature("Uncompressed entry '\(entryPath)' exceeds supported size.")
                }
                uncompressedData = try inflateRawDeflate(compressedPayload, expectedSize: uncompressedSizeInt)
            default:
                throw ZipArchiveError.unsupportedFeature("Compression method \(method) for '\(entryPath)' is not supported.")
            }

            let actualCRC = crc32Checksum(of: uncompressedData)
            guard actualCRC == expectedCRC else {
                throw ZipArchiveError.checksumMismatch(entryPath)
            }

            entries.append(ZipEntry(path: entryPath, data: uncompressedData))
        }

        return entries
    }

    // MARK: - Writing

    /// Encodes an array of entries into an in-memory PKZIP archive.
    static func writeArchive(entries: [ZipEntry]) throws -> Data {
        guard entries.count <= Int(UInt16.max) else {
            throw ZipArchiveError.unsupportedFeature("ZIP archive exceeds maximum entry count (\(UInt16.max)).")
        }

        var archive = Data()
        var centralDirectory = Data()
        let (dosTime, dosDate) = currentDOSTimeAndDate()

        for entry in entries {
            let nameData = Data(entry.path.utf8)
            guard nameData.count <= Int(UInt16.max) else {
                throw ZipArchiveError.unsupportedFeature("ZIP entry path is too long: '\(entry.path)'.")
            }
            guard entry.data.count <= Int(UInt32.max) else {
                throw ZipArchiveError.unsupportedFeature("ZIP entry exceeds 4 GiB limit: '\(entry.path)'.")
            }

            let crc = crc32Checksum(of: entry.data)
            let method: UInt16
            let payload: Data

            if entry.data.isEmpty {
                method = methodStored
                payload = Data()
            } else {
                let deflated = try deflateRaw(entry.data)
                if deflated.count < entry.data.count {
                    method = methodDeflate
                    payload = deflated
                } else {
                    method = methodStored
                    payload = entry.data
                }
            }

            guard archive.count <= Int(UInt32.max) else {
                throw ZipArchiveError.unsupportedFeature("ZIP archive exceeds 4 GiB limit.")
            }
            let localHeaderOffset = UInt32(archive.count)
            let compressedSize = UInt32(payload.count)
            let uncompressedSize = UInt32(entry.data.count)
            let nameLen = UInt16(nameData.count)

            // Local file header
            archive.appendUInt32LE(localHeaderSignature)
            archive.appendUInt16LE(20) // Version needed to extract (2.0)
            archive.appendUInt16LE(utf8Flag)
            archive.appendUInt16LE(method)
            archive.appendUInt16LE(dosTime)
            archive.appendUInt16LE(dosDate)
            archive.appendUInt32LE(crc)
            archive.appendUInt32LE(compressedSize)
            archive.appendUInt32LE(uncompressedSize)
            archive.appendUInt16LE(nameLen)
            archive.appendUInt16LE(0) // Extra field length
            archive.append(nameData)
            archive.append(payload)

            // Central directory file header
            centralDirectory.appendUInt32LE(centralHeaderSignature)
            centralDirectory.appendUInt16LE((3 << 8) | 20) // Unix + 2.0
            centralDirectory.appendUInt16LE(20)
            centralDirectory.appendUInt16LE(utf8Flag)
            centralDirectory.appendUInt16LE(method)
            centralDirectory.appendUInt16LE(dosTime)
            centralDirectory.appendUInt16LE(dosDate)
            centralDirectory.appendUInt32LE(crc)
            centralDirectory.appendUInt32LE(compressedSize)
            centralDirectory.appendUInt32LE(uncompressedSize)
            centralDirectory.appendUInt16LE(nameLen)
            centralDirectory.appendUInt16LE(0) // Extra field length
            centralDirectory.appendUInt16LE(0) // Comment length
            centralDirectory.appendUInt16LE(0) // Disk number start
            centralDirectory.appendUInt16LE(0) // Internal file attributes
            centralDirectory.appendUInt32LE(0o100644 << 16) // External file attributes
            centralDirectory.appendUInt32LE(localHeaderOffset)
            centralDirectory.append(nameData)
        }

        guard archive.count <= Int(UInt32.max),
              centralDirectory.count <= Int(UInt32.max) else {
            throw ZipArchiveError.unsupportedFeature("ZIP archive exceeds 4 GiB limit.")
        }

        let cdOffset = UInt32(archive.count)
        let cdSize = UInt32(centralDirectory.count)
        let count16 = UInt16(entries.count)

        archive.append(centralDirectory)

        // End of central directory record
        archive.appendUInt32LE(eocdSignature)
        archive.appendUInt16LE(0) // Disk number
        archive.appendUInt16LE(0) // Central directory start disk
        archive.appendUInt16LE(count16)
        archive.appendUInt16LE(count16)
        archive.appendUInt32LE(cdSize)
        archive.appendUInt32LE(cdOffset)
        archive.appendUInt16LE(0) // Comment length

        return archive
    }

    // MARK: - Helpers

    private static func findEOCDOffset(in data: Data) throws -> Int {
        let minOffset = max(0, data.count - 65535 - 22)
        let maxOffset = data.count - 22
        var offset = maxOffset
        while offset >= minOffset {
            if (try? data.readUInt32LE(at: offset)) == eocdSignature {
                let commentLength = Int((try? data.readUInt16LE(at: offset + 20)) ?? 0)
                if offset + 22 + commentLength == data.count {
                    return offset
                }
            }
            offset -= 1
        }
        throw ZipArchiveError.invalidArchive("End of Central Directory record not found.")
    }

    private static func parseZip64ExtraField(
        in extraData: Data,
        compressedSize: inout UInt64,
        uncompressedSize: inout UInt64,
        localHeaderOffset: inout UInt64
    ) {
        var offset = 0
        while offset + 4 <= extraData.count {
            guard let headerID = try? extraData.readUInt16LE(at: offset),
                  let dataSize = try? extraData.readUInt16LE(at: offset + 2) else {
                break
            }
            let blockStart = offset + 4
            let blockEnd = blockStart + Int(dataSize)
            guard blockEnd <= extraData.count else { break }

            if headerID == 0x0001 {
                var fieldOffset = blockStart
                if uncompressedSize == UInt64(UInt32.max), fieldOffset + 8 <= blockEnd {
                    uncompressedSize = (try? extraData.readUInt64LE(at: fieldOffset)) ?? uncompressedSize
                    fieldOffset += 8
                }
                if compressedSize == UInt64(UInt32.max), fieldOffset + 8 <= blockEnd {
                    compressedSize = (try? extraData.readUInt64LE(at: fieldOffset)) ?? compressedSize
                    fieldOffset += 8
                }
                if localHeaderOffset == UInt64(UInt32.max), fieldOffset + 8 <= blockEnd {
                    localHeaderOffset = (try? extraData.readUInt64LE(at: fieldOffset)) ?? localHeaderOffset
                }
                break
            }
            offset = blockEnd
        }
    }

    private static func decodeFileName(_ data: Data, isUTF8: Bool) -> String {
        if isUTF8, let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        return String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .isoLatin1)
            ?? ""
    }

    private static func isAppleMetadataPath(_ path: String) -> Bool {
        let components = path.split(separator: "/")
        if components.contains("__MACOSX") {
            return true
        }
        if let last = components.last, last.hasPrefix("._") {
            return true
        }
        return false
    }

    private static func deflateRaw(_ input: Data) throws -> Data {
        var compressed = Data()
        do {
            let filter = try OutputFilter(.compress, using: .zlib) { chunk in
                if let chunk {
                    compressed.append(chunk)
                }
            }
            try filter.write(input)
            try filter.finalize()
        } catch {
            throw ZipArchiveError.compressionFailed(error.localizedDescription)
        }
        return compressed
    }

    private static func inflateRawDeflate(_ input: Data, expectedSize: Int) throws -> Data {
        if input.isEmpty {
            return Data()
        }
        var output = Data()
        if expectedSize > 0 {
            output.reserveCapacity(min(expectedSize, 16 * 1024 * 1024))
        }
        do {
            let filter = try OutputFilter(.decompress, using: .zlib) { chunk in
                if let chunk {
                    output.append(chunk)
                }
            }
            try filter.write(input)
            try filter.finalize()
        } catch {
            throw ZipArchiveError.compressionFailed(error.localizedDescription)
        }
        return output
    }

    private static func crc32Checksum(of data: Data) -> UInt32 {
        data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.bindMemory(to: Bytef.self).baseAddress else {
                return 0
            }
            return UInt32(crc32(0, baseAddress, uInt(rawBuffer.count)))
        }
    }

    private static func currentDOSTimeAndDate() -> (UInt16, UInt16) {
        let calendar = Calendar(identifier: .gregorian)
        let components = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: Date())
        let year = max(1980, min(2107, components.year ?? 1980)) - 1980
        let month = max(1, min(12, components.month ?? 1))
        let day = max(1, min(31, components.day ?? 1))
        let hour = max(0, min(23, components.hour ?? 0))
        let minute = max(0, min(59, components.minute ?? 0))
        let second = max(0, min(59, components.second ?? 0)) / 2

        let dosTime = UInt16((hour << 11) | (minute << 5) | second)
        let dosDate = UInt16((year << 9) | (month << 5) | day)
        return (dosTime, dosDate)
    }
}

// MARK: - Little-Endian Data Helpers

private extension Data {
    func readUInt16LE(at offset: Int) throws -> UInt16 {
        guard offset >= 0, offset + 2 <= count else {
            throw ZipArchiveError.invalidArchive("Unexpected end of data while reading 16-bit integer.")
        }
        return withUnsafeBytes { raw in
            let b0 = UInt16(raw[offset])
            let b1 = UInt16(raw[offset + 1]) << 8
            return b0 | b1
        }
    }

    func readUInt32LE(at offset: Int) throws -> UInt32 {
        guard offset >= 0, offset + 4 <= count else {
            throw ZipArchiveError.invalidArchive("Unexpected end of data while reading 32-bit integer.")
        }
        return withUnsafeBytes { raw in
            let b0 = UInt32(raw[offset])
            let b1 = UInt32(raw[offset + 1]) << 8
            let b2 = UInt32(raw[offset + 2]) << 16
            let b3 = UInt32(raw[offset + 3]) << 24
            return b0 | b1 | b2 | b3
        }
    }

    func readUInt64LE(at offset: Int) throws -> UInt64 {
        guard offset >= 0, offset + 8 <= count else {
            throw ZipArchiveError.invalidArchive("Unexpected end of data while reading 64-bit integer.")
        }
        return withUnsafeBytes { raw in
            var value: UInt64 = 0
            for index in 0..<8 {
                value |= UInt64(raw[offset + index]) << (index * 8)
            }
            return value
        }
    }

    mutating func appendUInt16LE(_ value: UInt16) {
        var little = value.littleEndian
        Swift.withUnsafeBytes(of: &little) { append(contentsOf: $0) }
    }

    mutating func appendUInt32LE(_ value: UInt32) {
        var little = value.littleEndian
        Swift.withUnsafeBytes(of: &little) { append(contentsOf: $0) }
    }
}
