import SwiftUI

/// Post-capture PBR texture generation, interactive 3D/2D/tiled preview,
/// parameter tuning, and local device saving workspace.
struct MaterialStudioView: View {
    enum PreviewTab: String, CaseIterable, Identifiable {
        case preview3D = "3D"
        case map2D = "2D"
        case tiled2x2 = "2×2"

        var id: String { rawValue }
    }

    let capture: CapturedSurfaceData?
    let initialMaterial: GeneratedPBRMaterial?
    let store: LocalTextureStore
    let onDismiss: () -> Void

    @State private var materialName: String
    @State private var settings: PBRGenerationSettings
    @State private var generatedMaterial: GeneratedPBRMaterial?
    @State private var isGenerating: Bool = false
    @State private var generationError: String?

    @State private var previewTab: PreviewTab = .preview3D
    @State private var selectedMap: PBRMapType = .diffuse
    @State private var selectedShape: PreviewMeshShape = .sphere
    @State private var tilingRepeat: Float = 1.0
    @State private var lightAngleDegrees: Float = 45.0
    @State private var showTileSeamGuide: Bool = false

    @State private var isSaving: Bool = false
    @State private var saveStatusMessage: String?
    @State private var saveErrorMessage: String?
    @State private var isPreparingExport: Bool = false
    @State private var exportFileItem: ExportFileItem?
    @State private var shareFileItem: ExportFileItem?

    private let generator = PBRTextureGenerator()

    init(
        capture: CapturedSurfaceData,
        store: LocalTextureStore,
        onDismiss: @escaping () -> Void
    ) {
        self.capture = capture
        self.initialMaterial = nil
        self.store = store
        self.onDismiss = onDismiss
        _materialName = State(initialValue: capture.suggestedName)
        _settings = State(initialValue: PBRGenerationSettings())
    }

    init(
        savedMaterial: GeneratedPBRMaterial,
        store: LocalTextureStore,
        onDismiss: @escaping () -> Void
    ) {
        self.capture = nil
        self.initialMaterial = savedMaterial
        self.store = store
        self.onDismiss = onDismiss
        _materialName = State(initialValue: savedMaterial.name)
        _settings = State(initialValue: savedMaterial.settings)
        _generatedMaterial = State(initialValue: savedMaterial)
    }

