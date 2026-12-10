// Scripted end-to-end check. Drives the real window with synthetic mouse events, saves the
// result and writes PNG snapshots. Run with Tests/run.sh <input.pdf> <output-folder>.
import AppKit
import PDFKit

setvbuf(stdout, nil, _IONBF, 0)
// Never restore windows or show the "reopen windows?" prompt in a test run.
UserDefaults.standard.register(defaults: ["ApplePersistenceIgnoreState": true, "NSQuitAlwaysKeepsWindows": false])
let input = URL(fileURLWithPath: CommandLine.arguments[1])
let outDir = URL(fileURLWithPath: CommandLine.arguments[2])
try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

let app = NSApplication.shared
let appDelegate = AppDelegate()
app.delegate = appDelegate
app.setActivationPolicy(.accessory)

var failures = 0
func check(_ ok: Bool, _ what: String) {
    print(ok ? "PASS" : "FAIL", what)
    if !ok { failures += 1 }
}

func isBlue(_ color: NSColor?) -> Bool {
    guard let c = color?.usingColorSpace(.sRGB) else { return false }
    return c.blueComponent > 0.8 && c.redComponent < 0.3
}

func snapshot(_ view: NSView, _ name: String) {
    guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
    view.cacheDisplay(in: view.bounds, to: rep)
    try? rep.representation(using: .png, properties: [:])?.write(to: outDir.appendingPathComponent(name + ".png"))
}

/// Photographs the window as it really appears on screen (an app may capture its own windows).
func windowShot(_ window: NSWindow, _ name: String) {
    typealias Capture = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
    guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return print("no capture API") }
    let capture = unsafeBitCast(symbol, to: Capture.self)
    // null rect, only this window, ignore framing + best resolution
    guard let image = capture(.null, 1 << 3, UInt32(window.windowNumber), 1 | (1 << 3))?.takeRetainedValue() else { return print("capture failed") }
    try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: outDir.appendingPathComponent(name + ".png"))
}

func render(_ page: PDFPage, _ name: String) {
    let image = page.thumbnail(of: NSSize(width: 900, height: 1200), for: .mediaBox)
    guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return }
    try? rep.representation(using: .png, properties: [:])?.write(to: outDir.appendingPathComponent(name + ".png"))
}

var halted = false
func run(_ steps: [() -> Void], at index: Int = 0) {
    guard index < steps.count, !halted else { return }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
        steps[index]()
        run(steps, at: index + 1)
    }
}

DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
    NSDocumentController.shared.openDocument(withContentsOf: input, display: true) { document, _, error in
        guard let document = document as? Document, let controller = document.windowControllers.first as? MainWindowController,
              let window = controller.window else {
            print("FAIL open", error as Any)
            exit(1)
        }
        let view = controller.pdfView
        let pdf = document.pdf
        let page = pdf.page(at: 0)!
        let undo = document.undoManager!
        undo.groupsByEvent = false

        func mouse(_ type: NSEvent.EventType, _ point: CGPoint, clicks: Int = 1) {
            let inWindow = view.convert(view.convert(point, from: page), to: nil)
            let event = NSEvent.mouseEvent(with: type, location: inWindow, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1)!
            switch type {
            case .leftMouseDown:
                // PDFKit's own click handling waits for a mouse-up; queue one so it cannot hang.
                if let up = NSEvent.mouseEvent(with: .leftMouseUp, location: inWindow, modifierFlags: [], timestamp: event.timestamp,
                                               windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 0),
                   !view.isEditingEnabled {
                    NSApp.postEvent(up, atStart: false)
                }
                view.mouseDown(with: event)
            case .leftMouseDragged: view.mouseDragged(with: event)
            default: view.mouseUp(with: event)
            }
        }
        func dragGesture(_ points: [CGPoint]) {
            undo.beginUndoGrouping()
            mouse(.leftMouseDown, points[0])
            points.dropFirst().forEach { mouse(.leftMouseDragged, $0) }
            mouse(.leftMouseUp, points.last!)
            undo.endUndoGrouping()
        }
        func grouped(_ body: () -> Void) {
            undo.beginUndoGrouping()
            body()
            undo.endUndoGrouping()
        }
        func kinds() -> [String] { page.annotations.map { $0.type ?? "?" } }

        run([
            {
                snapshot(window.contentView!, "1-opened")
                let inspect = CommandLine.arguments.count > 3 ? CommandLine.arguments[3] : ""
                if inspect == "reopened" || inspect == "image",
                   let box = page.annotations.first(where: {
                       inspect == "image" ? $0.type == "Stamp" : $0.type == "FreeText" && ($0.contents ?? "").hasPrefix("Typed")
                   }) {
                    // Manual inspection of a saved text box: as loaded, then after selecting and moving it.
                    halted = true
                    controller.setEditMode(true)
                    view.scaleFactor = 4
                    let b = box.bounds
                    view.go(to: CGRect(x: b.minX - 20, y: b.maxY + 40, width: 200, height: 120), on: page)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                        windowShot(window, "zoom-\(inspect)-1-as-loaded")
                        dragGesture([CGPoint(x: b.minX + 5, y: b.midY), CGPoint(x: b.minX + 15, y: b.midY + 5)])
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                            windowShot(window, "zoom-\(inspect)-2-after-move")
                            exit(0)
                        }
                    }
                    return
                }
                check(pdf.pageCount == 3, "opens 3 pages")
                // Viewer mode: no tools in the toolbar, clicks do not edit
                let toolbarIDs = { window.toolbar!.items.map { $0.itemIdentifier.rawValue } }
                check(!controller.isEditMode && !toolbarIDs().contains("tools") && !toolbarIDs().contains("image"), "opens as a viewer without tools: \(toolbarIDs())")
                view.tool = .editText
                mouse(.leftMouseDown, CGPoint(x: 150, y: 712))
                mouse(.leftMouseUp, CGPoint(x: 150, y: 712))
                check(!(window.firstResponder is NSTextView), "viewer mode ignores editing clicks")
                check(!view.insertImage(NSImage(contentsOfFile: "Resources/AppIcon.icns")!) && page.annotations.isEmpty, "viewer mode refuses paste")
                view.clearSelection()
                controller.toggleEditMode(nil)
                check(controller.isEditMode && toolbarIDs().contains("tools") && toolbarIDs().contains("color") && toolbarIDs().contains("image"), "Edit reveals the tools: \(toolbarIDs())")
                controller.toggleEditMode(nil)
                check(!toolbarIDs().contains("tools") && view.tool == .select, "Done hides them again")
                controller.toggleEditMode(nil)
                // Edit existing text
                view.tool = .editText
                mouse(.leftMouseDown, CGPoint(x: 150, y: 712))
                mouse(.leftMouseUp, CGPoint(x: 150, y: 712))
                check(window.firstResponder is NSTextView, "clicking page text opens an editor")
                check((window.firstResponder as? NSTextView)?.string == "Test Document — Page 1", "editor holds the original line")
            },
            {
                snapshot(window.contentView!, "2-editing-existing-text")
                if let editor = window.firstResponder as? NSTextView {
                    editor.selectAll(nil)
                    editor.insertText("Edited Heading — Works", replacementRange: editor.selectedRange())
                }
                grouped { view.commitTextEditing() }
                check(kinds() == ["FreeText"], "replacement stored as text box: \(kinds())")
                check(page.annotations.first?.contents == "Edited Heading — Works", "replacement text saved")
            },
            {
                // Body line edit
                view.tool = .editText
                mouse(.leftMouseDown, CGPoint(x: 200, y: 660))
                mouse(.leftMouseUp, CGPoint(x: 200, y: 660))
                if let editor = window.firstResponder as? NSTextView {
                    print("INFO body line:", editor.string, "| font:", editor.font?.fontName ?? "-")
                    editor.selectAll(nil)
                    editor.insertText("A slow red hen walks under the busy cat. PDFEdit lets you", replacementRange: editor.selectedRange())
                }
                grouped { view.commitTextEditing() }
                check(page.annotations.count == 2, "second line replaced")
            },
            {
                // Highlight
                if let selection = page.selection(for: CGRect(x: 72, y: 615, width: 300, height: 16)) {
                    view.setCurrentSelection(selection, animate: false)
                    grouped { view.markUpSelection(.highlight) }
                }
                check(kinds().contains("Highlight"), "highlight added")
                // Shapes
                view.tool = .rect
                dragGesture([CGPoint(x: 100, y: 400), CGPoint(x: 180, y: 350), CGPoint(x: 260, y: 300)])
                view.tool = .oval
                dragGesture([CGPoint(x: 300, y: 400), CGPoint(x: 460, y: 300)])
                view.tool = .arrow
                dragGesture([CGPoint(x: 100, y: 250), CGPoint(x: 300, y: 200)])
                view.tool = .line
                dragGesture([CGPoint(x: 330, y: 250), CGPoint(x: 500, y: 250)])
                view.tool = .draw
                dragGesture((0...40).map { CGPoint(x: 100 + CGFloat($0) * 8, y: 130 + sin(CGFloat($0) / 4) * 25) })
                check(kinds().filter { $0 == "Square" || $0 == "Circle" || $0 == "Line" || $0 == "Ink" }.count == 5, "shapes added: \(kinds())")
                // New text
                view.tool = .text
                mouse(.leftMouseDown, CGPoint(x: 100, y: 480))
                mouse(.leftMouseUp, CGPoint(x: 100, y: 480))
                (window.firstResponder as? NSTextView)?.insertText("Typed with the Text tool", replacementRange: NSRange(location: 0, length: 0))
                // Colour, font and size chosen while typing apply at once and typing continues
                let typing = window.firstResponder as? NSTextView
                view.applyColor(.systemBlue)
                view.applyFont(family: "Courier New", size: 20)
                check(window.firstResponder === typing && typing != nil, "typing continues after changing colour and font")
                // The toolbar's size menu, driven the way a click drives it
                func findPopUps(_ v: NSView) -> [NSPopUpButton] { (v as? NSPopUpButton).map { [$0] } ?? v.subviews.flatMap(findPopUps) }
                let sizeMenu = window.toolbar!.items.first { $0.itemIdentifier.rawValue == "font" }.flatMap { findPopUps($0.view!).last }
                check(sizeMenu?.titleOfSelectedItem == "20", "size menu shows the size being typed: \(sizeMenu?.titleOfSelectedItem ?? "-")")
                sizeMenu?.selectItem(withTitle: "36")
                if let sizeMenu = sizeMenu { _ = sizeMenu.target?.perform(sizeMenu.action, with: sizeMenu) }
                check(window.firstResponder === typing && typing?.font?.pointSize == 36 * view.scaleFactor, "size menu changes the text while typing: \(typing?.font?.pointSize ?? 0)")
                view.applyFont(family: nil, size: 20)
                check(typing?.textColor == .systemBlue && typing?.font?.familyName == "Courier New", "editor shows the new colour and font: \(typing?.font?.fontName ?? "-")")
                check(view.activeFontFamily == "Courier New" && view.activeFontSize == 20 && isBlue(view.activeColor), "toolbar follows the box being typed in: \(view.activeFontFamily) \(view.activeFontSize) \(view.activeColor)")
            },
            {
                snapshot(window.contentView!, "3-adding-text")
                grouped { view.commitTextEditing() }
                check(page.annotations.last?.contents == "Typed with the Text tool", "new text added")
                check(isBlue(page.annotations.last?.fontColor) && page.annotations.last?.font?.familyName == "Courier New"
                      && page.annotations.last?.font?.pointSize == 20, "finished box keeps the colour, font and size: \(page.annotations.last?.font?.fontName ?? "-") \(page.annotations.last?.fontColor as Any)")
                grouped { view.applyFont(family: "Helvetica", size: 14) }
                grouped { view.applyColor(.systemRed) }
                if CommandLine.arguments.count > 3 {
                    // Manual inspection: zoom in on the new text box and photograph the real window.
                    let mode = CommandLine.arguments[3]
                    halted = true
                    view.scaleFactor = 4
                    let box = page.annotations.last!.bounds
                    view.go(to: CGRect(x: box.minX - 20, y: box.maxY + 40, width: 200, height: 120), on: page)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                        windowShot(window, "zoom-\(mode)-1-after-typing")
                        view.tool = .select
                        dragGesture([CGPoint(x: box.minX + 5, y: box.midY), CGPoint(x: box.minX + 15, y: box.midY + 5)])
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                            windowShot(window, "zoom-\(mode)-2-after-move")
                            exit(0)
                        }
                    }
                    return
                }
                // Font and size of the selected text box
                let typed = page.annotations.last!
                check(view.selectedAnnotation === typed, "finished text box is selected")
                grouped { view.applyFont(family: "Georgia", size: 24) }
                check(typed.font?.familyName == "Georgia" && typed.font?.pointSize == 24, "font and size change: \(typed.font?.fontName ?? "-") \(typed.font?.pointSize ?? 0)")
                check(typed.bounds.width > 200, "box grows to fit bigger text: \(typed.bounds)")
                check(view.activeFontFamily == "Georgia" && view.activeFontSize == 24, "toolbar reflects selection")
                undo.undo()
                check(typed.font?.familyName == "Helvetica" && typed.font?.pointSize == 14, "undo restores font")
                undo.redo()
                // Select + move rectangle
                view.tool = .select
                dragGesture([CGPoint(x: 101, y: 350), CGPoint(x: 121, y: 340)])
                let rectangle = page.annotations.first { $0.type == "Square" }
                check(view.selectedAnnotation === rectangle, "clicking a shape selects it")
                check(abs((rectangle?.bounds.minX ?? 0) - 120) < 0.01, "dragging moves it: \(rectangle?.bounds ?? .zero)")
                undo.undo()
                check(abs((rectangle?.bounds.minX ?? 0) - 100) < 0.01, "undo restores position")
                undo.redo()
                check(abs((rectangle?.bounds.minX ?? 0) - 120) < 0.01, "redo reapplies move")
                // Resize by top-right handle
                dragGesture([CGPoint(x: 280, y: 390), CGPoint(x: 290, y: 420)])
                check(abs((rectangle?.bounds.maxY ?? 0) - 420) < 0.01, "handle resizes: \(rectangle?.bounds ?? .zero)")
            },
            {
                snapshot(window.contentView!, "4-annotated-selected")
                // Delete + undo
                let before = page.annotations.count
                grouped { view.deleteSelectedAnnotation() }
                check(page.annotations.count == before - 1, "delete removes annotation")
                undo.undo()
                check(page.annotations.count == before, "undo restores it")
                // Pages
                view.go(to: pdf.page(at: 1)!)
            },
            {
                grouped { controller.rotateRight(nil) }
                check(pdf.page(at: 1)!.rotation == 90, "rotate page 2")
                grouped { controller.insertBlankPage(nil) }
                check(pdf.pageCount == 4, "insert blank page")
                undo.undo()
                check(pdf.pageCount == 3, "undo insert")
                undo.redo()
            },
            {
                let blank = pdf.page(at: 2)!
                view.go(to: blank)
                grouped { controller.deletePages(nil) }
                check(pdf.pageCount == 3 && blank.document == nil, "delete removes the page being viewed")
                view.go(to: pdf.page(at: 0)!)
            },
            {
                // Image: place, resize from the top-right handle, move
                view.go(to: page)
                let picture = NSImage(contentsOfFile: "Resources/AppIcon.icns")!
                var placed = false
                grouped { placed = view.insertImage(picture) }
                let stamp = page.annotations.last!
                check(placed && stamp.type == "Stamp" && view.selectedAnnotation === stamp, "image placed and selected")
                stamp.bounds = CGRect(x: 380, y: 420, width: 80, height: 80)
                dragGesture([CGPoint(x: 460, y: 500), CGPoint(x: 520, y: 530)])
                check(abs(stamp.bounds.width - 140) < 0.01 && abs(stamp.bounds.height - 140) < 0.01, "image resizes in proportion: \(stamp.bounds)")
                dragGesture([CGPoint(x: 400, y: 440), CGPoint(x: 410, y: 450)])
                check(abs(stamp.bounds.minX - 390) < 0.01, "image moves: \(stamp.bounds)")
                snapshot(window.contentView!, "5-final-window")
                let saved = outDir.appendingPathComponent("saved.pdf")
                document.save(to: saved, ofType: "com.adobe.pdf", for: .saveToOperation) { error in
                    check(error == nil, "save")
                    if let reopened = PDFDocument(url: saved) {
                        check(reopened.pageCount == 3, "saved file has 3 pages")
                        check(reopened.page(at: 0)!.annotations.count == page.annotations.count, "annotations survive saving")
                        check(reopened.page(at: 1)!.rotation == 90, "rotation survives saving")
                        render(reopened.page(at: 0)!, "6-saved-page1")
                    } else {
                        check(false, "saved file reopens")
                    }
                    print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
                    exit(failures == 0 ? 0 : 1)
                }
            },
        ])
    }
}
app.run()
