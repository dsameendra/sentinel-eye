// Drags a finished export out of the tray as a file promise (M-041): the download happens at the drop, under the
// name the save panel would suggest.

import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ExportDragSource: NSViewRepresentable {
    let fileName: String
    let write: @MainActor @Sendable (URL) async throws -> Void

    func makeNSView(context: Context) -> ExportDragView {
        ExportDragView()
    }

    func updateNSView(_ view: ExportDragView, context: Context) {
        view.promise = ExportFilePromise(fileName: fileName, write: write)
    }
}

final class ExportDragView: NSView, NSDraggingSource {
    var promise: ExportFilePromise?
    private var mouseDownEvent: NSEvent?

    override func mouseDown(with event: NSEvent) {
        mouseDownEvent = event
    }

    override func mouseDragged(with event: NSEvent) {
        guard let promise, let start = mouseDownEvent else { return }
        let from = start.locationInWindow, to = event.locationInWindow
        guard hypot(to.x - from.x, to.y - from.y) > 4 else { return }
        mouseDownEvent = nil

        let type = UTType(filenameExtension: (promise.fileName as NSString).pathExtension) ?? .data
        let provider = NSFilePromiseProvider(fileType: type.identifier, delegate: promise)
        provider.userInfo = promise // the delegate is held weakly, and the tray may close during the drag
        let item = NSDraggingItem(pasteboardWriter: provider)
        let point = convert(from, from: nil)
        item.setDraggingFrame(
            NSRect(x: point.x - 16, y: point.y - 16, width: 32, height: 32),
            contents: NSWorkspace.shared.icon(for: type)
        )
        beginDraggingSession(with: [item], event: start, source: self)
    }

    func draggingSession(_: NSDraggingSession, sourceOperationMaskFor _: NSDraggingContext) -> NSDragOperation {
        .copy
    }
}

final class ExportFilePromise: NSObject, NSFilePromiseProviderDelegate, Sendable {
    let fileName: String
    private let write: @MainActor @Sendable (URL) async throws -> Void

    init(fileName: String, write: @escaping @MainActor @Sendable (URL) async throws -> Void) {
        self.fileName = fileName
        self.write = write
    }

    nonisolated func filePromiseProvider(_: NSFilePromiseProvider, fileNameForType _: String) -> String {
        fileName
    }

    nonisolated func filePromiseProvider(
        _: NSFilePromiseProvider, writePromiseTo url: URL,
        completionHandler: @escaping @Sendable ((any Error)?) -> Void
    ) {
        let write = write
        Task { @MainActor in
            do {
                try await write(url)
                completionHandler(nil)
            } catch {
                completionHandler(error)
            }
        }
    }
}
