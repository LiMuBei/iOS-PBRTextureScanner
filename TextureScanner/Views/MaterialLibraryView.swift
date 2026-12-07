import SwiftUI
import UniformTypeIdentifiers

/// Gallery of saved PBR texture packs stored locally on the device.
/// Allows configuring an auto-sync Cloud/PC folder (Google Drive, OneDrive, Proton Drive,
/// iCloud Drive, or SMB share), exporting ZIP/folder packs to Files, opening in 3D/2D, or deleting.
struct MaterialLibraryView: View {
    @Bindable var store: LocalTextureStore

    @State private var openedMaterial: GeneratedPBRMaterial?
    @State private var errorMessage: String?
    @State private var statusBannerMessage: String?
    @State private var isLoadingMaterial: Bool = false
    @State private var isExporting: Bool = false
    @State private var showSyncFolderPicker: Bool = false
    @State private var exportFileItem: ExportFileItem?
    @State private var shareFileItem: ExportFileItem?

    private let columns = [
        GridItem(.adaptive(minimum: 158), spacing: 14)
    ]

    var body: some View {
        NavigationStack {
            Group {
                if store.savedMaterials.isEmpty {
                    VStack(spacing: 16) {
                        cloudSyncCard
                            .padding(.horizontal, 16)
                            .padding(.top, 12)
                        emptyStateView
                    }
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            cloudSyncCard

                            if let status = statusBannerMessage {
                                Label(status, systemImage: "checkmark.circle.fill")
                                    .font(.footnote.weight(.medium))
                                    .foregroundStyle(.green)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(12)
                                    .background(.green.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }

                            LazyVGrid(columns: columns, spacing: 14) {
                                ForEach(store.savedMaterials) { item in
                                    materialCard(item)
                                }
                            }
                        }
                        .padding(16)
                    }
                    .refreshable {
                        await store.refreshLibrary()
                    }
                }
            }
            .navigationTitle("Saved Textures")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showSyncFolderPicker = true
                    } label: {
                        Image(systemName: store.hasSyncFolder ? "folder.badge.gearshape" : "folder.badge.plus")
                    }
                    .accessibilityLabel("Choose Cloud or PC Sync Folder")
                }

                ToolbarItem(placement: .primaryAction) {
                    Button {
                        Task { await store.refreshLibrary() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(store.isRefreshing)
                }
            }
            .overlay {
                if isLoadingMaterial || isExporting {
                    ProgressView(isExporting ? "Packaging PBR Pack…" : "Loading PBR Maps…")
                        .padding(18)
                        .glassEffect(.regular, in: .rect(cornerRadius: 16))
                }
            }
            .fileImporter(
                isPresented: $showSyncFolderPicker,
                allowedContentTypes: [.folder]
            ) { result in
                handleSyncFolderSelection(result)
            }
            .alert("Library Error", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
            #if os(iOS)
            .sheet(item: $exportFileItem) { item in
                DocumentExportSheet(url: item.url) { exportedURL in
                    exportFileItem = nil
                    if let exportedURL {
                        statusBannerMessage = "Exported \(exportedURL.lastPathComponent) to Files / Cloud Drive"
                    }
                }
                .ignoresSafeArea()
            }
            .sheet(item: $shareFileItem) { item in
                ActivityShareSheet(items: [item.url])
                    .ignoresSafeArea()
            }
            .fullScreenCover(item: $openedMaterial) { material in
                MaterialStudioView(savedMaterial: material, store: store) {
                    openedMaterial = nil
                }
            }
            #else
            .sheet(item: $openedMaterial) { material in
                MaterialStudioView(savedMaterial: material, store: store) {
                    openedMaterial = nil
                }
                .frame(minWidth: 520, minHeight: 740)
            }
            #endif
        }
    }

    private var cloudSyncCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: store.hasSyncFolder ? "icloud.and.arrow.up.fill" : "externaldrive.badge.icloud")
                    .foregroundStyle(store.hasSyncFolder ? .cyan : .blue)
                    .font(.title3)

                VStack(alignment: .leading, spacing: 2) {
                    Text(store.hasSyncFolder ? "Auto-Sync: \(store.syncFolderName ?? "Cloud Folder")" : "Cloud & PC Export")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)

                    Text(
                        store.hasSyncFolder
                            ? store.syncExportFormat.hint
                            : "Auto-sync to iCloud Drive or an SMB PC share. Use Share ZIP for OneDrive, Proton Drive, or Google Drive."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                Spacer()

                if store.hasSyncFolder {
                    Menu {
                        Button {
                            showSyncFolderPicker = true
                        } label: {
                            Label("Change Folder…", systemImage: "folder")
                        }
                        Button(role: .destructive) {
                            store.clearSyncFolder()
                            statusBannerMessage = nil
                        } label: {
                            Label("Disable Auto-Sync", systemImage: "xmark.circle")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Button("Set Folder") {
                        showSyncFolderPicker = true
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.glass)
                }
            }

            if store.hasSyncFolder {
                Picker("Sync Format", selection: $store.syncExportFormat) {
                    ForEach(SyncExportFormat.allCases) { format in
                        Text(format.label).tag(format)
                    }
                }
                .pickerStyle(.segmented)
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var emptyStateView: some View {
        ContentUnavailableView {
            Label("No Saved PBR Textures", systemImage: "folder.badge.plus")
        } description: {
            Text("Scan a flat surface in the Capture tab to generate Diffuse, Normal, Bump, Roughness, Specular, AO maps, and a Blender `.blend` file.")
        }
    }

    private func materialCard(_ item: SavedMaterialSummary) -> some View {
        Button {
            Task { await openSavedMaterial(item) }
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                ZStack(alignment: .topTrailing) {
                    if let thumb = item.thumbnail {
                        Image(decorative: thumb, scale: 1.0)
                            .resizable()
                            .scaledToFill()
                            .aspectRatio(1, contentMode: .fit)
                            .clipped()
                    } else {
                        Rectangle()
                            .fill(.quaternary)
                            .aspectRatio(1, contentMode: .fit)
                            .overlay(
                                Image(systemName: "photo")
                                    .font(.title)
                                    .foregroundStyle(.secondary)
                            )
                    }

                    if item.isSeamless {
                        Image(systemName: "square.grid.2x2.fill")
                            .font(.caption2)
                            .padding(5)
                            .background(.black.opacity(0.6), in: Circle())
                            .foregroundStyle(.green)
                            .padding(8)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text(item.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    HStack(spacing: 6) {
                        Text(item.resolution.label)
                        Text("·")
                        Text(item.createdAt, style: .date)
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
                .padding(.horizontal, 4)
            }
            .padding(8)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                Task { await openSavedMaterial(item) }
            } label: {
                Label("Inspect in 3D", systemImage: "cube")
            }

            #if os(iOS)
            Divider()

            Button {
                Task { await shareZipPack(item) }
            } label: {
                Label("Share ZIP Pack…", systemImage: "square.and.arrow.up")
            }

            Button {
                Task { await exportZipToCloudFiles(item) }
            } label: {
                Label("Save ZIP to Files…", systemImage: "doc.zipper")
            }

            Button {
                exportFileItem = ExportFileItem(url: item.directoryURL)
            } label: {
                Label("Save Folder to Files…", systemImage: "folder.badge.plus")
            }
            #endif

            if let folderName = store.syncFolderName {
                Button {
                    Task { await syncItemToCloudFolder(item) }
                } label: {
                    Label("Sync to \(folderName)", systemImage: "arrow.triangle.2.circlepath")
                }
            }

            Divider()

            Button(role: .destructive) {
                Task { await deleteMaterial(item) }
            } label: {
                Label("Delete from Device", systemImage: "trash")
            }
        }
    }

    // MARK: - Actions

    private func handleSyncFolderSelection(_ result: Result<URL, any Error>) {
        switch result {
        case .success(let folderURL):
            do {
                try store.setSyncFolder(folderURL)
                statusBannerMessage = "Auto-sync enabled for \(store.syncFolderName ?? "Cloud Folder")"
            } catch {
                errorMessage = error.localizedDescription
            }
        case .failure(let error):
            errorMessage = error.localizedDescription
        }
    }

    private func openSavedMaterial(_ summary: SavedMaterialSummary) async {
        isLoadingMaterial = true
        defer { isLoadingMaterial = false }
        do {
            openedMaterial = try await store.loadMaterial(from: summary)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func exportZipToCloudFiles(_ summary: SavedMaterialSummary) async {
        isExporting = true
        defer { isExporting = false }
        do {
            let zipURL = try await store.prepareExportZipURL(for: summary)
            exportFileItem = ExportFileItem(url: zipURL)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func shareZipPack(_ summary: SavedMaterialSummary) async {
        isExporting = true
        defer { isExporting = false }
        do {
            let zipURL = try await store.prepareExportZipURL(for: summary)
            shareFileItem = ExportFileItem(url: zipURL)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func syncItemToCloudFolder(_ summary: SavedMaterialSummary) async {
        isExporting = true
        defer { isExporting = false }
        do {
            let folderName = try await store.syncToConfiguredFolder(
                directoryURL: summary.directoryURL,
                materialName: summary.name
            )
            statusBannerMessage = "Synced \(summary.name) (\(store.syncExportFormat.label)) to \(folderName)"
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func deleteMaterial(_ summary: SavedMaterialSummary) async {
        do {
            try await store.delete(summary)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