    private var isEditableCapture: Bool {
        capture != nil
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                previewStage
                    .frame(height: 330)

                Divider()

                ScrollView {
                    VStack(spacing: 18) {
                        if let material = generatedMaterial {
                            mapThumbnailStrip(material: material)
                        }

                        if previewTab == .preview3D {
                            lightAndPreviewControls
                        }

                        if isEditableCapture {
                            materialMetadataSection
                            seamlessSection
                            pbrTuningSection
                        } else if let material = generatedMaterial {
                            savedMaterialInfoSection(material)
                        }

                        if let error = generationError ?? saveErrorMessage {
                            Label(error, systemImage: "exclamationmark.triangle.fill")
                                .font(.footnote)
                                .foregroundStyle(.red)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(12)
                                .background(.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                        }

                        if let saveMessage = saveStatusMessage {
                            Label(saveMessage, systemImage: "checkmark.circle.fill")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(.green)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(12)
                                .background(.green.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                        }
                    }
                    .padding(16)
                    .padding(.bottom, 16)
                }

                bottomActionBar
            }
            .navigationTitle(isEditableCapture ? "Studio" : materialName)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .sheet(item: $exportFileItem) { item in
                DocumentExportSheet(url: item.url) { exportedURL in
                    exportFileItem = nil
                    if let exportedURL {
                        saveStatusMessage = "Exported \(exportedURL.lastPathComponent) to Files / Cloud Drive"
                    }
                }
                .ignoresSafeArea()
            }
            .sheet(item: $shareFileItem) { item in
                ActivityShareSheet(items: [item.url])
                    .ignoresSafeArea()
            }
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") {
                        onDismiss()
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Picker("Preview Mode", selection: $previewTab) {
                        ForEach(PreviewTab.allCases) { tab in
                            Text(tab.rawValue).tag(tab)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 148)
                }
            }
        }
        .task(id: settings) {
            await regenerateDebounced()
        }
    }

    // MARK: - Preview Stage

    @ViewBuilder
    private var previewStage: some View {
        ZStack {
            if let material = generatedMaterial {
                switch previewTab {
                case .preview3D:
                    ZStack {
                        RealityKitPreviewView(
                            material: material,
                            meshShape: selectedShape,
                            tilingRepeat: tilingRepeat,
                            lightAngleDegrees: lightAngleDegrees
                        )

                        // Floating Liquid Glass shape & tiling controls.
                        VStack {
                            HStack {
                                depthSourceBadge(material.depthSourceLabel)
                                Spacer()
                                if material.settings.makeSeamless {
                                    Label("Seamless", systemImage: "square.grid.2x2")
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .glassEffect(.regular.tint(.green.opacity(0.25)), in: .capsule)
                                }
                            }
                            .padding(12)

                            Spacer()

                            HStack {
                                // Mesh shape selector.
                                GlassEffectContainer(spacing: 4) {
                                    HStack(spacing: 4) {
                                        ForEach(PreviewMeshShape.allCases) { shape in
                                            Button {
                                                selectedShape = shape
                                            } label: {
                                                Image(systemName: shape.systemImage)
                                                    .font(.subheadline)
                                                    .frame(width: 32, height: 32)
                                                    .foregroundStyle(selectedShape == shape ? .white : .secondary)
                                            }
                                            .glassEffect(
                                                selectedShape == shape ? .regular.tint(.accentColor.opacity(0.45)) : .regular,
                                                in: .circle
                                            )
                                            .accessibilityLabel(shape.rawValue)
                                        }
                                    }
                                }

                                Spacer()

                                // UV tiling repeat selector.
                                HStack(spacing: 4) {
                                    ForEach([Float(1), Float(2), Float(3)], id: \.self) { tile in
                                        Button("\(Int(tile))×") {
                                            tilingRepeat = tile
                                        }
                                        .font(.caption.weight(.semibold))
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 6)
                                        .foregroundStyle(tilingRepeat == tile ? .white : .secondary)
                                        .glassEffect(
                                            tilingRepeat == tile ? .regular.tint(.accentColor.opacity(0.45)) : .regular,
                                            in: .capsule
                                        )
                                    }
                                }
                            }
                            .padding(12)
                        }
                    }

                case .map2D:
                    map2DPreview(material: material)

                case .tiled2x2:
                    tiledPreview(material: material)
                }
            } else {
                VStack(spacing: 12) {
                    ProgressView()
                        .controlSize(.large)
                    Text("Synthesizing PBR Maps…")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black.opacity(0.85))
            }

            if isGenerating && generatedMaterial != nil {
                VStack {
                    Spacer()
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Updating maps…")
                            .font(.caption.weight(.medium))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .glassEffect(.regular, in: .capsule)
                    .padding(.bottom, 12)
                }
            }
        }
    }

    private func map2DPreview(material: GeneratedPBRMaterial) -> some View {
        ZStack {
            Color(white: 0.1)

            if let image = material.maps[selectedMap] {
                Image(decorative: image, scale: 1.0)
                    .resizable()
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .padding(14)
            }

            VStack {
                Spacer()
                HStack(spacing: 6) {
                    Image(systemName: selectedMap.systemImage)
                    Text(selectedMap.fullTitle)
                        .fontWeight(.semibold)
                    Text("·")
                    Text(selectedMap.blenderSocketHint)
                        .foregroundStyle(.secondary)
                }
                .font(.caption)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .glassEffect(.regular, in: .capsule)
                .padding(.bottom, 10)
            }
        }
    }

    private func tiledPreview(material: GeneratedPBRMaterial) -> some View {
        ZStack {
            Color(white: 0.1)

            if let image = material.maps[selectedMap] {
                let tile = Image(decorative: image, scale: 1.0)
                    .resizable()
                    .aspectRatio(1, contentMode: .fit)

                ZStack {
                    VStack(spacing: 0) {
                        HStack(spacing: 0) {
                            tile
                            tile
                        }
                        HStack(spacing: 0) {
                            tile
                            tile
                        }
                    }
                    .aspectRatio(1, contentMode: .fit)

                    if showTileSeamGuide {
                        GeometryReader { geo in
                            Path { path in
                                path.move(to: CGPoint(x: geo.size.width / 2, y: 0))
                                path.addLine(to: CGPoint(x: geo.size.width / 2, y: geo.size.height))
                                path.move(to: CGPoint(x: 0, y: geo.size.height / 2))
                                path.addLine(to: CGPoint(x: geo.size.width, y: geo.size.height / 2))
                            }
                            .stroke(Color.cyan.opacity(0.85), style: StrokeStyle(lineWidth: 1.2, dash: [5, 4]))
                        }
                        .aspectRatio(1, contentMode: .fit)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .padding(14)
            }

            VStack {
                HStack {
                    Spacer()
                    Button {
                        showTileSeamGuide.toggle()
                    } label: {
                        Label(
                            showTileSeamGuide ? "Hide Seam Lines" : "Show Seam Lines",
                            systemImage: "plus.viewfinder"
                        )
                        .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.glass)
                    .padding(12)
                }
                Spacer()
            }
        }
    }

    private func depthSourceBadge(_ label: String) -> some View {
        Label(label, systemImage: "sensor.tag.radiowaves.forward")
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .glassEffect(.regular, in: .capsule)
    }

    // MARK: - Map Strip & Controls

    private func mapThumbnailStrip(material: GeneratedPBRMaterial) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Generated PBR Maps")
                    .font(.headline)
                Spacer()
                Text("\(material.settings.resolution.rawValue)×\(material.settings.resolution.rawValue) PNG")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(PBRMapType.allCases) { mapType in
                        let isSelected = selectedMap == mapType
                        Button {
                            selectedMap = mapType
                            if previewTab == .preview3D {
                                previewTab = .map2D
                            }
                        } label: {
                            VStack(spacing: 5) {
                                if let image = material.maps[mapType] {
                                    Image(decorative: image, scale: 1.0)
                                        .resizable()
                                        .scaledToFill()
                                        .frame(width: 66, height: 66)
                                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                .strokeBorder(
                                                    isSelected ? Color.accentColor : Color.secondary.opacity(0.25),
                                                    lineWidth: isSelected ? 2.5 : 1
                                                )
                                        )
                                }
                                Text(mapType.displayName)
                                    .font(.caption2.weight(isSelected ? .bold : .medium))
                                    .foregroundStyle(isSelected ? .primary : .secondary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    private var lightAndPreviewControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Studio Light Angle", systemImage: "sun.max.fill")
                    .font(.subheadline.weight(.medium))
                Spacer()
                Text("\(Int(lightAngleDegrees))°")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Slider(value: $lightAngleDegrees, in: 0...360)
        }
        .padding(14)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var materialMetadataSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Material Setup")
                .font(.headline)

            TextField("Material Name", text: $materialName)
                .textFieldStyle(.roundedBorder)

            HStack {
                Text("Output Resolution")
                    .font(.subheadline)
                Spacer()
                Picker("Resolution", selection: $settings.resolution) {
                    ForEach(TextureResolution.allCases) { res in
                        Text(res.label).tag(res)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 190)
            }
        }
        .padding(14)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var seamlessSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle(isOn: $settings.makeSeamless) {
                VStack(alignment: .leading, spacing: 2) {
                    Label("Make Seamless (Tileable)", systemImage: "square.grid.2x2.fill")
                        .font(.subheadline.weight(.semibold))
                    Text("Wraps all 6 PBR maps identically so edges tile cleanly in Blender.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if settings.makeSeamless {
                parameterSlider(
                    title: "Quilt Overlap Zone",
                    value: $settings.seamlessBlendWidth,
                    range: 0.12...0.36,
                    format: { "\(Int($0 * 100))%" }
                )

                parameterSlider(
                    title: "Lighting Evenness",
                    value: $settings.seamlessLightingBalance,
                    range: 0.0...1.0,
                    format: { "\(Int($0 * 100))%" }
                )
            }
        }
        .padding(14)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var pbrTuningSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("PBR Map Tuning")
                    .font(.headline)
                Spacer()
                Button("Reset") {
                    settings = PBRGenerationSettings()
                }
                .font(.caption.weight(.semibold))
            }

            if capture?.hasSensorDepth == true {
                parameterSlider(
                    title: "Depth Sensor Weight",
                    value: $settings.depthWeight,
                    range: 0.0...1.0,
                    format: { "\(Int($0 * 100))%" }
                )
            }

            parameterSlider(
                title: "Normal Strength",
                value: $settings.normalStrength,
                range: 0.5...6.0,
                format: { String(format: "%.1f", $0) }
            )

            parameterSlider(
                title: "Bump Contrast",
                value: $settings.bumpContrast,
                range: 0.4...2.4,
                format: { String(format: "%.2f", $0) }
            )

            parameterSlider(
                title: "Base Roughness",
                value: $settings.roughnessBase,
                range: 0.1...0.9,
                format: { String(format: "%.2f", $0) }
            )

            parameterSlider(
                title: "Roughness Variation",
                value: $settings.roughnessContrast,
                range: 0.0...1.6,
                format: { String(format: "%.2f", $0) }
            )

            parameterSlider(
                title: "Specular Intensity",
                value: $settings.specularIntensity,
                range: 0.1...1.0,
                format: { "\(Int($0 * 100))%" }
            )

            parameterSlider(
                title: "Ambient Occlusion",
                value: $settings.aoStrength,
                range: 0.0...1.4,
                format: { "\(Int($0 * 100))%" }
            )

            parameterSlider(
                title: "Shadow Removal (De-Light)",
                value: $settings.delightStrength,
                range: 0.0...1.0,
                format: { "\(Int($0 * 100))%" }
            )

            parameterSlider(
                title: "Glare Removal (Specular)",
                value: $settings.glareSuppression,
                range: 0.0...1.0,
                format: { "\(Int($0 * 100))%" }
            )

            parameterSlider(
                title: "Albedo Exposure",
                value: $settings.albedoExposure,
                range: -1.5...1.0,
                format: { String(format: "%+.2f EV", $0) }
            )
        }
        .padding(14)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func savedMaterialInfoSection(_ material: GeneratedPBRMaterial) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Material Details")
                .font(.headline)

            LabeledContent("Storage", value: "On Device (Files › PBRTextures)")
            LabeledContent("Resolution", value: "\(material.settings.resolution.rawValue)×\(material.settings.resolution.rawValue) px")
            LabeledContent("Seamless", value: material.settings.makeSeamless ? "Yes" : "No")
            LabeledContent("Depth Source", value: material.depthSourceLabel)
            LabeledContent("Created", value: material.createdAt.formatted(date: .abbreviated, time: .shortened))

            Divider()

            Label("Tip: Add your exported folder under Blender › Preferences › File Paths › Asset Libraries to drag-and-drop scanned materials.", systemImage: "cube.transparent")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .font(.subheadline)
        .padding(14)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func parameterSlider(
        title: String,
        value: Binding<Float>,
        range: ClosedRange<Float>,
        format: (Float) -> String
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(.subheadline)
                Spacer()
                Text(format(value.wrappedValue))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Slider(value: value, in: range)
        }
    }

    // MARK: - Bottom Action Bar

    private var bottomActionBar: some View {
        HStack(spacing: 12) {
            if isEditableCapture {
                Button {
                    Task { await saveMaterialToDevice() }
                } label: {
                    HStack(spacing: 8) {
                        if isSaving {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: store.hasSyncFolder ? "icloud.and.arrow.up" : "square.and.arrow.down")
                        }
                        Text(store.hasSyncFolder ? "Save & Sync" : "Save to Device")
                            .fontWeight(.semibold)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                }
                .buttonStyle(.glassProminent)
                .disabled(generatedMaterial == nil || isSaving || isGenerating)
            }

            Menu {
                #if os(iOS)
                Button {
                    Task { await shareZipPack() }
                } label: {
                    Label("Share ZIP Pack…", systemImage: "square.and.arrow.up")
                }

                Button {
                    Task { await exportZipToCloudFiles() }
                } label: {
                    Label("Save ZIP to Files…", systemImage: "doc.zipper")
                }

                Button {
                    Task { await exportFolderToFiles() }
                } label: {
                    Label("Save Folder to Files…", systemImage: "folder.badge.plus")
                }
                #endif

                if let folderName = store.syncFolderName {
                    Divider()
                    Button {
                        Task { await syncMaterialToCloudFolder() }
                    } label: {
                        Label("Sync to \(folderName)", systemImage: "arrow.triangle.2.circlepath")
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    if isPreparingExport {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "square.and.arrow.up")
                    }
                    Text("Export")
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: isEditableCapture ? nil : .infinity)
                .padding(.vertical, 6)
                .padding(.horizontal, isEditableCapture ? 4 : 0)
            }
            .buttonStyle(.glass)
            .disabled(generatedMaterial == nil || isPreparingExport || isGenerating)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.bar)
    }

    // MARK: - Actions

    private func regenerateDebounced() async {
        guard let capture else { return }

        // Debounce slider drags slightly so UI stays 60fps smooth while tuning.
        if generatedMaterial != nil {
            try? await Task.sleep(for: .milliseconds(160))
        }
        guard !Task.isCancelled else { return }

        isGenerating = true
        generationError = nil
        saveStatusMessage = nil

        do {
            let result = try await generator.generate(
                from: capture,
                name: materialName,
                settings: settings
            )
            guard !Task.isCancelled else { return }
            generatedMaterial = result
        } catch is CancellationError {
            return
        } catch {
            generationError = error.localizedDescription
        }
        isGenerating = false
    }

    private func resolvedMaterialForExport() -> GeneratedPBRMaterial? {
        guard var material = generatedMaterial else { return nil }
        let trimmed = materialName.trimmingCharacters(in: .whitespacesAndNewlines)
        material.name = trimmed.isEmpty ? "Untitled_Material" : trimmed
        return material
    }

    private func saveMaterialToDevice() async {
        guard var material = resolvedMaterialForExport() else { return }

        isSaving = true
        saveErrorMessage = nil
        saveStatusMessage = nil

        do {
            let result = try await store.save(material)
            material.savedDirectoryURL = result.localDirectoryURL
            generatedMaterial = material

            let localFolder = result.localDirectoryURL.lastPathComponent
            if let syncedName = result.syncedToFolderName {
                saveStatusMessage = "Saved locally & synced to \(syncedName) (\(store.syncExportFormat.label))"
            } else if let syncWarning = result.syncErrorMessage {
                saveStatusMessage = "Saved on device (Files › PBRTextures › \(localFolder))"
                saveErrorMessage = "Cloud sync skipped: \(syncWarning)"
            } else {
                saveStatusMessage = "Saved 6 PBR maps + Blender file (Files › PBRTextures › \(localFolder))"
            }
        } catch {
            saveErrorMessage = error.localizedDescription
        }
        isSaving = false
    }

    private func exportZipToCloudFiles() async {
        guard let material = resolvedMaterialForExport() else { return }
        isPreparingExport = true
        saveErrorMessage = nil
        defer { isPreparingExport = false }
        do {
            let zipURL = try await store.prepareExportZipURL(for: material)
            exportFileItem = ExportFileItem(url: zipURL)
        } catch {
            saveErrorMessage = error.localizedDescription
        }
    }

    private func exportFolderToFiles() async {
        guard let material = resolvedMaterialForExport() else { return }
        isPreparingExport = true
        saveErrorMessage = nil
        defer { isPreparingExport = false }
        do {
            let folderURL = try await store.prepareExportFolderURL(for: material)
            exportFileItem = ExportFileItem(url: folderURL)
        } catch {
            saveErrorMessage = error.localizedDescription
        }
    }

    private func shareZipPack() async {
        guard let material = resolvedMaterialForExport() else { return }
        isPreparingExport = true
        saveErrorMessage = nil
        defer { isPreparingExport = false }
        do {
            let zipURL = try await store.prepareExportZipURL(for: material)
            shareFileItem = ExportFileItem(url: zipURL)
        } catch {
            saveErrorMessage = error.localizedDescription
        }
    }

    private func syncMaterialToCloudFolder() async {
        guard let material = resolvedMaterialForExport() else { return }
        isPreparingExport = true
        saveErrorMessage = nil
        saveStatusMessage = nil
        defer { isPreparingExport = false }
        do {
            let folderURL = try await store.prepareExportFolderURL(for: material)
            let destName = try await store.syncToConfiguredFolder(
                directoryURL: folderURL,
                materialName: material.name
            )
            saveStatusMessage = "Synced \(store.syncExportFormat.label) to \(destName)"
        } catch {
            saveErrorMessage = error.localizedDescription
        }
    }
}
