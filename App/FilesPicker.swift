import SwiftUI
import UniformTypeIdentifiers

enum FilesPickerMode: Equatable { case folder, files, placeRoot(Place), placeFolders(Place) }

struct FilesPickerRequest: Identifiable {
    let id = UUID()
    let mode: FilesPickerMode
    let pane: Pane
}

struct FilesPicker: UIViewControllerRepresentable {
    let mode: FilesPickerMode
    let finish: ([URL]) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(finish) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: mode == .files ? [.data, .package] : [.folder], asCopy: false)
        switch mode {
        case .files, .placeFolders: picker.allowsMultipleSelection = true
        case .folder, .placeRoot: picker.allowsMultipleSelection = false
        }
        picker.delegate = context.coordinator
        #if DEBUG
        // For the UI tests, in the simulator of iOS 27.2 Apple's list answers to no touch of theirs: the folders in which the next pickers
        // open, one after the other. An empty one opens where iOS wants.
        if !Self.starts.isEmpty {
            let start = Self.starts.removeFirst()
            if !start.isEmpty { picker.directoryURL = URL(fileURLWithPath: start, isDirectory: true) }
        }
        #endif
        return picker
    }
    #if DEBUG
    @MainActor private static var starts = (ProcessInfo.processInfo.environment["NX_PICKER_STARTS"] ?? "").split(separator: "|", omittingEmptySubsequences: false).map(String.init)
    #endif

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let finish: ([URL]) -> Void
        init(_ finish: @escaping ([URL]) -> Void) { self.finish = finish }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { finish(urls) }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { finish([]) }
    }
}
