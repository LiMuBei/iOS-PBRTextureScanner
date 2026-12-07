import SwiftUI
import UniformTypeIdentifiers

#if os(iOS)
import UIKit

/// Wrapper identifying a local file or folder URL to export via the native iOS Files / Cloud Drive picker.
struct ExportFileItem: Identifiable {
    let id = UUID()
    let url: URL
}

/// Presents `UIDocumentPickerViewController(forExporting:asCopy:true)` so the user can save a `.zip`
/// or unpacked material folder directly into Google Drive, OneDrive, Proton Drive, Dropbox,
/// iCloud Drive, or an SMB Windows/Mac network share.
struct DocumentExportSheet: UIViewControllerRepresentable {
    let url: URL
    var onComplete: (URL?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onComplete: onComplete)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        picker.delegate = context.coordinator
        picker.shouldShowFileExtensions = true
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onComplete: (URL?) -> Void

        init(onComplete: @escaping (URL?) -> Void) {
            self.onComplete = onComplete
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onComplete(urls.first)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onComplete(nil)
        }
    }
}

/// Presents the native iOS Share Sheet (`UIActivityViewController`) for a packaged `.zip` or file URL.
struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
#else
struct ExportFileItem: Identifiable {
    let id = UUID()
    let url: URL
}
#endif
