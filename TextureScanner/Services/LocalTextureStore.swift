import CoreGraphics
import Foundation
import ImageIO
import Observation
import UniformTypeIdentifiers

/// Manages persisting, listing, loading, and deleting generated PBR texture sets
/// locally on the device inside `Documents/PBRTextures` (accessible via the Files app).
@MainActor
@Observable
final class LocalTextureStore {

    nonisolated enum StoreError: LocalizedError {
        case failedToEncodePNG(PBRMapType)
        case failedToLoadMaps

        var errorDescription: String? {
            switch self {
            case .failedToEncodePNG(let mapType):
                "Could not encode \(mapType.fullTitle) as PNG."
            case .failedToLoadMaps:
                "Could not load texture maps from saved folder."
            }
        }
    }

    private(set) var savedMaterials: [SavedMaterialSummary] = []
    private(set) var isRefreshing: Bool = false

    let storageDirectoryURL: URL

    init(folderName: String = "PBRTextures") {
        let fm = FileManager.default
        let documentsURL = fm.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        self.storageDirectoryURL = documentsURL.appendingPathComponent(folderName, isDirectory: true)
    }

    func initializeAndRefresh() async {
        let rootURL = storageDirectoryURL
        await Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        }.value
        await refreshLibrary()
    }

    /// Saves a generated PBR material pack locally as a Blender-ready folder of PNGs + metadata JSON.
    func save(_ material: GeneratedPBRMaterial) async throws -> URL {
        let rootURL = storageDirectoryURL

        let savedURL = try await Task.detached(priority: .userInitiated) {
            try Self.writeMaterialPack(material, into: rootURL)
        }.value

        await refreshLibrary()
        return savedURL
    }

    /// Refreshes the list of saved PBR material packs from local device storage.
    func refreshLibrary() async {
        let rootURL = storageDirectoryURL

        isRefreshing = true
        defer { isRefreshing = false }

        let items = await Task.detached(priority: .utility) {
            Self.scanSavedMaterials(in: rootURL)
        }.value

        savedMaterials = items
    }

    /// Loads full-resolution PBR maps from a saved material folder back into memory for 3D/2D inspection.
    func loadMaterial(from summary: SavedMaterialSummary) async throws -> GeneratedPBRMaterial {
        try await Task.detached(priority: .userInitiated) {
            try Self.readMaterialPack(summary: summary)
        }.value
    }

    /// Deletes a saved PBR texture folder from local device storage.
    func delete(_ summary: SavedMaterialSummary) async throws {
        let targetURL = summary.directoryURL

        try await Task.detached(priority: .userInitiated) {
            try FileManager.default.removeItem(at: targetURL)
        }.value

        await refreshLibrary()
    }

    /// Returns exported PNG and `.blend` file URLs for ShareLink export, writing temporary files if not yet saved.
    func prepareShareURLs(for material: GeneratedPBRMaterial) async throws -> [URL] {
        let safeName = Self.sanitizedFilename(material.name)

        if let savedDir = material.savedDirectoryURL {
            let urls = Self.collectExportFileURLs(in: savedDir, safeName: safeName)
            if !urls.isEmpty {
                return urls
            }
        }

        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("PBRShare_\(material.id.uuidString)", isDirectory: true)
        let savedDir = try await Task.detached(priority: .userInitiated) {
            try Self.writeMaterialPack(material, into: tempRoot)
        }.value

        return Self.collectExportFileURLs(in: savedDir, safeName: safeName)
    }

    private nonisolated static func collectExportFileURLs(in directory: URL, safeName: String) -> [URL] {
        var urls: [URL] = PBRMapType.allCases.compactMap { mapType in
            let candidate = directory.appendingPathComponent("\(safeName)_\(mapType.fileSuffix).png")
            return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
        }
        let blendCandidate = directory.appendingPathComponent("\(safeName).blend")
        if FileManager.default.fileExists(atPath: blendCandidate.path) {
            urls.append(blendCandidate)
        }
        return urls
    }

    // MARK: - Private Storage Helpers

    private nonisolated static func writeMaterialPack(
        _ material: GeneratedPBRMaterial,
        into rootURL: URL
    ) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: rootURL, withIntermediateDirectories: true)

        let safeName = sanitizedFilename(material.name)
        var folderURL = rootURL.appendingPathComponent(safeName, isDirectory: true)
        if fm.fileExists(atPath: folderURL.path) {
            let suffix = String(material.id.uuidString.prefix(6))
            folderURL = rootURL.appendingPathComponent("\(safeName)_\(suffix)", isDirectory: true)
        }

        try fm.createDirectory(at: folderURL, withIntermediateDirectories: true)

        var fileMap: [String: String] = [:]
        var typedFileMap: [PBRMapType: String] = [:]
        for mapType in PBRMapType.allCases {
            guard let image = material.maps[mapType] else { continue }
            let filename = "\(safeName)_\(mapType.fileSuffix).png"
            let fileURL = folderURL.appendingPathComponent(filename)
            let pngData = try encodePNG(image: image, mapType: mapType)
            try pngData.write(to: fileURL, options: .atomic)
            fileMap[mapType.rawValue] = filename
            typedFileMap[mapType] = filename
        }

        var blendFilename: String?
        let candidateBlendName = "\(safeName).blend"
        let blendURL = folderURL.appendingPathComponent(candidateBlendName)
        if Bundle.main.url(forResource: "PBRMaterialTemplate", withExtension: "blend") != nil {
            try BlenderMaterialExporter.exportBlendFile(
                materialName: material.name,
                safeBaseName: safeName,
                mapFilenames: typedFileMap,
                to: blendURL
            )
            blendFilename = candidateBlendName
        }

        let metadata = SavedMaterialMetadata(
            id: material.id,
            name: material.name,
            createdAt: material.createdAt,
            depthSourceLabel: material.depthSourceLabel,
            settings: material.settings,
            files: fileMap,
            blendFile: blendFilename
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let metaData = try encoder.encode(metadata)
        try metaData.write(to: folderURL.appendingPathComponent("material.json"), options: .atomic)

        return folderURL
    }

    private nonisolated static func scanSavedMaterials(in rootURL: URL) -> [SavedMaterialSummary] {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        var results: [SavedMaterialSummary] = []

        for dir in children {
            let metaURL = dir.appendingPathComponent("material.json")
            guard fm.fileExists(atPath: metaURL.path) else { continue }

            guard let data = try? Data(contentsOf: metaURL),
                  let metadata = try? decoder.decode(SavedMaterialMetadata.self, from: data)
            else {
                continue
            }

            var thumb: CGImage?
            if let diffuseName = metadata.files[PBRMapType.diffuse.rawValue] {
                let diffuseURL = dir.appendingPathComponent(diffuseName)
                thumb = loadThumbnail(at: diffuseURL, maxPixelSize: 280)
            }

            results.append(
                SavedMaterialSummary(
                    id: metadata.id,
                    name: metadata.name,
                    createdAt: metadata.createdAt,
                    resolution: metadata.settings.resolution,
                    isSeamless: metadata.settings.makeSeamless,
                    depthSourceLabel: metadata.depthSourceLabel,
                    directoryURL: dir,
                    thumbnail: thumb,
                    metadata: metadata
                )
            )
        }

        return results.sorted { $0.createdAt > $1.createdAt }
    }

    private nonisolated static func readMaterialPack(summary: SavedMaterialSummary) throws -> GeneratedPBRMaterial {
        var maps: [PBRMapType: CGImage] = [:]

        for mapType in PBRMapType.allCases {
            guard let filename = summary.metadata.files[mapType.rawValue] else { continue }
            let fileURL = summary.directoryURL.appendingPathComponent(filename)
            if let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil),
               let image = CGImageSourceCreateImageAtIndex(source, 0, nil) {
                maps[mapType] = image
            }
        }

        guard !maps.isEmpty else {
            throw StoreError.failedToLoadMaps
        }

        return GeneratedPBRMaterial(
            id: summary.id,
            name: summary.name,
            createdAt: summary.createdAt,
            settings: summary.metadata.settings,
            maps: maps,
            depthSourceLabel: summary.depthSourceLabel,
            savedDirectoryURL: summary.directoryURL
        )
    }

    private nonisolated static func encodePNG(image: CGImage, mapType: PBRMapType) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw StoreError.failedToEncodePNG(mapType)
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw StoreError.failedToEncodePNG(mapType)
        }
        return data as Data
    }

    private nonisolated static func loadThumbnail(at url: URL, maxPixelSize: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private nonisolated static func sanitizedFilename(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        let cleaned = trimmed.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let result = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        return result.isEmpty ? "PBR_Material" : result
    }
}
