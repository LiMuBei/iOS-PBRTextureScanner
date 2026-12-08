import CoreGraphics
import Foundation
import SwiftUI

/// Standard PBR texture maps compatible with Blender's Principled BSDF and RealityKit.
nonisolated enum PBRMapType: String, CaseIterable, Identifiable, Codable, Sendable {
    case diffuse
    case normal
    case bump
    case roughness
    case specular
    case ambientOcclusion

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .diffuse: "Diffuse"
        case .normal: "Normal"
        case .bump: "Bump"
        case .roughness: "Roughness"
        case .specular: "Specular"
        case .ambientOcclusion: "AO"
        }
    }

    var fullTitle: String {
        switch self {
        case .diffuse: "Diffuse / Albedo"
        case .normal: "Normal (OpenGL +Y)"
        case .bump: "Bump / Height"
        case .roughness: "Roughness"
        case .specular: "Specular"
        case .ambientOcclusion: "Ambient Occlusion"
        }
    }

    var blenderSocketHint: String {
        switch self {
        case .diffuse: "Base Color (sRGB)"
        case .normal: "Normal Map → Normal (Non-Color)"
        case .bump: "Bump / Displacement (Non-Color)"
        case .roughness: "Roughness (Non-Color)"
        case .specular: "Specular IOR Level (Non-Color)"
        case .ambientOcclusion: "Multiply with Base Color (Non-Color)"
        }
    }

    var fileSuffix: String {
        switch self {
        case .diffuse: "diffuse"
        case .normal: "normal"
        case .bump: "bump"
        case .roughness: "roughness"
        case .specular: "specular"
        case .ambientOcclusion: "ao"
        }
    }

    var systemImage: String {
        switch self {
        case .diffuse: "paintpalette"
        case .normal: "cube.transparent"
        case .bump: "mountain.2"
        case .roughness: "sparkles"
        case .specular: "sun.max"
        case .ambientOcclusion: "circle.lefthalf.filled"
        }
    }

    var isColorData: Bool {
        self == .diffuse
    }
}

nonisolated enum TextureResolution: Int, CaseIterable, Identifiable, Codable, Sendable {
    case r512 = 512
    case r1024 = 1024
    case r2048 = 2048

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .r512: "512 px"
        case .r1024: "1K"
        case .r2048: "2K"
        }
    }
}

