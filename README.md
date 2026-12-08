# TextureScanner

**Turn real-world surfaces into seamless, Blender- and RealityKit-ready PBR materials directly on your iPhone.**

TextureScanner uses your iPhone's camera and depth sensors (LiDAR or Dual-Wide stereo) to capture flat surfaces—wood, brick, stone, fabric, plaster—and synthesizes a complete set of 6 pixel-aligned Physically Based Rendering (PBR) texture maps plus a ready-to-open **Blender 5.0+ `.blend`** material file completely on device, with zero third-party dependencies.

### Top Features
- **Guided Parallel Capture & 2×2 Mosaic Stitching**: Real-time spirit-level HUD (`CoreMotion` + live depth-plane normals), distance feedback, optional live depth heatmap, exact 1:1 WYSIWYG reticle cropping, and a guided **2×2 Stitch** mode with live optical slide tracking, AE/AF lock, and 8-DOF homography stitching for larger surface coverage.
- **6 Seamless PBR Maps On Device**: Generates aligned **Diffuse/Albedo**, **Normal (OpenGL `+Y`)**, **Bump/Height**, **Roughness**, **Specular**, and **Ambient Occlusion** PNGs at `512 px`, `1K`, or `2K`.
- **Lighting-Resilient Seamless Tiling**: Linear-space specular glare removal, exposure-preserving illumination/contrast leveling, and 4-band Laplacian pyramid quilting so tiles wrap cleanly on all four sides.
- **Interactive 3D & 2×2 Material Studio**: Live RealityKit PBR preview on Sphere, Cube, Cylinder, or Plane meshes with orbiting studio light, plus individual 2D map and 2×2 seam inspectors.
- **One-Click Blender 5.0+ Export**: Every saved pack includes a patched `<MaterialName>.blend` with a smooth UV preview sphere, Principled BSDF node graph, relative texture links, and **Asset Browser** tagging.
- **Flexible PC & Cloud Export**: Package as a clean `.zip` or unpacked folder for Google Drive, OneDrive, Proton Drive, iCloud Drive, Share Sheet, or direct auto-sync to a Windows/Mac SMB shared folder.

<div align="center">
  <table>
    <tr>
      <td align="center">
        <img src="docs/screenshots/capture-hud.png" alt="Guided parallel-surface capture HUD scanning a brick wall" width="290" /><br />
        <sub><b>Capture HUD</b> — Dual-Wide depth, 1:1 reticle &amp; parallel alignment</sub>
      </td>
      <td align="center">
        <img src="docs/screenshots/material-studio.png" alt="Material Studio 3D RealityKit PBR preview and generated maps" width="290" /><br />
        <sub><b>Material Studio</b> — Interactive 3D RealityKit preview &amp; 6 PBR maps</sub>
      </td>
    </tr>
  </table>
</div>

---

## Detailed Capabilities

### Guided Surface Capture
- **Automatic Depth Sensor Selection**: Uses `AVFoundation` to capture high-resolution photos paired with synchronized depth data, prioritizing **LiDAR Depth**, then **Dual-Wide**, **Dual-Cam**, **Triple-Cam**, and standard **Wide Camera** (with luminance-based relief estimation when no depth hardware is available).
- **Parallel-Surface Alignment HUD**: Combines `CoreMotion` gravity vectors with live streaming depth-plane normals (~10 Hz) to guide you into holding the phone parallel to floors, tables, or walls within `3.5°`, with haptic lock-in feedback and distance cues.
- **WYSIWYG 1:1 Reticle Cropping**: Maps the on-screen 1:1 framing box through `AVCaptureVideoPreviewLayer` into upright photo and depth coordinates (expanding symmetrically into the surrounding sensor margin when seamless tiling is enabled so the final tile matches the framed scale).
- **Live Depth Heatmap Overlay**: Optional colorized real-time depth preview cropped and contrast-normalized to the framing reticle.
- **Guided 2×2 Mosaic Stitching**: Switch between **Single** and **2×2 Stitch** in the viewfinder to scan 4 overlapping tiles (`Top-Left → Top-Right → Bottom-Right → Bottom-Left`) with automatic exposure/white-balance/focus lock after Shot 1, live ~15 Hz optical slide tracking (sweeping edge guide, target-lock ring, and snap haptics), 8-DOF homography registration + 4-tile loop-closure bundle adjustment, minimum-error DP seams, 3-band Laplacian blending, and synchronized metric depth stitching.
- **Photo Import & Procedural Demo Samples**: Import existing photos via `PhotosPicker` (automatically extracting embedded Portrait/LiDAR depth or disparity data), or test both Single and 2×2 Stitch pipelines in the iOS Simulator using 3 built-in procedural surfaces (*Terracotta Brick*, *Cobblestone*, *Oak Planks*) with simulated LiDAR depth.

