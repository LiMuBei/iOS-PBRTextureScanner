import Foundation

/// Generates a Blender 5.0+ `.blend` file for a scanned PBR material pack by patching
/// fixed-length null-terminated C-string slots (material name, image datablock names, and
/// `//`-relative texture filepaths) inside the bundled uncompressed `PBRMaterialTemplate.blend`.
nonisolated enum BlenderMaterialExporter: Sendable {

    enum ExportError: LocalizedError {
        case templateNotFound
        case markerNotFound(String)

        var errorDescription: String? {
            switch self {
            case .templateNotFound:
                "Bundled Blender material template could not be found."
            case .markerNotFound(let marker):
                "Blender template is missing expected placeholder slot (\(marker.prefix(20))…)."
            }
        }
    }

    private static let materialNameMarker = "__TS_MAT_" + String(repeating: "X", count: 50) + "__"

    private static let imageNameMarkers: [PBRMapType: String] = [
        .diffuse:          "__TS_IMG_DIF_" + String(repeating: "X", count: 44) + "__",
        .normal:           "__TS_IMG_NRM_" + String(repeating: "X", count: 44) + "__",
        .bump:             "__TS_IMG_BMP_" + String(repeating: "X", count: 44) + "__",
        .roughness:        "__TS_IMG_RGH_" + String(repeating: "X", count: 44) + "__",
        .specular:         "__TS_IMG_SPC_" + String(repeating: "X", count: 44) + "__",
        .ambientOcclusion: "__TS_IMG_AO__" + String(repeating: "X", count: 44) + "__"
    ]

    private static let imagePathMarkers: [PBRMapType: String] = [
        .diffuse:          "//__TS_PATH_DIFFUSE_"   + String(repeating: "X", count: 200) + "__.png",
        .normal:           "//__TS_PATH_NORMAL_"    + String(repeating: "X", count: 200) + "__.png",
        .bump:             "//__TS_PATH_BUMP_"      + String(repeating: "X", count: 200) + "__.png",
        .roughness:        "//__TS_PATH_ROUGHNESS_" + String(repeating: "X", count: 200) + "__.png",
        .specular:         "//__TS_PATH_SPECULAR_"  + String(repeating: "X", count: 200) + "__.png",
        .ambientOcclusion: "//__TS_PATH_AO_"        + String(repeating: "X", count: 200) + "__.png"
    ]

    /// Writes a ready-to-open Blender 5.0+ `.blend` file pointing via relative `//` paths
    /// at the exported PBR PNG maps in the same folder.
    static func exportBlendFile(
        materialName: String,
        safeBaseName: String,
        mapFilenames: [PBRMapType: String],
        to destinationURL: URL,
        templateURL: URL? = nil
    ) throws {
        guard let resolvedTemplateURL = templateURL
            ?? Bundle.main.url(forResource: "PBRMaterialTemplate", withExtension: "blend")
        else {
            throw ExportError.templateNotFound
        }

        var data = try Data(contentsOf: resolvedTemplateURL)

        let cleanDisplayName = materialName.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalMaterialName = cleanDisplayName.isEmpty ? safeBaseName : cleanDisplayName

        try patchFixedCString(in: &data, marker: materialNameMarker, replacement: finalMaterialName)

        for mapType in PBRMapType.allCases {
            let filename = mapFilenames[mapType] ?? "\(safeBaseName)_\(mapType.fileSuffix).png"
            let imageIDName = "\(safeBaseName)_\(mapType.fileSuffix)"

            if let nameMarker = imageNameMarkers[mapType] {
                try patchFixedCString(in: &data, marker: nameMarker, replacement: imageIDName)
            }
            if let pathMarker = imagePathMarkers[mapType] {
                try patchFixedCString(in: &data, marker: pathMarker, replacement: "//\(filename)")
            }
        }

        try data.write(to: destinationURL, options: .atomic)
    }

    /// Replaces an ASCII placeholder inside a fixed-size null-terminated C-string buffer in place,
    /// zero-padding any remaining bytes of the slot so struct layout and offsets stay 100% identical.
    private static func patchFixedCString(
        in data: inout Data,
        marker: String,
        replacement: String
    ) throws {
        let markerData = Data(marker.utf8)
        guard let range = data.range(of: markerData) else {
            throw ExportError.markerNotFound(marker)
        }

        let slotLength = markerData.count
        let replacementBytes = truncatedUTF8(replacement, maxBytes: slotLength)
        var padded = Data(repeating: 0, count: slotLength)
        padded.replaceSubrange(0..<replacementBytes.count, with: replacementBytes)
        data.replaceSubrange(range, with: padded)
    }

    /// Truncates a string on valid UTF-8 scalar boundaries so its encoded byte count is `<= maxBytes`.
    private static func truncatedUTF8(_ string: String, maxBytes: Int) -> Data {
        let raw = Data(string.utf8)
        if raw.count <= maxBytes {
            return raw
        }
        var result = Data()
        result.reserveCapacity(maxBytes)
        for scalar in string.unicodeScalars {
            let encoded = Data(String(scalar).utf8)
            if result.count + encoded.count > maxBytes {
                break
            }
            result.append(encoded)
        }
        return result
    }
}
