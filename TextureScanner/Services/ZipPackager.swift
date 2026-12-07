import Compression
import Foundation

/// Lightweight, zero-dependency PKZIP archive writer that packages a material directory
/// into a clean cross-platform `.zip` (no `__MACOSX` or AppleDouble metadata files).
/// Uses RFC 1951 raw Deflate (`COMPRESSION_ZLIB`) for compressible files (`.blend`, `.json`)
/// and `STORE` for already-compressed files (`.png`).
nonisolated enum ZipPackager: Sendable {

    enum ZipError: LocalizedError {
        case emptyDirectory
        case fileTooLarge(String)

        var errorDescription: String? {
            switch self {
            case .emptyDirectory:
                "No files found to package into ZIP archive."
            case .fileTooLarge(let name):
                "File '\(name)' exceeds standard ZIP 4 GB entry limit."
            }
        }
    }

    private struct CentralEntry {
        let nameData: Data
        let compressionMethod: UInt16
        let crc32: UInt32
        let compressedSize: UInt32
        let uncompressedSize: UInt32
        let localHeaderOffset: UInt32
        let dosTime: UInt16
        let dosDate: UInt16
    }

    /// Packages all regular files inside `directoryURL` into `destinationZipURL`,
    /// nested under `rootFolderName/` inside the archive so extracting on Windows/macOS/Linux
    /// always creates a tidy material folder with relative `.blend` texture paths intact.
    static func createZip(
        fromDirectory directoryURL: URL,
        rootFolderName: String,
        to destinationZipURL: URL
    ) throws {
        let fm = FileManager.default
        let children = try fm.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ).sorted { $0.lastPathComponent < $1.lastPathComponent }

        let files = children.filter { url in
            (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }
        guard !files.isEmpty else {
            throw ZipError.emptyDirectory
        }

        var archive = Data()
        var centralEntries: [CentralEntry] = []
        centralEntries.reserveCapacity(files.count)

        let cleanRoot = rootFolderName.trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        for fileURL in files {
            let rawData = try Data(contentsOf: fileURL)
            guard rawData.count <= Int(UInt32.max) else {
                throw ZipError.fileTooLarge(fileURL.lastPathComponent)
            }

            let entryPath = cleanRoot.isEmpty
                ? fileURL.lastPathComponent
                : "\(cleanRoot)/\(fileURL.lastPathComponent)"
            let nameData = Data(entryPath.utf8)
            let crc = computeCRC32(rawData)

            let ext = fileURL.pathExtension.lowercased()
            let shouldCompress = (ext != "png" && ext != "jpg" && ext != "jpeg" && ext != "zip" && rawData.count > 64)

            let payload: Data
            let method: UInt16
            if shouldCompress, let deflated = rawDeflate(rawData), deflated.count < rawData.count {
                payload = deflated
                method = 8 // Deflate
            } else {
                payload = rawData
                method = 0 // Store
            }

            let modDate = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .now
            let (dosTime, dosDate) = dosDateTime(from: modDate)

            let localOffset = UInt32(archive.count)

            // Local file header (30 bytes + filename)
            appendUInt32(&archive, 0x04034B50) // Signature
            appendUInt16(&archive, 20)         // Version needed (2.0)
            appendUInt16(&archive, 0x0800)     // UTF-8 filename flag
            appendUInt16(&archive, method)
            appendUInt16(&archive, dosTime)
            appendUInt16(&archive, dosDate)
            appendUInt32(&archive, crc)
            appendUInt32(&archive, UInt32(payload.count))
            appendUInt32(&archive, UInt32(rawData.count))
            appendUInt16(&archive, UInt16(nameData.count))
            appendUInt16(&archive, 0)          // Extra field length
            archive.append(nameData)
            archive.append(payload)

            centralEntries.append(
                CentralEntry(
                    nameData: nameData,
                    compressionMethod: method,
                    crc32: crc,
                    compressedSize: UInt32(payload.count),
                    uncompressedSize: UInt32(rawData.count),
                    localHeaderOffset: localOffset,
                    dosTime: dosTime,
                    dosDate: dosDate
                )
            )
        }

        let centralDirectoryOffset = UInt32(archive.count)

        for entry in centralEntries {
            appendUInt32(&archive, 0x02014B50) // Central directory file header signature
            appendUInt16(&archive, 0x0314)     // Version made by (Unix, 2.0)
            appendUInt16(&archive, 20)         // Version needed (2.0)
            appendUInt16(&archive, 0x0800)     // UTF-8 filename flag
            appendUInt16(&archive, entry.compressionMethod)
            appendUInt16(&archive, entry.dosTime)
            appendUInt16(&archive, entry.dosDate)
            appendUInt32(&archive, entry.crc32)
            appendUInt32(&archive, entry.compressedSize)
            appendUInt32(&archive, entry.uncompressedSize)
            appendUInt16(&archive, UInt16(entry.nameData.count))
            appendUInt16(&archive, 0)          // Extra field length
            appendUInt16(&archive, 0)          // File comment length
            appendUInt16(&archive, 0)          // Disk number start
            appendUInt16(&archive, 0)          // Internal file attributes
            appendUInt32(&archive, 0x81A40000) // External attributes (0644 regular file)
            appendUInt32(&archive, entry.localHeaderOffset)
            archive.append(entry.nameData)
        }

        let centralDirectorySize = UInt32(archive.count) - centralDirectoryOffset

        // End of central directory record (22 bytes)
        appendUInt32(&archive, 0x06054B50)
        appendUInt16(&archive, 0) // Disk number
        appendUInt16(&archive, 0) // Central directory start disk
        appendUInt16(&archive, UInt16(centralEntries.count))
        appendUInt16(&archive, UInt16(centralEntries.count))
        appendUInt32(&archive, centralDirectorySize)
        appendUInt32(&archive, centralDirectoryOffset)
        appendUInt16(&archive, 0) // Archive comment length

        try fm.createDirectory(at: destinationZipURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try archive.write(to: destinationZipURL, options: .atomic)
    }

    // MARK: - Compression & Checksum Helpers

    /// Compresses `input` using raw RFC 1951 Deflate (`COMPRESSION_ZLIB`).
    private static func rawDeflate(_ input: Data) -> Data? {
        guard !input.isEmpty else { return Data() }
        let dstCapacity = max(input.count + 256, 1024)
        var dstBuffer = [UInt8](repeating: 0, count: dstCapacity)

        let compressedSize = input.withUnsafeBytes { srcRaw -> Int in
            guard let srcPtr = srcRaw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compression_encode_buffer(
                &dstBuffer,
                dstCapacity,
                srcPtr,
                input.count,
                nil,
                COMPRESSION_ZLIB
            )
        }

        guard compressedSize > 0 else { return nil }
        return Data(dstBuffer.prefix(compressedSize))
    }

    private static let crc32Table: [UInt32] = (0..<256).map { i in
        var c = UInt32(i)
        for _ in 0..<8 {
            c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1)
        }
        return c
    }

    private static func computeCRC32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        let table = crc32Table
        data.withUnsafeBytes { raw in
            for byte in raw {
                let idx = Int((crc ^ UInt32(byte)) & 0xFF)
                crc = table[idx] ^ (crc >> 8)
            }
        }
        return crc ^ 0xFFFFFFFF
    }

    private static func dosDateTime(from date: Date) -> (UInt16, UInt16) {
        let cal = Calendar(identifier: .gregorian)
        let comps = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year = max(1980, min(2107, comps.year ?? 2026)) - 1980
        let month = max(1, min(12, comps.month ?? 1))
        let day = max(1, min(31, comps.day ?? 1))
        let hour = max(0, min(23, comps.hour ?? 0))
        let minute = max(0, min(59, comps.minute ?? 0))
        let second = max(0, min(59, comps.second ?? 0)) / 2

        let dosTime = UInt16((hour << 11) | (minute << 5) | second)
        let dosDate = UInt16((year << 9) | (month << 5) | day)
        return (dosTime, dosDate)
    }

    @inline(__always)
    private static func appendUInt16(_ data: inout Data, _ value: UInt16) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    @inline(__always)
    private static func appendUInt32(_ data: inout Data, _ value: UInt32) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
}
