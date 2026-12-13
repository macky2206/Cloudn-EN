// Cloudn · SPDX-License-Identifier: AGPL-3.0-or-later
import CloudnKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// The system document picker (UIDocumentPickerViewController), presented directly by UIKit.
/// - SwiftUI's .fileImporter only works for one of several attached in the same navigation stack (the "Me" tab already has backup import);
/// - wrapping the picker in a SwiftUI sheet can make tapping "Open" do nothing (the picker dismisses itself, but wasn't presented directly).
/// So it's presented directly from the topmost view controller, dismissed by the system after picking / cancelling, then calls back
private struct DocumentPickerPresenter: UIViewControllerRepresentable {
    @Binding var isPresented: Bool
    let types: [UTType]
    let multiple: Bool
    let asCopy: Bool
    let onPick: ([URL]) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIViewController { UIViewController() }

    func updateUIViewController(_ host: UIViewController, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        guard isPresented, coordinator.picker == nil else { return }
        // asCopy: true — the system copies the file into the app's temp directory first (opening in place makes "Open" do nothing on some OS versions);
        // folders can only be opened in place (asCopy: false, giving a security-scoped URL)
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: asCopy)
        picker.allowsMultipleSelection = multiple
        picker.delegate = coordinator
        coordinator.picker = picker
        // Present after this UI update cycle ends, to avoid clashing with SwiftUI transitions
        DispatchQueue.main.async {
            guard let top = Self.topController(from: host) else { return coordinator.finish(nil) }
            Log.info("Document picker: presented (\(asCopy ? "copy" : "open in place"), types \(types.map(\.identifier).joined(separator: ",")))")
            top.present(picker, animated: true)
            picker.presentationController?.delegate = coordinator
        }
    }

    static func topController(from host: UIViewController) -> UIViewController? {
        var top = host.view.window?.rootViewController
        while let next = top?.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }

    final class Coordinator: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
        var parent: DocumentPickerPresenter
        var picker: UIDocumentPickerViewController?

        init(_ parent: DocumentPickerPresenter) { self.parent = parent }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            Log.info("Document picker: picked \(urls.count) items \(urls.map(\.lastPathComponent).joined(separator: ", "))")
            finish(urls)
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            Log.info("Document picker: cancelled")
            finish(nil)
        }
        /// Swiped down to dismiss
        func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
            Log.info("Document picker: swiped down to dismiss")
            finish(nil)
        }

        func finish(_ urls: [URL]?) {
            guard picker != nil else { return }
            picker = nil
            parent.isPresented = false
            if let urls, !urls.isEmpty { parent.onPick(urls) }
        }
    }
}

extension View {
    /// Pick files / folders with the system document picker
    /// When asCopy is true, temporary copies are returned (the caller deletes them when done); when false, security-scoped URLs of the originals
    func documentPicker(isPresented: Binding<Bool>, types: [UTType], multiple: Bool = false, asCopy: Bool = true,
                        onPick: @escaping ([URL]) -> Void) -> some View {
        background(
            DocumentPickerPresenter(isPresented: isPresented, types: types, multiple: multiple, asCopy: asCopy, onPick: onPick)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        )
    }
}

/// Export (copy) files to a location the user picks in the Files app. The system does the export, so the app needs no access to the destination folder —
/// with some signing methods the system denies "open in place" permission (tapping "Open" on a folder does nothing), but this route still works
private struct ExportPickerPresenter: UIViewControllerRepresentable {
    @Binding var urls: [URL]
    let onDone: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIViewController(context: Context) -> UIViewController { UIViewController() }

    func updateUIViewController(_ host: UIViewController, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        guard !urls.isEmpty, coordinator.picker == nil else { return }
        let picker = UIDocumentPickerViewController(forExporting: urls, asCopy: true)
        picker.delegate = coordinator
        coordinator.picker = picker
        let count = urls.count
        DispatchQueue.main.async {
            guard let top = DocumentPickerPresenter.topController(from: host) else { return coordinator.finish(false) }
            Log.info("Document picker: exporting \(count) files")
            top.present(picker, animated: true)
            picker.presentationController?.delegate = coordinator
        }
    }

    final class Coordinator: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
        var parent: ExportPickerPresenter
        var picker: UIDocumentPickerViewController?
        init(_ parent: ExportPickerPresenter) { self.parent = parent }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            Log.info("Document picker: exported \(urls.count) files")
            finish(true)
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { finish(false) }
        func presentationControllerDidDismiss(_ presentationController: UIPresentationController) { finish(false) }

        func finish(_ done: Bool) {
            guard picker != nil else { return }
            picker = nil
            parent.urls = []
            parent.onDone(done)
        }
    }
}

extension View {
    /// When urls is non-empty, present the system export UI to copy these files to a location picked in the Files app; urls is cleared afterwards
    func exportPicker(urls: Binding<[URL]>, onDone: @escaping (Bool) -> Void) -> some View {
        background(ExportPickerPresenter(urls: urls, onDone: onDone).frame(width: 0, height: 0).accessibilityHidden(true))
    }
}
