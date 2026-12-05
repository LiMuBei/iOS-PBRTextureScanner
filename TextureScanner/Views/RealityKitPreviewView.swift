import RealityKit
import SwiftUI

/// Interactive 3D Physically Based Rendering preview using RealityKit.
/// Renders Diffuse, Normal, Roughness, Specular, and Ambient Occlusion maps on
/// selectable 3D geometry with orbiting studio lights and touch-orbit camera controls.
struct RealityKitPreviewView: View {
    let material: GeneratedPBRMaterial
    let meshShape: PreviewMeshShape
    let tilingRepeat: Float
    let lightAngleDegrees: Float

    @State private var modelEntity: ModelEntity?
    @State private var keyLightEntity: Entity?
    @State private var isUpdatingTextures: Bool = false

    private var materialCacheKey: String {
        "\(material.id.uuidString)_\(material.settings.makeSeamless)_\(material.settings.seamlessBlendWidth)_\(material.settings.seamlessLightingBalance)_\(material.settings.glareSuppression)_\(material.settings.albedoExposure)_\(material.settings.normalStrength)_\(material.settings.roughnessBase)_\(material.settings.specularIntensity)_\(material.settings.aoStrength)_\(material.settings.delightStrength)_\(material.settings.depthWeight)_\(material.settings.bumpContrast)_\(tilingRepeat)"
    }

    var body: some View {
        ZStack {
            RealityView { content in
                content.camera = .virtual

                // Virtual perspective camera positioned cleanly to frame the preview mesh.
                let cameraEntity = Entity()
                var perspective = PerspectiveCameraComponent()
                perspective.fieldOfViewInDegrees = 42
                cameraEntity.components.set(perspective)
                cameraEntity.look(at: .zero, from: [0, 0.06, 0.56], relativeTo: nil)
                content.add(cameraEntity)

                // Key directional light controlled by the Light Angle slider.
                let keyLight = Entity()
                let keyComponent = DirectionalLightComponent(color: .white, intensity: 3600)
                keyLight.components.set(keyComponent)
                positionKeyLight(keyLight, angleDegrees: lightAngleDegrees)
                content.add(keyLight)

                // Soft fill point light from opposite lower angle.
                let fillLight = Entity()
                let fillComponent = PointLightComponent(color: .white, intensity: 950, attenuationRadius: 4.0)
                fillLight.components.set(fillComponent)
                fillLight.position = [-0.65, -0.35, 0.55]
                content.add(fillLight)

                // Subtle rim light to separate object silhouette and highlight normal edges.
                let rimLight = Entity()
                let rimComponent = PointLightComponent(color: .white, intensity: 1400, attenuationRadius: 4.0)
                rimLight.components.set(rimComponent)
                rimLight.position = [0.4, 0.55, -0.7]
                content.add(rimLight)

                // Preview 3D mesh entity.
                let entity = ModelEntity(mesh: meshResource(for: meshShape))
                content.add(entity)
                content.cameraTarget = entity

                self.modelEntity = entity
                self.keyLightEntity = keyLight

                await applyPBRMaterial(to: entity)
            } update: { _ in
                if let entity = modelEntity {
                    entity.model?.mesh = meshResource(for: meshShape)
                }
                if let keyLight = keyLightEntity {
                    positionKeyLight(keyLight, angleDegrees: lightAngleDegrees)
                }
            }
            .realityViewCameraControls(.orbit)

            if isUpdatingTextures {
                ProgressView()
                    .controlSize(.small)
                    .padding(10)
                    .glassEffect(.regular, in: .circle)
            }
        }
        .background(
            RadialGradient(
                colors: [Color(white: 0.22), Color(white: 0.08)],
                center: .center,
                startRadius: 20,
                endRadius: 240
            )
        )
        .task(id: materialCacheKey) {
            guard let entity = modelEntity else { return }
            await applyPBRMaterial(to: entity)
        }
    }

    // MARK: - Scene Helpers

    private func meshResource(for shape: PreviewMeshShape) -> MeshResource {
        switch shape {
        case .sphere:
            return .generateSphere(radius: 0.145)
        case .cube:
            return .generateBox(size: 0.22, cornerRadius: 0.022)
        case .cylinder:
            return .generateCylinder(height: 0.24, radius: 0.115)
        case .plane:
            return .generatePlane(width: 0.29, height: 0.29, cornerRadius: 0.014)
        }
    }

    private func positionKeyLight(_ light: Entity, angleDegrees: Float) {
        let radians = angleDegrees * .pi / 180.0
        let radius: Float = 1.2
        let pos = SIMD3<Float>(cos(radians) * radius, 0.65, sin(radians) * radius)
        light.look(at: .zero, from: pos, relativeTo: nil)
    }

    private func applyPBRMaterial(to entity: ModelEntity) async {
        isUpdatingTextures = true
        defer { isUpdatingTextures = false }

        var pbr = PhysicallyBasedMaterial()
        pbr.metallic = .init(floatLiteral: 0.0)
        pbr.textureCoordinateTransform = .init(
            offset: .zero,
            scale: SIMD2<Float>(tilingRepeat, tilingRepeat),
            rotation: 0
        )

        if let diffuseImg = material.maps[.diffuse],
           let resource = try? await TextureResource(
               image: diffuseImg,
               options: .init(semantic: .color)
           ) {
            pbr.baseColor = .init(texture: .init(resource))
        }

        if let normalImg = material.maps[.normal],
           let resource = try? await TextureResource(
               image: normalImg,
               options: .init(semantic: .normal)
           ) {
            pbr.normal = .init(texture: .init(resource))
        }

        if let roughnessImg = material.maps[.roughness],
           let resource = try? await TextureResource(
               image: roughnessImg,
               options: .init(semantic: .raw)
           ) {
            pbr.roughness = .init(texture: .init(resource))
        }

        if let specularImg = material.maps[.specular],
           let resource = try? await TextureResource(
               image: specularImg,
               options: .init(semantic: .raw)
           ) {
            pbr.specular = .init(texture: .init(resource))
        }

        if let aoImg = material.maps[.ambientOcclusion],
           let resource = try? await TextureResource(
               image: aoImg,
               options: .init(semantic: .raw)
           ) {
            pbr.ambientOcclusion = .init(texture: .init(resource))
        }

        entity.model?.materials = [pbr]
    }
}
