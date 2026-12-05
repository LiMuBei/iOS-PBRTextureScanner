import SwiftUI

/// Gallery of saved PBR texture packs stored locally on the device.
/// Allows opening saved materials in the 3D/2D viewer, exporting PNG packs, or deleting.
struct MaterialLibraryView: View {
    let store: LocalTextureStore

    @State private var openedMaterial: GeneratedPBRMaterial?
    @State private var errorMessage: String?
    @State private var isLoadingMaterial: Bool = false

    private let columns = [
        GridItem(.adaptive(minimum: 158), spacing: 14)
    ]

    var body: some View {
        NavigationStack {
            Group {
                if store.savedMaterials.isEmpty {
                    emptyStateView
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            storageStatusBanner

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
                        Task { await store.refreshLibrary() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(store.isRefreshing)
                }
            }
            .overlay {
                if isLoadingMaterial {
                    ProgressView("Loading PBR Maps…")
                        .padding(18)
                        .glassEffect(.regular, in: .rect(cornerRadius: 16))
                }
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

    private var storageStatusBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "internaldrive.fill")
                .foregroundStyle(.blue)
                .font(.title3)

            VStack(alignment: .leading, spacing: 2) {
                Text("Saved On Device")
                    .font(.subheadline.weight(.semibold))
                Text("Stored in Files › On My iPhone › PBRTextures for direct import into Blender.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()
        }
        .padding(12)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var emptyStateView: some View {
        ContentUnavailableView {
            Label("No Saved PBR Textures", systemImage: "folder.badge.plus")
        } description: {
            Text("Scan a flat surface in the Capture tab to generate Diffuse, Normal, Bump, Roughness, Specular, and AO maps and save them to this device.")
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

            Button(role: .destructive) {
                Task { await deleteMaterial(item) }
            } label: {
                Label("Delete from Device", systemImage: "trash")
            }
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

    private func deleteMaterial(_ summary: SavedMaterialSummary) async {
        do {
            try await store.delete(summary)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