/// User-configurable parameters controlling PBR map extraction and seamless tiling.
nonisolated struct PBRGenerationSettings: Equatable, Codable, Sendable {
    var resolution: TextureResolution = .r1024
    var makeSeamless: Bool = true
    var seamlessBlendWidth: Float = 0.24
    var seamlessLightingBalance: Float = 0.75
    var glareSuppression: Float = 0.65
    var albedoExposure: Float = 0.0
    var depthWeight: Float = 0.65
    var normalStrength: Float = 2.8
    var bumpContrast: Float = 1.25
    var roughnessBase: Float = 0.55
    var roughnessContrast: Float = 0.75
    var specularIntensity: Float = 0.55
    var aoStrength: Float = 0.75
    var delightStrength: Float = 0.35

    init(
        resolution: TextureResolution = .r1024,
        makeSeamless: Bool = true,
        seamlessBlendWidth: Float = 0.24,
        seamlessLightingBalance: Float = 0.75,
        glareSuppression: Float = 0.65,
        albedoExposure: Float = 0.0,
        depthWeight: Float = 0.65,
        normalStrength: Float = 2.8,
        bumpContrast: Float = 1.25,
        roughnessBase: Float = 0.55,
        roughnessContrast: Float = 0.75,
        specularIntensity: Float = 0.55,
        aoStrength: Float = 0.75,
        delightStrength: Float = 0.35
    ) {
        self.resolution = resolution
        self.makeSeamless = makeSeamless
        self.seamlessBlendWidth = seamlessBlendWidth
        self.seamlessLightingBalance = seamlessLightingBalance
        self.glareSuppression = glareSuppression
        self.albedoExposure = albedoExposure
        self.depthWeight = depthWeight
        self.normalStrength = normalStrength
        self.bumpContrast = bumpContrast
        self.roughnessBase = roughnessBase
        self.roughnessContrast = roughnessContrast
        self.specularIntensity = specularIntensity
        self.aoStrength = aoStrength
        self.delightStrength = delightStrength
    }

    init(from decoder: any Decoder) throws {
        let defaults = Self()
        let container = try decoder.container(keyedBy: CodingKeys.self)
        resolution = try container.decodeIfPresent(TextureResolution.self, forKey: .resolution) ?? defaults.resolution
        makeSeamless = try container.decodeIfPresent(Bool.self, forKey: .makeSeamless) ?? defaults.makeSeamless
        seamlessBlendWidth = try container.decodeIfPresent(Float.self, forKey: .seamlessBlendWidth) ?? defaults.seamlessBlendWidth
        seamlessLightingBalance = try container.decodeIfPresent(Float.self, forKey: .seamlessLightingBalance) ?? defaults.seamlessLightingBalance
        glareSuppression = try container.decodeIfPresent(Float.self, forKey: .glareSuppression) ?? defaults.glareSuppression
        albedoExposure = try container.decodeIfPresent(Float.self, forKey: .albedoExposure) ?? defaults.albedoExposure
        depthWeight = try container.decodeIfPresent(Float.self, forKey: .depthWeight) ?? defaults.depthWeight
        normalStrength = try container.decodeIfPresent(Float.self, forKey: .normalStrength) ?? defaults.normalStrength
        bumpContrast = try container.decodeIfPresent(Float.self, forKey: .bumpContrast) ?? defaults.bumpContrast
        roughnessBase = try container.decodeIfPresent(Float.self, forKey: .roughnessBase) ?? defaults.roughnessBase
        roughnessContrast = try container.decodeIfPresent(Float.self, forKey: .roughnessContrast) ?? defaults.roughnessContrast
        specularIntensity = try container.decodeIfPresent(Float.self, forKey: .specularIntensity) ?? defaults.specularIntensity
        aoStrength = try container.decodeIfPresent(Float.self, forKey: .aoStrength) ?? defaults.aoStrength
        delightStrength = try container.decodeIfPresent(Float.self, forKey: .delightStrength) ?? defaults.delightStrength
    }
}

/// 2D floating-point depth buffer in meters (smaller values = closer to camera).
nonisolated struct DepthField: Sendable {
    let width: Int
    let height: Int
    /// Row-major depth values in meters; NaN or <= 0 marks invalid samples.
    let values: [Float]
    let minValidDepth: Float
    let maxValidDepth: Float

    var isValid: Bool {
        width > 4 && height > 4 && values.count == width * height && maxValidDepth > minValidDepth
    }
}

/// Raw capture payload combining the camera photo and optional depth sensor data.
nonisolated struct CapturedSurfaceData: Identifiable, Sendable {
    let id: UUID
    let colorImage: CGImage
    let depthField: DepthField?
    let depthSourceLabel: String
    let captureDate: Date
    let suggestedName: String
    /// Optional normalized crop rectangle in upright image space (`[0, 1] × [0, 1]`, top-left origin)
    /// matching the on-screen 1:1 framing reticle at capture time.
    let normalizedCropRect: CGRect?

    var hasSensorDepth: Bool {
        depthField?.isValid == true
    }

    init(
        id: UUID = UUID(),
        colorImage: CGImage,
        depthField: DepthField?,
        depthSourceLabel: String,
        captureDate: Date = .now,
        suggestedName: String? = nil,
        normalizedCropRect: CGRect? = nil
    ) {
        self.id = id
        self.colorImage = colorImage
        self.depthField = depthField
        self.depthSourceLabel = depthSourceLabel
        self.captureDate = captureDate
        self.suggestedName = suggestedName ?? Self.defaultName(for: captureDate)
        self.normalizedCropRect = normalizedCropRect
    }

    private static func defaultName(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmm"
        return "Surface_\(formatter.string(from: date))"
    }
}