### On-Device PBR Synthesis & Seamless Tiling
Runs off the main actor on CPU using CoreGraphics with zero external dependencies, producing 6 aligned maps at **512 px**, **1K (`1024 × 1024`)**, or **2K (`2048 × 2048`)**:
- **Linear-Space Glare Suppression**: Dichromatic chromaticity-excess specular removal (gated off automatically on neutral/achromatic surfaces like grey stone) plus highlight-spike suppression and local albedo inpainting for clipped glints.
- **Exposure-Preserving Illumination & Contrast Leveling**: Geometric-mean anchored, EV-symmetric linear flat-fielding, white-balance leveling, log-luminance local contrast harmonization, linear de-lighting, and a photographic **Albedo Exposure (EV)** control.
- **Quadratic Depth Detrending**: Fits and subtracts a 2D quadratic surface from the cropped depth field to remove residual camera tilt and radial depth dome curvature before fusing with luminance micro-detail.
- **4-Band Laplacian Pyramid Quilting**: Oversampled overlap-crop Efros & Freeman minimum-error dynamic-programming quilting with structure-aware gradient cost, 4 nested frequency bands, and periodic vertical seams so all four corners wrap cleanly.
- **Physically Consistent Maps**: 3×3 Scharr tangent-space OpenGL (`+Y`) normal map, multi-scale cavity ambient occlusion, and glare-aware roughness & specular maps.

### Interactive Material Studio & Local Library
- **3D RealityKit Preview**: Inspect materials in real time on a **Sphere**, **Cube**, **Cylinder**, or **Plane** with orbit camera controls, `1×–3×` UV tiling, and a `360°` studio key light angle slider.
- **2D Map & 2×2 Tile Inspector**: Inspect each generated map individually with Blender Principled BSDF wiring hints, or verify edge continuity in a `2×2` tiled view with toggleable seam guide lines.
- **On-Device Storage, Cloud Export & Auto-Sync**: Saves packs as 6 PNGs, a ready-to-open **Blender 5.0+ `<MaterialName>.blend`** (with a UV-unwrapped preview sphere, full Principled BSDF wiring, relative `//` texture links, and **Asset Browser** mark), and `material.json` under `Documents/PBRTextures/<MaterialName>/`. Export directly as a clean **`.zip` archive** or **unpacked folder** to **Google Drive**, **OneDrive**, **Proton Drive**, **Dropbox**, **iCloud Drive**, or a **Windows/Mac SMB share** via the native iOS Files picker—or set a persistent **Auto-Sync Folder** in the Library tab to mirror new scans automatically.

---

## Exported Maps & Blender Principled BSDF Setup

Each saved material folder contains `<MaterialName>.blend` (Blender 5.0+, marked as a Blender Asset with relative texture paths and a preview sphere), `material.json`, and 6 PNG files:

