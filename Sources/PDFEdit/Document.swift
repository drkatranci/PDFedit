import AppKit
import PDFKit

/// One open PDF file. NSDocument gives us open, save, save as, revert,
/// recent files, the "unsaved changes" prompt and undo for free.
@objc(PDFEditDocument)
final class Document: NSDocument {
    private(set) var pdf = PDFDocument()

    private var mainWindowController: MainWindowController? {
        windowControllers.first as? MainWindowController
    }

    override class var autosavesInPlace: Bool { false }

    /// File > New: a document with a single blank page.
    convenience init(type typeName: String) throws {
        self.init()
        fileType = typeName
        let page = PDFPage()
        let paper = NSPrintInfo.shared.paperSize
        if paper.width > 100, paper.height > 100 {
            page.setBounds(NSRect(origin: .zero, size: paper), for: .mediaBox)
        }
        pdf.insert(page, at: 0)
    }

    override func makeWindowControllers() {
        let controller = MainWindowController()
        addWindowController(controller)
        controller.documentDidLoad()
    }

    override func read(from url: URL, ofType typeName: String) throws {
        guard let loaded = PDFDocument(url: url) else {
            throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadCorruptFileError, userInfo: [
                NSLocalizedDescriptionKey: "The file could not be opened.",
                NSLocalizedRecoverySuggestionErrorKey: "It may be damaged or not a PDF document.",
            ])
        }
        pdf = loaded
        // Non-nil when reverting an already open document.
        mainWindowController?.documentDidLoad()
    }

    override func write(to url: URL, ofType typeName: String) throws {
        mainWindowController?.pdfView.commitTextEditing()
        guard pdf.write(to: url) else {
            throw NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError, userInfo: [
                NSLocalizedDescriptionKey: "The document could not be saved.",
            ])
        }
    }

    override func printOperation(withSettings printSettings: [NSPrintInfo.AttributeKey: Any]) throws -> NSPrintOperation {
        mainWindowController?.pdfView.commitTextEditing()
        let info = printInfo.copy() as! NSPrintInfo
        info.dictionary().addEntries(from: printSettings)
        guard let operation = pdf.printOperation(for: info, scalingMode: .pageScaleDownToFit, autoRotate: true) else {
            throw NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError, userInfo: [
                NSLocalizedDescriptionKey: "This document cannot be printed.",
            ])
        }
        return operation
    }
}
