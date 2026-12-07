import CoreGraphics
import Foundation
import ImageIO
import Observation
import UniformTypeIdentifiers

/// Format used when mirroring saved PBR materials to a user-selected cloud/Files sync folder.
nonisolated enum SyncExportFormat: String, CaseIterable, Identifiable, Sendable {
    case zip = "zip"
    case folder = "folder"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .zip: "ZIP Archive"
        case .folder: "Folder"
        }
    }

    var hint: String {
        switch self {
        case .zip: "Single .zip archive — easy to transfer to any PC"
        case .folder: "Unpacked folder — ready for Blender Asset Browser (iCloud / SMB)"
        }
    }
}

/// Manages persisting, listing, loading, exporting, and syncing generated PBR texture sets
/// locally inside `Documents/PBRTextures` and to any user-selected iOS Files / Cloud Drive folder.
@MainActor
@Observable
final class LocalTextureStore {

    nonisolated enum StoreError: LocalizedError {
        case failedToEncodePNG(PBRMapType)
        case failedToLoadMaps
        case noSyncFolderConfigured
        case syncFolderAccessDenied

        var errorDescription: String? {
            switch self {
            case .failedToEncodePNG(let mapType):
                "Could not encode \(mapType.fullTitle) as PNG."
            case .failedToLoadMaps:
                "Could not load texture maps from saved folder."
            case .noSyncFolderConfigured:
                "No cloud or network sync folder is selected."
            case .syncFolderAccessDenied:
                "Permission to write to the selected folder expired. Re-select it in the Library tab, or use Save ZIP to Cloud."
            }
        }
    }

    nonisolated struct SaveResult: Sendable {
        let localDirectoryURL: URL
        let syncedToFolderName: String?
        let syncErrorMessage: String?
    }

    private static let syncBookmarkKey = "TextureScanner.SyncFolderBookmark"
    private static let syncFolderNameKey = "TextureScanner.SyncFolderName"
    private static let syncFormatKey = "TextureScanner.SyncExportFormat"

    private(set) var savedMaterials: [SavedMaterialSummary] = []
    private(set) var isRefreshing: Bool = false
    private(set) var syncFolderName: String?

    var syncExportFormat: SyncExportFormat {
        didSet {
            UserDefaults.standard.set(syncExportFormat.rawValue, forKey: Self.syncFormatKey)
        }
    }

    var hasSyncFolder: Bool {
        syncFolderName != nil && UserDefaults.standard.data(forKey: Self.syncBookmarkKey) != nil
    }

    let storageDirectoryURL: URL

    init(folderName: String = "PBRTextures") {
        let fm = FileManager.default
        let documentsURL = fm.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        self.storageDirectoryURL = documentsURL.appendingPathComponent(folderName, isDirectory: true)
        self.syncFolderName = UserDefaults.standard.string(forKey: Self.syncFolderNameKey)
        if let rawFormat = UserDefaults.standard.string(forKey: Self.syncFormatKey),
           let parsed = SyncExportFormat(rawValue: rawFormat) {
            self.syncExportFormat = parsed
        } else {
            self.syncExportFormat = .zip
        }
    }