| Map | Filename Suffix | Color Space | Blender Principled BSDF Socket |
| --- | --- | --- | --- |
| **Diffuse / Albedo** | `*_diffuse.png` | sRGB | `Base Color` |
| **Normal (OpenGL +Y)** | `*_normal.png` | Non-Color | `Normal Map` → `Normal` |
| **Bump / Height** | `*_bump.png` | Non-Color | `Bump` / `Displacement` |
| **Roughness** | `*_roughness.png` | Non-Color | `Roughness` |
| **Specular** | `*_specular.png` | Non-Color | `Specular IOR Level` |
| **Ambient Occlusion** | `*_ao.png` | Non-Color | Multiply with `Base Color` |

---

## Project Structure

```text
TextureScanner/
├── MyApp.swift                          # App entry point
├── ContentView.swift                    # Two-tab dark UI (Capture & Library)
├── Info.plist                           # Files app sharing & export compliance configuration
├── PrivacyInfo.xcprivacy                # Apple App Store privacy manifest
├── Models/
│   └── PBRTextureModels.swift           # Map types, capture modes, settings (backward-compatible Codable), capture & metadata models
├── Resources/
│   └── PBRMaterialTemplate.blend        # Uncompressed Blender 5.0+ PBR & Asset Browser template
├── Services/
│   ├── DepthCameraController.swift      # AVFoundation photo, depth & Y-plane video streaming, AE/AF lock, EXIF alignment
│   ├── AlignmentGuidanceManager.swift   # CoreMotion + depth-plane parallel-alignment guidance & haptics
│   ├── MosaicLiveTracker.swift          # ~15 Hz 64×64 optical translation tracker guiding live 2×2 mosaic slides
│   ├── MosaicStitcher.swift             # 8-DOF homography registration, 4-tile bundle adjustment, DP seams & depth stitcher
│   ├── PBRTextureGenerator.swift        # Linear glare removal, flat-fielding, 4-band pyramid quilting, PBR map derivation
│   ├── BlenderMaterialExporter.swift    # In-place C-string patcher exporting per-material .blend files
│   ├── ZipPackager.swift                # Zero-dependency cross-platform PKZIP packager (Deflate for .blend/.json)
│   ├── LocalTextureStore.swift          # On-device storage, ZIP/folder export & security-scoped Cloud/SMB auto-sync
│   └── DemoSurfaceGenerator.swift       # Procedural Single & 2×2 brick, cobblestone, and oak surfaces with simulated LiDAR depth
└── Views/
    ├── CaptureView.swift                # Camera stage, Single/2×2 mode HUD, PhotosPicker import, demo sample launcher
    ├── CameraPreviewView.swift          # AVCaptureVideoPreviewLayer with tap-to-focus & sensor-space reticle mapping
    ├── AlignmentOverlayView.swift       # 1:1 reticle, spirit-level HUD, live 2×2 target/edge guides & depth overlay
    ├── MaterialStudioView.swift         # Live parameter tuning, 3D/2D/2×2 preview stage, save, sync & export bar
    ├── RealityKitPreviewView.swift      # Interactive RealityView PhysicallyBasedMaterial preview
    ├── DocumentPickerModifiers.swift    # Native iOS Files/Cloud Drive export picker & Share Sheet wrappers
    └── MaterialLibraryView.swift        # Saved materials grid, Cloud/PC Auto-Sync setup, export & deletion
```

---

## Requirements & Getting Started

- **Xcode** with the iOS SDK supporting SwiftUI Liquid Glass (`glassEffect`), `RealityView`, `Observation`, `AVFoundation`, `CoreMotion`, and `PhotosUI`.
- **Zero third-party dependencies** — built entirely with Apple frameworks.
- **Physical iPhone** recommended for live camera capture and LiDAR / Dual-Wide depth scanning (iOS Simulator is supported via **Samples** and **Import**).

### Running the App
1. Open `TextureScanner.xcodeproj` in Xcode.
2. Select your Apple Development team under **Signing & Capabilities** if deploying to a physical device.
3. Build and run on your iPhone (or an iOS Simulator to test with the built-in procedural surfaces).