/// Generated set of PBR texture maps ready for preview and local device export.
nonisolated struct GeneratedPBRMaterial: Identifiable, Sendable {
    let id: UUID
    var name: String
    let createdAt: Date
    let settings: PBRGenerationSettings
    let maps: [PBRMapType: CGImage]
    let depthSourceLabel: String
    var savedDirectoryURL: URL?

    init(
        id: UUID = UUID(),
        name: String,
        createdAt: Date = .now,
        settings: PBRGenerationSettings,
        maps: [PBRMapType: CGImage],
        depthSourceLabel: String,
        savedDirectoryURL: URL? = nil
    ) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.settings = settings
        self.maps = maps
        self.depthSourceLabel = depthSourceLabel
        self.savedDirectoryURL = savedDirectoryURL
    }
}

/// Persisted metadata stored alongside exported PNG maps in `material.json`.
nonisolated struct SavedMaterialMetadata: Codable, Sendable {
    let id: UUID
    let name: String
    let createdAt: Date
    let depthSourceLabel: String
    let settings: PBRGenerationSettings
    let files: [String: String]
    let blendFile: String?

    init(
        id: UUID,
        name: String,
        createdAt: Date,
        depthSourceLabel: String,
        settings: PBRGenerationSettings,
        files: [String: String],
        blendFile: String? = nil
    ) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.depthSourceLabel = depthSourceLabel
        self.settings = settings
        self.files = files
        self.blendFile = blendFile
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        depthSourceLabel = try container.decode(String.self, forKey: .depthSourceLabel)
        settings = try container.decode(PBRGenerationSettings.self, forKey: .settings)
        files = try container.decode([String: String].self, forKey: .files)
        blendFile = try container.decodeIfPresent(String.self, forKey: .blendFile)
    }
}

/// Lightweight entry for listing saved PBR materials in the Library view.
nonisolated struct SavedMaterialSummary: Identifiable, Sendable {
    let id: UUID
    let name: String
    let createdAt: Date
    let resolution: TextureResolution
    let isSeamless: Bool
    let depthSourceLabel: String
    let directoryURL: URL
    let thumbnail: CGImage?
    let metadata: SavedMaterialMetadata
}

/// Supported 3D mesh shapes in the RealityKit material preview.
nonisolated enum PreviewMeshShape: String, CaseIterable, Identifiable, Sendable {
    case sphere = "Sphere"
    case cube = "Cube"
    case cylinder = "Cylinder"
    case plane = "Plane"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .sphere: "globe"
        case .cube: "cube"
        case .cylinder: "cylinder"
        case .plane: "square"
        }
    }
}

/// Capture workflow mode in the Capture viewfinder.
nonisolated enum CaptureMode: String, CaseIterable, Identifiable, Sendable {
    case single = "Single"
    case mosaic2x2 = "2×2 Stitch"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .single: "camera.aperture"
        case .mosaic2x2: "square.grid.2x2"
        }
    }
}

/// Ordered capture slots for the guided 2×2 multi-shot mosaic (clockwise snake scan).
nonisolated enum MosaicTileSlot: Int, CaseIterable, Identifiable, Sendable {
    case topLeft = 0
    case topRight = 1
    case bottomRight = 2
    case bottomLeft = 3

    var id: Int { rawValue }

    var column: Int {
        switch self {
        case .topLeft, .bottomLeft: 0
        case .topRight, .bottomRight: 1
        }
    }

    var row: Int {
        switch self {
        case .topLeft, .topRight: 0
        case .bottomRight, .bottomLeft: 1
        }
    }

    var stepTitle: String {
        switch self {
        case .topLeft: "1/4 · Top-Left"
        case .topRight: "2/4 · Slide Right"
        case .bottomRight: "3/4 · Slide Down"
        case .bottomLeft: "4/4 · Slide Left"
        }
    }

    var shortInstruction: String {
        switch self {
        case .topLeft: "Frame the top-left corner and capture"
        case .topRight: "Slide right until the left ghost lines up"
        case .bottomRight: "Slide down until the top ghost lines up"
        case .bottomLeft: "Slide left until top & right ghosts line up"
        }
    }
}
