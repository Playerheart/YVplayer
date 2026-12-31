import Foundation
import Compression

enum MiniZipExtractor {
    private static let eocdSignature: UInt32 = 0x06054b50
    private static let centralDirSignature: UInt32 = 0x02014b50
    private static let localHeaderSignature: UInt32 = 0x04034b50

    static func extract(zipData: Data, to destinationURL: URL) throws {
        let bytes = [UInt8](zipData)
        guard bytes.count >= 22 else {
            throw ExtensionError.archiveInvalid("Архив слишком мал или повреждён.")
        }

        let fm = FileManager.default
        if !fm.fileExists(atPath: destinationURL.path) {
            try fm.createDirectory(at: destinationURL, withIntermediateDirectories: true)
        }
        let basePath = destinationURL.standardizedFileURL.path

        guard let eocdOffset = findEOCD(in: bytes) else {
            throw ExtensionError.archiveInvalid("Не найден заголовок EOCD.")
        }

        let totalEntries = Int(readUInt16(bytes, at: eocdOffset + 10))
        let centralDirOffset = Int(readUInt32(bytes, at: eocdOffset + 16))

        guard centralDirOffset >= 0, centralDirOffset < bytes.count else {
            throw ExtensionError.archiveInvalid("Некорректное смещение центрального каталога.")
        }

        var cursor = centralDirOffset

        for _ in 0..<totalEntries {
            guard cursor + 46 <= bytes.count else {
                throw ExtensionError.archiveInvalid("Повреждённая запись центрального каталога.")
            }
            guard readUInt32(bytes, at: cursor) == centralDirSignature else {
                throw ExtensionError.archiveInvalid("Неверная сигнатура записи каталога.")
            }

            let compressionMethod = readUInt16(bytes, at: cursor + 10)
            let compressedSize = Int(readUInt32(bytes, at: cursor + 20))
            let uncompressedSize = Int(readUInt32(bytes, at: cursor + 24))
            let fileNameLength = Int(readUInt16(bytes, at: cursor + 28))
            let extraLength = Int(readUInt16(bytes, at: cursor + 30))
            let commentLength = Int(readUInt16(bytes, at: cursor + 32))
            let localHeaderOffset = Int(readUInt32(bytes, at: cursor + 42))

            let nameStart = cursor + 46
            let nameEnd = nameStart + fileNameLength
            guard nameEnd <= bytes.count else {
                throw ExtensionError.archiveInvalid("Обрезано имя файла в архиве.")
            }

            let rawName = String(bytes: bytes[nameStart..<nameEnd], encoding: .utf8)
                ?? String(bytes: bytes[nameStart..<nameEnd], encoding: .isoLatin1)
                ?? ""

            cursor = nameEnd + extraLength + commentLength

            if rawName.isEmpty || rawName.contains("__MACOSX/") {
                continue
            }

            let normalizedRelPath = rawName.replacingOccurrences(of: "\\", with: "/")
            let targetURL = destinationURL.appendingPathComponent(normalizedRelPath).standardizedFileURL
            guard targetURL.path == basePath || targetURL.path.hasPrefix(basePath + "/") else {
                continue
            }

            if normalizedRelPath.hasSuffix("/") {
                if !fm.fileExists(atPath: targetURL.path) {
                    try fm.createDirectory(at: targetURL, withIntermediateDirectories: true)
                }
                continue
            }

            guard localHeaderOffset >= 0, localHeaderOffset + 30 <= bytes.count,
                  readUInt32(bytes, at: localHeaderOffset) == localHeaderSignature else {
                throw ExtensionError.archiveInvalid("Повреждён локальный заголовок для \(normalizedRelPath).")
            }

            let localNameLen = Int(readUInt16(bytes, at: localHeaderOffset + 26))
            let localExtraLen = Int(readUInt16(bytes, at: localHeaderOffset + 28))
            let dataStart = localHeaderOffset + 30 + localNameLen + localExtraLen
            let dataEnd = dataStart + compressedSize

            guard dataStart >= 0, dataEnd <= bytes.count, dataStart <= dataEnd else {
                throw ExtensionError.archiveInvalid("Выход за границы данных для \(normalizedRelPath).")
            }

            let outputData: Data
            switch compressionMethod {
            case 0:
                outputData = Data(bytes[dataStart..<dataEnd])
            case 8:
                let slice = Array(bytes[dataStart..<dataEnd])
                outputData = try inflateRawDeflate(slice, expectedSize: uncompressedSize)
            default:
                throw ExtensionError.archiveInvalid("Неподдерживаемый метод сжатия: \(compressionMethod).")
            }

            let parentDir = targetURL.deletingLastPathComponent()
            if !fm.fileExists(atPath: parentDir.path) {
                try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
            }
            try outputData.write(to: targetURL, options: .atomic)
        }
    }

    private static func findEOCD(in bytes: [UInt8]) -> Int? {
        let minOffset = max(0, bytes.count - 65557)
        var i = bytes.count - 22
        while i >= minOffset {
            if readUInt32(bytes, at: i) == eocdSignature {
                return i
            }
            i -= 1
        }
        return nil
    }

    private static func inflateRawDeflate(_ compressed: [UInt8], expectedSize: Int) throws -> Data {
        if compressed.isEmpty {
            return Data()
        }

        var capacity = max(expectedSize, compressed.count * 4, 4096)
        let maxCapacity = 128 * 1024 * 1024

        while capacity <= maxCapacity {
            var destination = [UInt8](repeating: 0, count: capacity)
            let decodedSize = compressed.withUnsafeBufferPointer { srcPtr -> Int in
                guard let srcBase = srcPtr.baseAddress else { return 0 }
                return destination.withUnsafeMutableBufferPointer { dstPtr -> Int in
                    guard let dstBase = dstPtr.baseAddress else { return 0 }
                    return compression_decode_buffer(
                        dstBase,
                        capacity,
                        srcBase,
                        srcPtr.count,
                        nil,
                        COMPRESSION_ZLIB
                    )
                }
            }

            if decodedSize == 0 {
                throw ExtensionError.archiveInvalid("Ошибка распаковки Deflate.")
            }

            if decodedSize < capacity || (expectedSize > 0 && decodedSize == expectedSize) {
                return Data(destination.prefix(decodedSize))
            }

            capacity *= 2
        }

        throw ExtensionError.archiveInvalid("Распакованный файл превышает допустимый размер.")
    }

    private static func readUInt16(_ bytes: [UInt8], at offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    private static func readUInt32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }
}
