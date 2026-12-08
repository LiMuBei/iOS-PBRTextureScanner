# AGENTS.md

Guidance for coding agents working in **TextureScanner** (`iOS-PBRTextureScanner`).

## Project Overview

TextureScanner is a native SwiftUI app (primarily targeting iPhone, with multi-platform Xcode settings for iOS, macOS, and visionOS) that scans flat surfaces using the iPhone camera and LiDAR / Dual-Wide depth sensors and synthesizes 6 Blender- and RealityKit-ready seamless PBR texture maps on device.

- **Zero third-party dependencies**: Built exclusively with Apple frameworks (`SwiftUI`, `Observation`, `AVFoundation`, `CoreMotion`, `CoreGraphics`, `CoreImage`, `ImageIO`, `Compression`, `PhotosUI`, `RealityKit`).
- **Xcode project format**: `TextureScanner.xcodeproj/project.xcproj` uses folder-based target membership for `TextureScanner/` (excluding `Info.plist`). Any `.swift` file placed inside `TextureScanner/` is automatically compiled into the app target; root-level folders such as `Samples/` are not bundled.
- **Bundle ID**: `name.anlei.TextureScanner`

## Key Files

| Area | Path | Responsibility |
| --- | --- | --- |
| App Entry | `TextureScanner/MyApp.swift`, `TextureScanner/ContentView.swift` | Two-tab dark-mode shell (`Capture` and `Library`) |
| Models | `TextureScanner/Models/PBRTextureModels.swift` | `PBRMapType`, `TextureResolution`, `CaptureMode`, `MosaicTileSlot`, `PBRGenerationSettings`, `DepthField`, `CapturedSurfaceData`, `GeneratedPBRMaterial`, saved metadata structs |
| Capture & Depth | `TextureScanner/Services/DepthCameraController.swift` | `AVCaptureSession` (LiDAR → Dual-Wide → Dual → Triple → Wide), high-res photo + depth capture, live ~10 Hz depth plane & heatmap, ~15 Hz Y-plane mosaic tracking feed, AE/AF lock, EXIF sensor-rect transform, Photos depth import |
| Alignment | `TextureScanner/Services/AlignmentGuidanceManager.swift` | `CoreMotion` gravity + depth-plane parallel-alignment guidance (`3.5°` tolerance, haptics) |
| 2×2 Mosaic Engine | `TextureScanner/Services/MosaicLiveTracker.swift`, `MosaicStitcher.swift` | Live 64×64 optical slide tracker; 2-pass dense patch ZNCC → RANSAC 8-DOF homography, 4-tile LM bundle adjustment, loop-closure edge repair, 2D coverage DP, minimum-error DP seams, 3-band Laplacian color + depth stitching |
| PBR Engine | `TextureScanner/Services/PBRTextureGenerator.swift` | Crop resolution, linear glare suppression, exposure-preserving flat-field/contrast leveling, quadratic depth detrending, 4-band Laplacian pyramid DP quilting, normal/bump/AO/roughness/specular generation |
| Storage & Cloud Export | `TextureScanner/Services/LocalTextureStore.swift`, `BlenderMaterialExporter.swift`, `ZipPackager.swift`, `Resources/PBRMaterialTemplate.blend` | Persists 6 PNGs + patched Blender 5.0+ `.blend` (Asset-marked material + preview sphere) + `material.json` to `Documents/PBRTextures`, packages clean `.zip` archives, and exports/auto-syncs to iOS Files providers (GDrive, OneDrive, Proton Drive, iCloud, SMB) |
| Demo Data | `TextureScanner/Services/DemoSurfaceGenerator.swift` | Procedural Single & 2×2 overlapping brick, cobblestone, and oak captures with simulated LiDAR depth |
| Capture UI | `TextureScanner/Views/CaptureView.swift`, `CameraPreviewView.swift`, `AlignmentOverlayView.swift` | Viewfinder, shared `"captureStage"` coordinate mapping for reticle cropping, spirit-level HUD, 2×2 Stitch progress bar, onion-skin ghosts, live sweeping edge & target-lock ring |
| Studio & Preview | `TextureScanner/Views/MaterialStudioView.swift`, `RealityKitPreviewView.swift`, `MaterialLibraryView.swift`, `DocumentPickerModifiers.swift` | Debounced parameter sliders, 3D RealityKit PBR preview, 2D/2×2 map inspectors, saved library grid, Cloud/Files export & sync folder picker |

## Build & Verification Commands

### Build for iOS Simulator (fast check)
```bash
xcodebuild -project TextureScanner.xcodeproj \
  -scheme TextureScanner \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath /tmp/TextureScannerDerivedData \
  ARCHS=arm64 build
```

### Fast CPU Pipeline Harness (macOS `swiftc`)
Because `PBRTextureModels.swift`, `PBRTextureGenerator.swift`, and `DemoSurfaceGenerator.swift` have no UIKit/AVFoundation dependencies, you can compile and run standalone verification or visual-diff scripts directly on macOS:
```bash
swiftc -O -parse-as-library -default-isolation=MainActor \
  TextureScanner/Models/PBRTextureModels.swift \
  TextureScanner/Services/DemoSurfaceGenerator.swift \
  TextureScanner/Services/PBRTextureGenerator.swift \
  /path/to/test_harness.swift -o /tmp/test_pbr && /tmp/test_pbr
```

