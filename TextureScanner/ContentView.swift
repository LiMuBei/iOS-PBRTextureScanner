import SwiftUI

struct ContentView: View {
    @State private var store = LocalTextureStore()
    @State private var selectedTab: AppTab = .capture

    enum AppTab: Hashable {
        case capture
        case library
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            Tab("Capture", systemImage: "camera.metering.matrix", value: .capture) {
                CaptureView(store: store)
            }

            Tab("Library", systemImage: "folder.fill", value: .library) {
                MaterialLibraryView(store: store)
            }
            .badge(store.savedMaterials.count)
        }
        .preferredColorScheme(.dark)
        .task {
            await store.initializeAndRefresh()
        }
    }
}

#Preview {
    ContentView()
}