    func initializeAndRefresh() async {
        let rootURL = storageDirectoryURL
        await Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        }.value
        await refreshLibrary()
    }

    // MARK: - Persistent Cloud / SMB Sync Folder

    /// Persists a security-scoped bookmark to a user-chosen folder in iOS Files
    /// (Google Drive, OneDrive, Proton Drive, iCloud Drive, Dropbox, or Windows/Mac SMB share).
    func setSyncFolder(_ folderURL: URL) throws {
        let accessed = folderURL.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                folderURL.stopAccessingSecurityScopedResource()
            }
        }

        #if os(macOS)
        let bookmark = try folderURL.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        #else
        let bookmark = try folderURL.bookmarkData(
            options: [],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        #endif

        let displayName = folderURL.lastPathComponent.isEmpty ? "Cloud Folder" : folderURL.lastPathComponent
        UserDefaults.standard.set(bookmark, forKey: Self.syncBookmarkKey)
        UserDefaults.standard.set(displayName, forKey: Self.syncFolderNameKey)
        syncFolderName = displayName
    }

    func clearSyncFolder() {
        UserDefaults.standard.removeObject(forKey: Self.syncBookmarkKey)
        UserDefaults.standard.removeObject(forKey: Self.syncFolderNameKey)
        syncFolderName = nil
    }

    /// Saves a generated PBR material pack locally, and automatically mirrors it to the
    /// configured Cloud / Files sync folder when one is set.
    func save(_ material: GeneratedPBRMaterial) async throws -> SaveResult {
        let rootURL = storageDirectoryURL

        let savedURL = try await Task.detached(priority: .userInitiated) {
            try Self.writeMaterialPack(material, into: rootURL)
        }.value

        await refreshLibrary()

        guard hasSyncFolder else {
            return SaveResult(localDirectoryURL: savedURL, syncedToFolderName: nil, syncErrorMessage: nil)
        }

        do {
            let folderLabel = try await syncToConfiguredFolder(
                directoryURL: savedURL,
                materialName: material.name
            )
            return SaveResult(localDirectoryURL: savedURL, syncedToFolderName: folderLabel, syncErrorMessage: nil)
        } catch {
            return SaveResult(
                localDirectoryURL: savedURL,
                syncedToFolderName: nil,
                syncErrorMessage: error.localizedDescription
            )
        }
    }

    /// Mirrors an already-saved local material pack into the configured Cloud / Files sync folder.
    func syncToConfiguredFolder(directoryURL: URL, materialName: String) async throws -> String {
        guard let bookmarkData = UserDefaults.standard.data(forKey: Self.syncBookmarkKey) else {
            throw StoreError.noSyncFolderConfigured
        }

        let format = syncExportFormat
        let fallbackName = syncFolderName ?? "Cloud Folder"

        let outcome = try await Task.detached(priority: .userInitiated) {
            try Self.copyPackToBookmarkedFolder(
                sourceDirectoryURL: directoryURL,
                materialName: materialName,
                bookmarkData: bookmarkData,
                format: format,
                fallbackFolderName: fallbackName
            )
        }.value

        if let refreshed = outcome.refreshedBookmark {
            UserDefaults.standard.set(refreshed, forKey: Self.syncBookmarkKey)
        }
        syncFolderName = outcome.folderName
        return outcome.folderName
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

    // MARK: - Cloud / Files Export Helpers

    /// Ensures a material directory exists on disk (using the saved folder or a temporary export folder).
    func prepareExportFolderURL(for material: GeneratedPBRMaterial) async throws -> URL {
        if let savedDir = material.savedDirectoryURL,
           FileManager.default.fileExists(atPath: savedDir.path) {
            return savedDir
        }

        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("PBRExport_\(material.id.uuidString)", isDirectory: true)
        return try await Task.detached(priority: .userInitiated) {
            try Self.writeMaterialPack(material, into: tempRoot)
        }.value
    }

    /// Packages a generated material (6 PNGs + `.blend` + `material.json`) into a single clean `.zip` file.
    func prepareExportZipURL(for material: GeneratedPBRMaterial) async throws -> URL {
        let folderURL = try await prepareExportFolderURL(for: material)
        let safeName = Self.sanitizedFilename(material.name)
        return try await Task.detached(priority: .userInitiated) {
            try Self.createTempZip(fromDirectory: folderURL, safeName: safeName)
        }.value
    }

    /// Packages an already-saved library material folder into a single clean `.zip` file.
    func prepareExportZipURL(for summary: SavedMaterialSummary) async throws -> URL {
        let folderURL = summary.directoryURL
        let safeName = Self.sanitizedFilename(summary.name)
        return try await Task.detached(priority: .userInitiated) {
            try Self.createTempZip(fromDirectory: folderURL, safeName: safeName)
        }.value
    }

    /// Returns the packaged `.zip` URL for ShareLink export (cleaner across AirDrop, Mail, and Cloud Drive apps).
    func prepareShareURLs(for material: GeneratedPBRMaterial) async throws -> [URL] {
        let zipURL = try await prepareExportZipURL(for: material)
        return [zipURL]
    }

    // MARK: - Private Storage Helpers

    private nonisolated static func createTempZip(
        fromDirectory sourceDir: URL,
        safeName: String
    ) throws -> URL {
        let zipRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("PBRZipExports", isDirectory: true)
        let zipURL = zipRoot.appendingPathComponent("\(safeName).zip")
        try ZipPackager.createZip(
            fromDirectory: sourceDir,
            rootFolderName: safeName,
            to: zipURL
        )
        return zipURL
    }

    private nonisolated static func copyPackToBookmarkedFolder(
        sourceDirectoryURL: URL,
        materialName: String,
        bookmarkData: Data,
        format: SyncExportFormat,
        fallbackFolderName: String
    ) throws -> (folderName: String, refreshedBookmark: Data?) {
        var isStale = false
        #if os(macOS)
        let folderURL = try URL(
            resolvingBookmarkData: bookmarkData,
            options: [.withSecurityScope],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )
        #else
        let folderURL = try URL(
            resolvingBookmarkData: bookmarkData,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )
        #endif

        guard folderURL.startAccessingSecurityScopedResource() else {
            throw StoreError.syncFolderAccessDenied
        }
        defer { folderURL.stopAccessingSecurityScopedResource() }

        var refreshedBookmark: Data?
        if isStale {
            #if os(macOS)
            refreshedBookmark = try? folderURL.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
            #else
            refreshedBookmark = try? folderURL.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            #endif
        }

        let safeName = sanitizedFilename(materialName)
        let fm = FileManager.default
        let coordinator = NSFileCoordinator()
        var coordError: NSError?
        var copyError: (any Error)?

        switch format {
        case .zip:
            let tempZip = try createTempZip(fromDirectory: sourceDirectoryURL, safeName: safeName)
            let destZip = folderURL.appendingPathComponent("\(safeName).zip")
            coordinator.coordinate(writingItemAt: destZip, options: .forReplacing, error: &coordError) { targetURL in
                do {
                    if fm.fileExists(atPath: targetURL.path) {
                        try fm.removeItem(at: targetURL)
                    }
                    try fm.copyItem(at: tempZip, to: targetURL)
                } catch {
                    copyError = error
                }
            }

        case .folder:
            let destFolder = folderURL.appendingPathComponent(safeName, isDirectory: true)
            coordinator.coordinate(writingItemAt: destFolder, options: .forReplacing, error: &coordError) { targetURL in
                do {
                    if fm.fileExists(atPath: targetURL.path) {
                        try fm.removeItem(at: targetURL)
                    }
                    try fm.copyItem(at: sourceDirectoryURL, to: targetURL)
                } catch {
                    copyError = error
                }
            }
        }

        if let coordError { throw coordError }
        if let copyError { throw copyError }

        let displayName = folderURL.lastPathComponent.isEmpty ? fallbackFolderName : folderURL.lastPathComponent
        return (displayName, refreshedBookmark)
    }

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