### Pull Real Captures from a Connected iPhone
```bash
# Find connected device UDID
xcrun devicectl list devices

# List saved PBR texture packs on the device
xcrun devicectl device info files \
  --device <UDID> \
  --domain-type appDataContainer \
  --domain-identifier name.anlei.TextureScanner \
  --subdirectory Documents/PBRTextures \
  --no-recurse

# Copy a pack locally (keep outside TextureScanner/)
xcrun devicectl device copy from \
  --device <UDID> \
  --domain-type appDataContainer \
  --domain-identifier name.anlei.TextureScanner \
  --source Documents/PBRTextures/<FolderName> \
  --destination Samples/<FolderName>
```

## Concurrency & Swift Conventions

- **Default actor isolation is `MainActor`**: `project.xcproj` sets `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` and `SWIFT_APPROACHABLE_CONCURRENCY = YES`.
  - Any model struct, enum, or background worker used inside `Task.detached` **must** be explicitly marked `nonisolated` and `Sendable`.
  - Keep `AVFoundation` session/depth/video-tracking mutable state confined to `CameraPipelineState` on `sessionQueue` / `depthQueue` / `trackingQueue` and hop back to `@MainActor` before updating `@Observable` properties.
- **Platform guards**: Preserve `#if os(iOS)` and `#if targetEnvironment(simulator)` conditionals so Simulator and non-iOS builds stay green.
- **Zero-warning policy**: Ensure `xcodebuild` compiles with zero Swift compiler warnings.

## Critical Domain Invariants

### 1. Backward-Compatible `PBRGenerationSettings`
Whenever adding or modifying a setting in `PBRGenerationSettings`:
1. Provide a default value on the stored property and memberwise `init`.
2. Decode it via `decodeIfPresent(... ) ?? defaults.<property>` in `init(from:)`. Without this, older `material.json` files already saved on a user's iPhone will silently fail to decode and disappear from `MaterialLibraryView`.
3. Update `MaterialStudioView` (slider/control) and `RealityKitPreviewView.materialCacheKey` so changes invalidate and re-upload textures to the 3D preview.

### 2. Color Space & Exposure Preservation (`PBRTextureGenerator`)
- **Linear light for photometric math**: Perform glare suppression, macro illumination leveling, de-lighting, and EV exposure scaling in **linear RGB** (`sRGBToLinearLUT` / `fastSRGBToLinear` → `fastLinearToSRGB`).
- **No upward exposure drift**: Anchor illumination/de-lighting passes to the **geometric mean** (`exp(mean(log(luma)))`) and blend ratios symmetrically in EV space using `pow(ratio, strength)`—avoid linear arithmetic mean or `1 + (ratio - 1) * strength`, which bias exposure upward and wash out shadows.
- **Output color spaces**:
  - `diffuse`: sRGB (`CGColorSpace.sRGB`)
  - `normal`: Non-Color linear RGB (`CGColorSpace.linearSRGB`), **OpenGL `+Y` convention** (`nx = -dx * scale`, `ny = dy * scale`) for Blender and RealityKit
  - `bump`, `roughness`, `specular`, `ambientOcclusion`: Non-Color 8-bit linear grayscale (`CGColorSpace.linearGray`)

### 3. Seamless Quilting & Pixel Alignment
- `makeSeamlessQuilt` expects an oversampled `(size + overlap) × (size + overlap)` input and outputs `size × size`.
- Every channel (`r`, `g`, `b`, `height`, `glare`) must be quilted using the **same** DP seam paths (`cutX`, `cutY`) so all 6 PBR maps remain 100% pixel-aligned.
- Multi-band Laplacian blend weights must satisfy `w(0) == 0` and `w(overlap - 1) == 1` across every frequency band so boundaries telescope cleanly to exact adjacent source pixels (`B(0)` and `A(overlap - 1)`).
- Pass 2 (`quiltVerticalPeriodic`) enforces horizontal periodicity (`|cutY[0] - cutY[width - 1]| <= 1`) and wraps blurs horizontally (`wrapX: true`) so all four tile corners meet seamlessly.

### 4. WYSIWYG Reticle Cropping & Sensor Orientation
- `CaptureView` establishes a shared `.coordinateSpace(name: "captureStage")` so `CameraPreviewView` (which uses `.ignoresSafeArea()`) and `AlignmentOverlayView`'s 1:1 reticle produce an exact local reticle rect regardless of safe-area or tab-bar offsets.
- `AVCaptureVideoPreviewLayer.metadataOutputRectConverted(fromLayerRect:)` returns coordinates in **raw camera sensor space**. Always convert them through `DepthCameraController.transformSensorRect(_:applying:)` using the captured photo's `exifOrientation` (or `.right` for live depth frames).
- `PBRTextureGenerator.resolvedNormalizedCropRect(for:expansionFactor:)` expands `normalizedCropRect` symmetrically by `(size + overlap) / size` when `makeSeamless` is enabled (clamped inside `[0, 1] × [0, 1]` while preserving 1:1 pixel aspect ratio) and falls back to the full centered `min(width, height)` square when `normalizedCropRect == nil` (imported photos / demo samples).

## Git & Workspace Hygiene

- **SHA-256 Git repository**: This repo uses `object-format=sha256` to match GitHub (`origin`).
- **Do not commit** pulled device samples under `Samples/`, Xcode user state under `TextureScanner.xcodeproj/xcuserdata/` or `project.xcworkspace/xcuserdata/`, or temporary test artifacts.
- Prefer small, atomic, independently compilable commits.
