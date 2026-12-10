import AppKit
import PDFKit

enum Tool: Int, CaseIterable {
    case select, highlight, text, editText, note, draw, rect, oval, line, arrow

    var title: String {
        switch self {
        case .select: return "Select"
        case .highlight: return "Highlight"
        case .text: return "Text"
        case .editText: return "Edit Text"
        case .note: return "Note"
        case .draw: return "Draw"
        case .rect: return "Rectangle"
        case .oval: return "Oval"
        case .line: return "Line"
        case .arrow: return "Arrow"
        }
    }

    /// Short label used where SF Symbols are unavailable (macOS 10.15).
    var shortTitle: String {
        switch self {
        case .rect: return "Rect"
        case .text: return "Add Text"
        case .editText: return "Edit Text"
        default: return title
        }
    }

    var symbol: String {
        switch self {
        case .select: return "cursorarrow"
        case .highlight: return "highlighter"
        case .text: return "textformat"
        case .editText: return "pencil"
        case .note: return "note.text"
        case .draw: return "scribble"
        case .rect: return "rectangle"
        case .oval: return "circle"
        case .line: return "line.diagonal"
        case .arrow: return "arrow.up.right"
        }
    }
}

func symbolImage(_ name: String, _ description: String) -> NSImage? {
    if #available(macOS 11.0, *) {
        return NSImage(systemSymbolName: name, accessibilityDescription: description)
    }
    return nil
}

private func spanRect(from a: CGPoint, to b: CGPoint) -> CGRect {
    CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
}

/// A text box that draws its own text. PDFKit's built-in drawing of free-text annotations goes
/// through a low-resolution bitmap that looks blurry when zoomed in; drawing the glyphs here
/// keeps them sharp on screen and stores them as real (vector) text in the saved file.
final class TextAnnotation: PDFAnnotation {
    /// Space between the box edge and the text, in page points.
    static let padding: CGFloat = 2

    /// A sharp-drawing copy of a text box that came from a file.
    convenience init(copying other: PDFAnnotation) {
        self.init(bounds: other.bounds, forType: .freeText, withProperties: nil)
        font = other.font
        fontColor = other.fontColor
        // A box saved without a background reports a colourless colour; keep it transparent.
        color = other.color.alphaComponent > 0.01 ? other.color : .clear
        contents = other.contents
    }

    override func draw(with box: PDFDisplayBox, in context: CGContext) {
        guard shouldDisplay else { return }
        context.saveGState()
        defer { context.restoreGState() }
        if color.alphaComponent > 0.01 {
            context.setFillColor(color.cgColor)
            context.fill(bounds)
        }
        guard let text = contents, !text.isEmpty else { return }
        let previous = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        (text as NSString).draw(in: bounds.insetBy(dx: TextAnnotation.padding, dy: TextAnnotation.padding), withAttributes: [
            .font: font ?? NSFont.systemFont(ofSize: 12),
            .foregroundColor: fontColor ?? NSColor.black,
        ])
        NSGraphicsContext.current = previous
    }
}

/// A picture placed on a page. PDFKit stores what `draw` produces in the saved file, where it
/// becomes a standard stamp annotation that any PDF viewer shows.
final class ImageAnnotation: PDFAnnotation {
    var image: CGImage?

    override func draw(with box: PDFDisplayBox, in context: CGContext) {
        guard let image = image else {
            super.draw(with: box, in: context)
            return
        }
        context.draw(image, in: bounds)
    }
}

/// Draws the selection outline and resize handles above the PDF view.
private final class SelectionOverlay: NSView {
    weak var pdfView: EditorPDFView?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let view = pdfView, let annotation = view.selectedAnnotation, let page = annotation.page else { return }
        let accent = NSColor.controlAccentColor
        let outline = NSBezierPath(rect: view.convert(annotation.bounds, from: page).insetBy(dx: -2, dy: -2))
        outline.lineWidth = 1
        outline.setLineDash([4, 3], count: 2, phase: 0)
        accent.setStroke()
        outline.stroke()

        for handle in view.handles(for: annotation) {
            let p = view.convert(handle, from: page)
            let dot = NSBezierPath(ovalIn: NSRect(x: p.x - 4.5, y: p.y - 4.5, width: 9, height: 9))
            NSColor.white.setFill()
            dot.fill()
            dot.lineWidth = 1.5
            dot.stroke()
        }
    }
}

/// A PDFView that adds annotation tools: creating, selecting, moving,
/// resizing, recolouring and deleting annotations, all undoable.
final class EditorPDFView: PDFView, NSTextViewDelegate, NSPopoverDelegate {
    // MARK: State

    var tool: Tool = .select {
        didSet {
            guard tool != oldValue else { return }
            commitTextEditing()
            if tool != .select { selectedAnnotation = nil }
            if tool == .highlight { markUpSelection(.highlight) }
            onStateChange?()
        }
    }

    var selectedAnnotation: PDFAnnotation? {
        didSet {
            overlay.needsDisplay = true
            if selectedAnnotation !== oldValue { onStateChange?() }
        }
    }

    /// Off while the window is only displaying the document: clicks then just select text,
    /// follow links and fill in forms.
    var isEditingEnabled = false {
        didSet {
            guard isEditingEnabled != oldValue, !isEditingEnabled else { return }
            commitTextEditing()
            notePopover?.close()
            tool = .select
            selectedAnnotation = nil
        }
    }

    var strokeColor = NSColor.systemRed
    var highlightColor = NSColor.systemYellow
    var lineWidth: CGFloat = 2
    var fontSize: CGFloat = 14
    var fontFamily = "Helvetica"

    /// Called when the tool, selection or colour changes.
    var onStateChange: (() -> Void)?
    /// Called when a form field is edited (PDFKit does not use our undo manager for those).
    var onFormEdit: (() -> Void)?

    private let overlay = SelectionOverlay()
    private var scrollObserver: NSObjectProtocol?
    private var scaleObserver: NSObjectProtocol?

    private struct Geometry {
        var bounds: CGRect
        var start: CGPoint
        var end: CGPoint

        init(_ a: PDFAnnotation) {
            bounds = a.bounds
            start = a.startPoint
            end = a.endPoint
        }

        func apply(to a: PDFAnnotation, isLine: Bool) {
            a.bounds = bounds
            if isLine {
                a.startPoint = start
                a.endPoint = end
            }
        }
    }

    private enum Drag {
        case none
        case passthrough
        case move(PDFAnnotation, start: CGPoint, original: Geometry)
        case resize(PDFAnnotation, handle: Int, original: Geometry)
        case shape(PDFPage, start: CGPoint, annotation: PDFAnnotation?)
        case ink(PDFPage, points: [CGPoint], annotation: PDFAnnotation?)
    }

    private var drag = Drag.none

    private var textEditor: NSTextView?
    private var editingAnnotation: PDFAnnotation?
    private enum EditMode: Equatable {
        case new
        case existing
        /// Replacing text that is part of the page itself; holds the original text.
        case replacement(String)
    }

    private var editMode = EditMode.existing
    private var editingIsNew: Bool { editMode == .new }

    private var notePopover: NSPopover?
    private var noteTextView: NSTextView?
    private var noteAnnotation: PDFAnnotation?

    // MARK: Setup

    override init(frame: NSRect) {
        super.init(frame: frame)
        setUp()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setUp()
    }

    deinit {
        [scrollObserver, scaleObserver].compactMap { $0 }.forEach(NotificationCenter.default.removeObserver)
    }

    private func setUp() {
        overlay.pdfView = self
        overlay.frame = bounds
        overlay.autoresizingMask = [.width, .height]
        addSubview(overlay)
        scaleObserver = NotificationCenter.default.addObserver(forName: .PDFViewScaleChanged, object: self, queue: .main) { [weak self] _ in
            self?.viewportChanged()
        }
    }

    /// Call after assigning a document: keeps the overlay on top and tracks scrolling.
    func documentWasSet() {
        commitTextEditing()
        selectedAnnotation = nil
        addSubview(overlay, positioned: .above, relativeTo: nil)
        if let observer = scrollObserver { NotificationCenter.default.removeObserver(observer) }
        scrollObserver = nil
        guard let clip = findScrollView(in: self)?.contentView else { return }
        clip.postsBoundsChangedNotifications = true
        scrollObserver = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: .main) { [weak self] _ in
            self?.viewportChanged()
        }
    }

    private func findScrollView(in view: NSView) -> NSScrollView? {
        for sub in view.subviews {
            if let scroll = sub as? NSScrollView { return scroll }
            if let found = findScrollView(in: sub) { return found }
        }
        return nil
    }

    private func viewportChanged() {
        overlay.needsDisplay = true
        layoutTextEditor()
        scheduleSharpen()
    }

    // MARK: Sharp annotations

    private var sharpenScheduled = false

    /// Recent versions of PDFKit draw every annotation into its own layer at 1x resolution, while
    /// the page is drawn at the zoomed resolution, so annotations look pixelated when zoomed in.
    /// Raise those layers to the resolution of the page. Does nothing where PDFKit is built
    /// differently.
    private func scheduleSharpen() {
        guard !sharpenScheduled else { return }
        sharpenScheduled = true
        for delay in [0.02, 0.35] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.sharpenScheduled = false
                self?.sharpenAnnotationLayers()
            }
        }
    }

    private func sharpenAnnotationLayers() {
        guard let root = layer, let backing = window?.backingScaleFactor else { return }
        let wanted = backing * scaleFactor

        func sharpen(_ layer: CALayer) {
            // Keep very large annotations within a sensible amount of memory.
            let area = max(1, layer.bounds.width * layer.bounds.height)
            let scale = max(backing, min(wanted, (24_000_000 / area).squareRoot()))
            if abs(layer.contentsScale - scale) > 0.01 {
                layer.contentsScale = scale
                layer.setNeedsDisplay()
            }
            layer.sublayers?.forEach(sharpen)
        }
        func visit(_ layer: CALayer, depth: Int) {
            if NSStringFromClass(type(of: layer)).contains("AnnotationEffect") {
                sharpen(layer)
            } else if depth < 14 {
                layer.sublayers?.forEach { visit($0, depth: depth + 1) }
            }
        }
        visit(root, depth: 0)
    }

    override func layout() {
        super.layout()
        viewportChanged()
    }

    // MARK: Undo

    private var editUndoManager: UndoManager? {
        (window?.windowController?.document as? NSDocument)?.undoManager
    }

    private func registerUndo(_ name: String, annotation: PDFAnnotation?, undo: @escaping () -> Void, redo: @escaping () -> Void) {
        guard let manager = editUndoManager else { return }
        manager.registerUndo(withTarget: self) { view in
            view.perform(name, annotation: annotation, undo, undo: redo)
        }
        manager.setActionName(name)
    }

    /// Runs `action` now and makes it undoable with `undo`.
    private func perform(_ name: String, annotation: PDFAnnotation?, _ action: @escaping () -> Void, undo: @escaping () -> Void) {
        action()
        if let annotation = annotation { redraw(annotation) }
        registerUndo(name, annotation: annotation, undo: undo, redo: action)
        if selectedAnnotation?.page == nil { selectedAnnotation = nil }
        overlay.needsDisplay = true
        scheduleSharpen()
        onStateChange?()
    }

    /// Forces PDFKit to repaint an annotation whose properties changed.
    private func redraw(_ annotation: PDFAnnotation) {
        guard let page = annotation.page else { return }
        page.removeAnnotation(annotation)
        page.addAnnotation(annotation)
        overlay.needsDisplay = true
        scheduleSharpen()
    }

    // MARK: Annotation helpers

    private func kind(_ a: PDFAnnotation) -> String {
        (a.type ?? "").replacingOccurrences(of: "/", with: "")
    }

    private func isLine(_ a: PDFAnnotation) -> Bool { kind(a) == "Line" }
    private func isFreeText(_ a: PDFAnnotation) -> Bool { kind(a) == "FreeText" }
    private func isNote(_ a: PDFAnnotation) -> Bool { kind(a) == "Text" }
    private func isMarkup(_ a: PDFAnnotation) -> Bool { ["Highlight", "Underline", "StrikeOut", "Squiggly"].contains(kind(a)) }

    private func editableAnnotation(at point: CGPoint, on page: PDFPage) -> PDFAnnotation? {
        guard let a = page.annotation(at: point) else { return nil }
        return ["Link", "Widget", "Popup"].contains(kind(a)) ? nil : a
    }

    /// Text boxes loaded from a file are plain PDFKit annotations, which turn blurry as soon as
    /// they are changed. Swap one for a `TextAnnotation` the first time it is touched.
    private func sharpTextBox(_ a: PDFAnnotation) -> PDFAnnotation {
        guard isFreeText(a), !(a is TextAnnotation), let page = a.page else { return a }
        let replacement = TextAnnotation(copying: a)
        page.removeAnnotation(a)
        page.addAnnotation(replacement)
        return replacement
    }

    /// Resize handle positions in page coordinates.
    func handles(for a: PDFAnnotation) -> [CGPoint] {
        let b = a.bounds
        if isLine(a) {
            return [CGPoint(x: b.minX + a.startPoint.x, y: b.minY + a.startPoint.y),
                    CGPoint(x: b.minX + a.endPoint.x, y: b.minY + a.endPoint.y)]
        }
        if ["Square", "Circle", "FreeText", "Stamp"].contains(kind(a)) {
            return [CGPoint(x: b.minX, y: b.minY), CGPoint(x: b.maxX, y: b.minY),
                    CGPoint(x: b.maxX, y: b.maxY), CGPoint(x: b.minX, y: b.maxY)]
        }
        return []
    }

    private func border(_ width: CGFloat) -> PDFBorder {
        let border = PDFBorder()
        border.lineWidth = width
        return border
    }

    private func setLine(_ a: PDFAnnotation, from start: CGPoint, to end: CGPoint) {
        let pad = (a.border?.lineWidth ?? 1) * 4 + 6 // room for the arrow head
        let box = spanRect(from: start, to: end).insetBy(dx: -pad, dy: -pad)
        a.bounds = box
        a.startPoint = CGPoint(x: start.x - box.minX, y: start.y - box.minY)
        a.endPoint = CGPoint(x: end.x - box.minX, y: end.y - box.minY)
    }

    private func makeShape(from start: CGPoint, to end: CGPoint) -> PDFAnnotation {
        let a: PDFAnnotation
        switch tool {
        case .line, .arrow:
            a = PDFAnnotation(bounds: .zero, forType: .line, withProperties: nil)
            a.border = border(lineWidth)
            if tool == .arrow { a.endLineStyle = .openArrow }
            setLine(a, from: start, to: end)
        default:
            a = PDFAnnotation(bounds: spanRect(from: start, to: end), forType: tool == .rect ? .square : .circle, withProperties: nil)
            a.border = border(lineWidth)
        }
        a.color = strokeColor
        return a
    }

    private func makeInk(_ points: [CGPoint]) -> PDFAnnotation {
        var box = CGRect(origin: points[0], size: .zero)
        for p in points { box = box.union(CGRect(origin: p, size: .zero)) }
        box = box.insetBy(dx: -lineWidth - 1, dy: -lineWidth - 1)
        let path = NSBezierPath()
        path.lineJoinStyle = .round
        path.lineCapStyle = .round
        for (i, p) in points.enumerated() {
            let local = CGPoint(x: p.x - box.minX, y: p.y - box.minY)
            if i == 0 { path.move(to: local) } else { path.line(to: local) }
        }
        let a = PDFAnnotation(bounds: box, forType: .ink, withProperties: nil)
        a.border = border(lineWidth)
        a.color = strokeColor
        a.add(path)
        return a
    }

    private func finishAdding(_ a: PDFAnnotation, to page: PDFPage, name: String) {
        registerUndo(name, annotation: nil,
                     undo: { page.removeAnnotation(a) },
                     redo: { page.addAnnotation(a) })
    }

    // MARK: Commands

    /// Highlights, underlines or strikes through the selected text.
    func markUpSelection(_ type: PDFAnnotationSubtype) {
        guard isEditingEnabled, let selection = currentSelection, !(selection.string ?? "").isEmpty else { return }
        let color = type == .highlight ? highlightColor : strokeColor
        var added: [(PDFPage, PDFAnnotation)] = []
        for line in selection.selectionsByLine() {
            for page in line.pages {
                let box = line.bounds(for: page)
                guard box.width > 0.5, box.height > 0.5 else { continue }
                let a = PDFAnnotation(bounds: box, forType: type, withProperties: nil)
                a.color = color
                a.quadrilateralPoints = [
                    CGPoint(x: 0, y: box.height), CGPoint(x: box.width, y: box.height),
                    CGPoint(x: 0, y: 0), CGPoint(x: box.width, y: 0),
                ].map { NSValue(point: $0) }
                added.append((page, a))
            }
        }
        guard !added.isEmpty else { return }
        let name: String = type == .highlight ? "Highlight" : (type == .underline ? "Underline" : "Strikethrough")
        clearSelection()
        perform(name, annotation: nil,
                { added.forEach { $0.0.addAnnotation($0.1) } },
                undo: { added.forEach { $0.0.removeAnnotation($0.1) } })
    }

    func deleteSelectedAnnotation() {
        guard let a = selectedAnnotation, let page = a.page else { return }
        selectedAnnotation = nil
        perform("Delete Annotation", annotation: nil,
                { page.removeAnnotation(a) },
                undo: { page.addAnnotation(a) })
    }

    // MARK: Images

    /// Edit > Paste: places an image from the clipboard on the page being viewed.
    @objc func paste(_ sender: Any?) {
        guard isEditingEnabled else {
            NSSound.beep()
            return
        }
        let pasteboard = NSPasteboard.general
        var image: NSImage?
        // An image file copied in Finder: load the file itself, not its icon.
        let options: [NSPasteboard.ReadingOptionKey: Any] = [
            .urlReadingFileURLsOnly: true,
            .urlReadingContentsConformToTypes: ["public.image"],
        ]
        if let url = (pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL])?.first {
            image = NSImage(contentsOf: url)
        }
        if image == nil, NSImage.canInit(with: pasteboard) {
            image = NSImage(pasteboard: pasteboard)
        }
        guard let found = image, insertImage(found) else {
            NSSound.beep()
            return
        }
    }

    /// Adds `image` to the middle of the visible page, selected and ready to move or resize.
    @discardableResult
    func insertImage(_ image: NSImage) -> Bool {
        commitTextEditing()
        let centre = CGPoint(x: bounds.midX, y: bounds.midY)
        guard isEditingEnabled, let page = page(for: centre, nearest: true) ?? currentPage,
              let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              source.width > 0, source.height > 0 else { return false }

        // Redraw as plain 8-bit sRGB so every viewer renders it, and cap very large pictures.
        let shrink = min(1, 3000 / CGFloat(max(source.width, source.height)))
        let pixelWidth = max(1, Int(CGFloat(source.width) * shrink))
        let pixelHeight = max(1, Int(CGFloat(source.height) * shrink))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: pixelWidth, height: pixelHeight, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        context.interpolationQuality = .high
        context.draw(source, in: CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
        guard let normalized = context.makeImage() else { return false }

        let pageBox = page.bounds(for: .cropBox)
        var size = image.size.width > 0 && image.size.height > 0 ? image.size : CGSize(width: source.width, height: source.height)
        let fit = min(1, pageBox.width * 0.6 / size.width, pageBox.height * 0.6 / size.height)
        size = CGSize(width: size.width * fit, height: size.height * fit)
        var origin = convert(centre, to: page)
        origin.x = min(max(origin.x - size.width / 2, pageBox.minX), pageBox.maxX - size.width)
        origin.y = min(max(origin.y - size.height / 2, pageBox.minY), pageBox.maxY - size.height)

        let a = ImageAnnotation(bounds: CGRect(origin: origin, size: size), forType: .stamp, withProperties: nil)
        a.image = normalized
        page.addAnnotation(a)
        finishAdding(a, to: page, name: "Paste Image")
        tool = .select
        selectedAnnotation = a
        window?.makeFirstResponder(self)
        return true
    }

    @objc func delete(_ sender: Any?) {
        deleteSelectedAnnotation()
    }

    /// The colour the toolbar colour well should show.
    var activeColor: NSColor {
        if let a = editingAnnotation { return a.fontColor ?? strokeColor }
        if let a = selectedAnnotation {
            return isFreeText(a) ? (a.fontColor ?? strokeColor) : a.color
        }
        return tool == .highlight ? highlightColor : strokeColor
    }

    func applyColor(_ color: NSColor) {
        // A box being typed in changes on the spot and stays open for typing.
        if let a = editingAnnotation {
            let old = a.fontColor ?? strokeColor
            strokeColor = color
            let set: (NSColor) -> Void = { [weak self] value in
                a.fontColor = value
                if self?.editingAnnotation === a {
                    self?.textEditor?.textColor = value
                    self?.textEditor?.insertionPointColor = value
                }
            }
            if !editingIsNew {
                registerUndo("Change Colour", annotation: a, undo: { set(old) }, redo: { set(color) })
            }
            set(color)
            return
        }
        guard let a = selectedAnnotation else {
            if tool == .highlight { highlightColor = color } else { strokeColor = color }
            return
        }
        let text = isFreeText(a)
        let old = activeColor
        if !isMarkup(a) && !isNote(a) { strokeColor = color }
        perform("Change Colour", annotation: a,
                { if text { a.fontColor = color } else { a.color = color } },
                undo: { if text { a.fontColor = old } else { a.color = old } })
    }

    func adjustLineWidth(by delta: CGFloat) {
        lineWidth = min(12, max(1, lineWidth + delta))
        guard let a = selectedAnnotation, ["Square", "Circle", "Line", "Ink"].contains(kind(a)) else { return }
        let old = a.border?.lineWidth ?? 1
        let new = min(12, max(1, old + delta))
        guard new != old else { return }
        perform("Change Line Width", annotation: a,
                { [unowned self] in a.border = self.border(new) },
                undo: { [unowned self] in a.border = self.border(old) })
    }

    func adjustFontSize(by delta: CGFloat) {
        applyFont(family: nil, size: activeFontSize + delta)
    }

    /// The font family and size the toolbar should show: the selected text box's, or the
    /// ones new text will use.
    var activeFontFamily: String {
        if let family = editingAnnotation?.font?.familyName { return family }
        if let a = selectedAnnotation, isFreeText(a), let family = a.font?.familyName { return family }
        return fontFamily
    }

    var activeFontSize: CGFloat {
        if let font = editingAnnotation?.font { return font.pointSize }
        if let a = selectedAnnotation, isFreeText(a), let font = a.font { return font.pointSize }
        return fontSize
    }

    private func font(family: String, size: CGFloat) -> NSFont {
        NSFontManager.shared.font(withFamily: family, traits: [], weight: 5, size: size)
            ?? NSFont(name: "Helvetica", size: size) ?? NSFont.systemFont(ofSize: size)
    }

    /// Changes the font of the selected text box and of text added from now on.
    /// Pass nil to leave the family or the size as it is.
    private func resolvedFont(from oldFont: NSFont, family: String?, size: CGFloat?) -> NSFont {
        var newFont = oldFont
        if let family = family, family != oldFont.familyName {
            let converted = NSFontManager.shared.convert(oldFont, toFamily: family)
            newFont = converted.familyName == family ? converted : font(family: family, size: oldFont.pointSize)
        }
        if let size = size, size != newFont.pointSize {
            newFont = NSFontManager.shared.convert(newFont, toSize: size)
        }
        return newFont
    }

    func applyFont(family: String?, size: CGFloat?) {
        let newSize = size.map { min(288, max(4, $0)) }
        if let family = family { fontFamily = family }
        if let newSize = newSize { fontSize = newSize }

        // A box being typed in changes on the spot and stays open for typing.
        if let a = editingAnnotation, let oldFont = a.font {
            let newFont = resolvedFont(from: oldFont, family: family, size: newSize)
            guard newFont != oldFont else { return }
            let set: (NSFont) -> Void = { [weak self] font in
                a.font = font
                self?.layoutTextEditor()
            }
            if !editingIsNew {
                registerUndo("Change Font", annotation: a, undo: { set(oldFont) }, redo: { set(newFont) })
            }
            set(newFont)
            onStateChange?()
            return
        }

        guard let a = selectedAnnotation, isFreeText(a), let oldFont = a.font else {
            onStateChange?()
            return
        }
        let newFont = resolvedFont(from: oldFont, family: family, size: newSize)
        guard newFont != oldFont else { return }

        // Refit the box to the text; a box that covers original page text never shrinks.
        let oldBounds = a.bounds
        let natural = fittedBounds(for: a, text: a.contents ?? "", font: newFont, keepWidth: false)
        let covers = a.color.alphaComponent > 0.01
        let width = covers ? max(oldBounds.width, natural.width) : natural.width
        let height = covers ? max(oldBounds.height, natural.height) : natural.height
        let newBounds = CGRect(x: oldBounds.minX, y: oldBounds.maxY - height, width: width, height: height)
        perform("Change Font", annotation: a,
                { a.font = newFont; a.bounds = newBounds },
                undo: { a.font = oldFont; a.bounds = oldBounds })
    }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        commitTextEditing()
        let viewPoint = convert(event.locationInWindow, from: nil)
        guard isEditingEnabled, let page = page(for: viewPoint, nearest: true) else {
            drag = .passthrough
            super.mouseDown(with: event)
            return
        }
        let point = convert(viewPoint, to: page)

        switch tool {
        case .select:
            if let selected = selectedAnnotation, selected.page == page {
                let radius = 7 / max(scaleFactor, 0.1)
                if let index = handles(for: selected).firstIndex(where: { hypot($0.x - point.x, $0.y - point.y) <= radius }) {
                    window?.makeFirstResponder(self)
                    drag = .resize(selected, handle: index, original: Geometry(selected))
                    return
                }
            }
            if let found = editableAnnotation(at: point, on: page) {
                let hit = sharpTextBox(found)
                window?.makeFirstResponder(self)
                selectedAnnotation = hit
                if event.clickCount == 2 {
                    drag = .none
                    if isFreeText(hit) { beginTextEditing(hit, isNew: false) } else if isNote(hit) { editNote(hit) }
                    return
                }
                drag = isMarkup(hit) ? .none : .move(hit, start: point, original: Geometry(hit))
                return
            }
            selectedAnnotation = nil
            if let hit = page.annotation(at: point), kind(hit) == "Widget" { onFormEdit?() }
            drag = .passthrough
            super.mouseDown(with: event)

        case .highlight:
            clearSelection()
            drag = .passthrough
            super.mouseDown(with: event)
            markUpSelection(.highlight)

        case .text:
            window?.makeFirstResponder(self)
            let font = self.font(family: fontFamily, size: fontSize)
            let height = ceil(fontSize * 1.3) + 8
            let a = TextAnnotation(bounds: CGRect(x: point.x, y: point.y - height / 2, width: 160, height: height), forType: .freeText, withProperties: nil)
            a.font = font
            a.fontColor = strokeColor
            a.color = .clear
            a.contents = ""
            page.addAnnotation(a)
            drag = .none
            tool = .select
            beginTextEditing(a, isNew: true)

        case .editText:
            window?.makeFirstResponder(self)
            drag = .none
            if let hit = editableAnnotation(at: point, on: page), isFreeText(hit) {
                tool = .select
                beginTextEditing(sharpTextBox(hit), isNew: false)
            } else if !beginReplacingText(at: point, on: page) {
                NSSound.beep()
            }

        case .note:
            window?.makeFirstResponder(self)
            let a = PDFAnnotation(bounds: CGRect(x: point.x - 11, y: point.y - 11, width: 22, height: 22), forType: .text, withProperties: nil)
            a.iconType = .note
            a.color = highlightColor
            a.contents = ""
            page.addAnnotation(a)
            finishAdding(a, to: page, name: "Add Note")
            drag = .none
            tool = .select
            selectedAnnotation = a
            editNote(a)

        case .draw:
            window?.makeFirstResponder(self)
            drag = .ink(page, points: [point], annotation: nil)

        case .rect, .oval, .line, .arrow:
            window?.makeFirstResponder(self)
            drag = .shape(page, start: point, annotation: nil)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let viewPoint = convert(event.locationInWindow, from: nil)
        switch drag {
        case .none:
            break
        case .passthrough:
            super.mouseDragged(with: event)

        case let .move(a, start, original):
            guard let page = a.page else { return }
            let p = convert(viewPoint, to: page)
            a.bounds = original.bounds.offsetBy(dx: p.x - start.x, dy: p.y - start.y)
            redraw(a)

        case let .resize(a, handle, original):
            guard let page = a.page else { return }
            let p = convert(viewPoint, to: page)
            if isLine(a) {
                let o = original.bounds.origin
                let start = CGPoint(x: o.x + original.start.x, y: o.y + original.start.y)
                let end = CGPoint(x: o.x + original.end.x, y: o.y + original.end.y)
                if handle == 0 { setLine(a, from: p, to: end) } else { setLine(a, from: start, to: p) }
            } else {
                let b = original.bounds
                let corners = [CGPoint(x: b.minX, y: b.minY), CGPoint(x: b.maxX, y: b.minY),
                               CGPoint(x: b.maxX, y: b.maxY), CGPoint(x: b.minX, y: b.maxY)]
                let anchor = corners[(handle + 2) % 4]
                var box = spanRect(from: anchor, to: p)
                box.size.width = max(box.width, 8)
                box.size.height = max(box.height, 8)
                if kind(a) == "Stamp", b.width > 0, b.height > 0 {
                    // Pictures keep their proportions.
                    let scale = max(box.width / b.width, box.height / b.height)
                    box.size = CGSize(width: b.width * scale, height: b.height * scale)
                    box.origin.x = p.x >= anchor.x ? anchor.x : anchor.x - box.width
                    box.origin.y = p.y >= anchor.y ? anchor.y : anchor.y - box.height
                }
                a.bounds = box
            }
            redraw(a)

        case let .shape(page, start, existing):
            let p = convert(viewPoint, to: page)
            if let existing = existing { page.removeAnnotation(existing) }
            let a = makeShape(from: start, to: p)
            page.addAnnotation(a)
            drag = .shape(page, start: start, annotation: a)

        case .ink(let page, var points, let existing):
            points.append(convert(viewPoint, to: page))
            if let existing = existing { page.removeAnnotation(existing) }
            let a = makeInk(points)
            page.addAnnotation(a)
            drag = .ink(page, points: points, annotation: a)
        }
    }

    override func mouseUp(with event: NSEvent) {
        let finished = drag
        drag = .none
        scheduleSharpen()
        switch finished {
        case .none:
            break
        case .passthrough:
            super.mouseUp(with: event)
            if tool == .highlight { markUpSelection(.highlight) }

        case let .move(a, _, original), let .resize(a, _, original):
            let line = isLine(a)
            let final = Geometry(a)
            guard final.bounds != original.bounds else { return }
            let name: String
            if case .move = finished { name = "Move" } else { name = "Resize" }
            registerUndo(name, annotation: a,
                         undo: { original.apply(to: a, isLine: line) },
                         redo: { final.apply(to: a, isLine: line) })

        case let .shape(page, _, annotation):
            guard let a = annotation else { return }
            let size = isLine(a) ? hypot(a.endPoint.x - a.startPoint.x, a.endPoint.y - a.startPoint.y) : max(a.bounds.width, a.bounds.height)
            if size < 4 {
                page.removeAnnotation(a)
            } else {
                finishAdding(a, to: page, name: "Add \(tool.title)")
            }

        case let .ink(page, points, annotation):
            guard let a = annotation else { return }
            if points.count < 2 {
                page.removeAnnotation(a)
            } else {
                finishAdding(a, to: page, name: "Draw")
            }
        }
    }

    override func mouseMoved(with event: NSEvent) {
        switch tool {
        case .select, .highlight:
            super.mouseMoved(with: event)
        default:
            NSCursor.crosshair.set()
        }
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 51 where selectedAnnotation != nil, 117 where selectedAnnotation != nil: // delete, forward delete
            deleteSelectedAnnotation()
        case 53 where isEditingEnabled: // escape
            if selectedAnnotation != nil { selectedAnnotation = nil } else { tool = .select }
        default:
            super.keyDown(with: event)
        }
    }

    // MARK: Text boxes

    private func fittedBounds(for a: PDFAnnotation, text: String, font: NSFont, keepWidth: Bool) -> CGRect {
        let pageBox = a.page?.bounds(for: .cropBox) ?? CGRect(x: 0, y: 0, width: 612, height: 792)
        let pad = TextAnnotation.padding * 2
        let maxWidth = keepWidth ? max(20, a.bounds.width - pad) : max(60, pageBox.maxX - a.bounds.minX - 12)
        let size = (text as NSString).boundingRect(
            with: NSSize(width: maxWidth, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font]).size
        let width = keepWidth ? a.bounds.width : ceil(size.width) + pad + 2
        let height = max(ceil(size.height) + pad, keepWidth ? a.bounds.height : 0)
        return CGRect(x: a.bounds.minX, y: a.bounds.maxY - height, width: width, height: height)
    }

    private func beginTextEditing(_ a: PDFAnnotation, isNew: Bool) {
        beginTextEditing(a, mode: isNew ? .new : .existing)
    }

    private func beginTextEditing(_ a: PDFAnnotation, mode: EditMode) {
        commitTextEditing()
        let editor = NSTextView(frame: .zero)
        editor.isRichText = false
        editor.allowsUndo = false
        editor.drawsBackground = true
        if case .replacement = mode { editor.backgroundColor = a.color } else { editor.backgroundColor = .white }
        editor.insertionPointColor = a.fontColor ?? .black
        editor.textColor = a.fontColor ?? .black
        editor.string = a.contents ?? ""
        editor.isVerticallyResizable = false
        editor.isHorizontallyResizable = false
        editor.textContainer?.widthTracksTextView = false
        editor.textContainer?.lineFragmentPadding = 0
        editor.wantsLayer = true
        editor.layer?.borderWidth = 1
        editor.layer?.borderColor = NSColor.controlAccentColor.cgColor
        editor.delegate = self

        a.shouldDisplay = false
        redraw(a)
        textEditor = editor
        editingAnnotation = a
        editMode = mode
        selectedAnnotation = nil
        addSubview(editor, positioned: .above, relativeTo: nil)
        layoutTextEditor()
        window?.makeFirstResponder(editor)
        onStateChange?()
        if case .replacement = mode {
            editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
        } else {
            editor.selectAll(nil)
        }
    }

    private func layoutTextEditor() {
        guard let editor = textEditor, let a = editingAnnotation, let page = a.page,
              let container = editor.textContainer, let layoutManager = editor.layoutManager else { return }
        let scale = scaleFactor
        let base = a.font ?? NSFont.systemFont(ofSize: fontSize)
        editor.font = NSFont(descriptor: base.fontDescriptor, size: base.pointSize * scale) ?? base
        let pad = TextAnnotation.padding * scale
        editor.textContainerInset = NSSize(width: pad, height: pad)

        let viewRect = convert(a.bounds, from: page)
        let pageBox = page.bounds(for: .cropBox)
        let grows = editMode != .existing
        let wrapWidth = (grows ? max(a.bounds.width, pageBox.maxX - a.bounds.minX - 12, 60) : a.bounds.width) * scale
        container.containerSize = NSSize(width: max(20, wrapWidth - 2 * pad), height: .greatestFiniteMagnitude)
        layoutManager.ensureLayout(for: container)
        let used = layoutManager.usedRect(for: container)
        let minWidth = editingIsNew ? 90 * scale : viewRect.width
        let width = grows ? max(minWidth, min(wrapWidth, used.width + 2 * pad + 14)) : viewRect.width
        let height = max(used.height + 2 * pad, editingIsNew ? 0 : viewRect.height)
        editor.frame = NSRect(x: viewRect.minX, y: viewRect.maxY - height, width: width, height: height)
    }

    func textDidChange(_ notification: Notification) {
        if (notification.object as? NSTextView) === textEditor { layoutTextEditor() }
    }

    func textDidEndEditing(_ notification: Notification) {
        // The keyboard is already moving to whatever was clicked; do not pull it back.
        if (notification.object as? NSTextView) === textEditor { commitTextEditing(restoreFocus: false) }
    }

    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if textView === textEditor, selector == #selector(NSResponder.cancelOperation(_:)) {
            commitTextEditing()
            return true
        }
        return false
    }

    /// Ends in-place text editing and stores the text in the annotation.
    func commitTextEditing(restoreFocus: Bool = true) {
        guard let editor = textEditor, let a = editingAnnotation else { return }
        let isNew = editingIsNew
        let mode = editMode
        textEditor = nil
        editingAnnotation = nil
        editor.delegate = nil
        let hadFocus = window?.firstResponder === editor
        editor.removeFromSuperview()
        if hadFocus && restoreFocus { window?.makeFirstResponder(self) }

        a.shouldDisplay = true
        guard let page = a.page else { return }
        let text = editor.string.trimmingCharacters(in: .whitespacesAndNewlines)
        let oldText = a.contents ?? ""
        let oldBounds = a.bounds

        if case let .replacement(original) = mode {
            // Unchanged text: leave the page as it was.
            if text == original {
                page.removeAnnotation(a)
                return
            }
            let font = a.font ?? NSFont.systemFont(ofSize: fontSize)
            let fitted = fittedBounds(for: a, text: text, font: font, keepWidth: false)
            let width = max(oldBounds.width, fitted.width)
            let height = max(oldBounds.height, fitted.height)
            a.contents = text
            a.bounds = CGRect(x: oldBounds.minX, y: oldBounds.maxY - height, width: width, height: height)
            redraw(a)
            finishAdding(a, to: page, name: "Edit Text")
            selectedAnnotation = a
            return
        }

        if text.isEmpty {
            if isNew {
                page.removeAnnotation(a)
            } else {
                redraw(a)
                perform("Delete Text", annotation: nil, { page.removeAnnotation(a) }, undo: { page.addAnnotation(a) })
            }
            return
        }
        let newBounds = fittedBounds(for: a, text: text, font: a.font ?? NSFont.systemFont(ofSize: fontSize), keepWidth: !isNew)
        if isNew {
            a.contents = text
            a.bounds = newBounds
            redraw(a)
            finishAdding(a, to: page, name: "Add Text")
        } else if text != oldText || newBounds != oldBounds {
            perform("Edit Text", annotation: a,
                    { a.contents = text; a.bounds = newBounds },
                    undo: { a.contents = oldText; a.bounds = oldBounds })
        } else {
            redraw(a)
        }
        selectedAnnotation = a
    }

    // MARK: Editing text that is part of the page

    /// PDFKit cannot rewrite a page's own text, so the clicked line is covered with a box in the
    /// page's background colour and the replacement is typed on top in a matching font.
    private func beginReplacingText(at point: CGPoint, on page: PDFPage) -> Bool {
        guard let line = page.selectionForLine(at: point) else { return false }
        let original = (line.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let box = line.bounds(for: page)
        guard !original.isEmpty, box.width > 1, box.height > 1, box.insetBy(dx: -4, dy: -4).contains(point) else { return false }

        var font = NSFont(name: "Helvetica", size: max(6, box.height * 0.78)) ?? NSFont.systemFont(ofSize: 12)
        var color = NSColor.black
        if let styled = line.attributedString, styled.length > 0 {
            let attributes = styled.attributes(at: 0, effectiveRange: nil)
            if let found = attributes[.font] as? NSFont { font = usableFont(from: found, for: original, width: box.width, on: page) }
            if let found = attributes[.foregroundColor] as? NSColor { color = found }
        }

        let cover = box.insetBy(dx: -2, dy: -2)
        let a = TextAnnotation(bounds: cover, forType: .freeText, withProperties: nil)
        a.font = font
        a.fontColor = color
        a.color = backgroundColor(of: page, beside: box)
        a.contents = original
        page.addAnnotation(a)
        tool = .select
        beginTextEditing(a, mode: .replacement(original))
        return true
    }

    /// PDFKit silently reports Times New Roman for text whose real font is not installed (or is
    /// the private system font). When the page does not actually use a Times font, pick the
    /// common font whose width for this line is closest to the original.
    private func usableFont(from found: NSFont, for text: String, width: CGFloat, on page: PDFPage) -> NSFont {
        let size = found.pointSize
        let isFallback = found.fontName.hasPrefix(".") || NSFont(name: found.fontName, size: size) == nil
            || (found.fontName.hasPrefix("TimesNewRoman") && !fontNames(on: page).contains { $0.lowercased().contains("times") })
        guard isFallback else { return found }
        let candidates = ["HelveticaNeue", "HelveticaNeue-Light", "HelveticaNeue-Medium", "HelveticaNeue-Bold",
                          "Helvetica", "Helvetica-Bold", "ArialMT", "Arial-BoldMT", "Verdana", "Verdana-Bold",
                          "Georgia", "Georgia-Bold", "CourierNewPSMT", "CourierNewPS-BoldMT"]
        let best = candidates.compactMap { NSFont(name: $0, size: size) }.min { a, b in
            abs((text as NSString).size(withAttributes: [.font: a]).width - width)
                < abs((text as NSString).size(withAttributes: [.font: b]).width - width)
        }
        return best ?? NSFont.systemFont(ofSize: size)
    }

    /// Names of the fonts listed in the page's resources.
    private func fontNames(on page: PDFPage) -> [String] {
        var names: [String] = []
        var resources: CGPDFDictionaryRef?
        var fonts: CGPDFDictionaryRef?
        guard let dictionary = page.pageRef?.dictionary,
              CGPDFDictionaryGetDictionary(dictionary, "Resources", &resources), let resources = resources,
              CGPDFDictionaryGetDictionary(resources, "Font", &fonts), let fonts = fonts else { return ["times"] }
        CGPDFDictionaryApplyBlock(fonts, { _, object, _ in
            var font: CGPDFDictionaryRef?
            var name: UnsafePointer<CChar>?
            if CGPDFObjectGetValue(object, .dictionary, &font), let font = font,
               CGPDFDictionaryGetName(font, "BaseFont", &name), let name = name {
                names.append(String(cString: name))
            }
            return true
        }, nil)
        return names.isEmpty ? ["times"] : names
    }

    /// Samples the page colour just left of `box` so the cover blends in.
    private func backgroundColor(of page: PDFPage, beside box: CGRect) -> NSColor {
        guard page.rotation == 0,
              let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return .white }
        let media = page.bounds(for: .mediaBox)
        let sample = CGPoint(x: max(media.minX + 0.5, box.minX - 3), y: box.midY)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        context.translateBy(x: -(sample.x - media.minX), y: -(sample.y - media.minY))
        page.draw(with: .mediaBox, to: context)
        guard let data = context.data else { return .white }
        let pixel = data.bindMemory(to: UInt8.self, capacity: 4)
        return NSColor(srgbRed: CGFloat(pixel[0]) / 255, green: CGFloat(pixel[1]) / 255, blue: CGFloat(pixel[2]) / 255, alpha: 1)
    }

    // MARK: Notes

    private func editNote(_ a: PDFAnnotation) {
        guard let page = a.page else { return }
        notePopover?.close()

        let scroll = NSTextView.scrollableTextView()
        scroll.frame = NSRect(x: 0, y: 0, width: 260, height: 150)
        scroll.borderType = .noBorder
        guard let textView = scroll.documentView as? NSTextView else { return }
        textView.isRichText = false
        textView.font = NSFont.systemFont(ofSize: 13)
        textView.textContainerInset = NSSize(width: 6, height: 8)
        textView.string = a.contents ?? ""

        let controller = NSViewController()
        controller.view = scroll
        let popover = NSPopover()
        popover.contentViewController = controller
        popover.contentSize = scroll.frame.size
        popover.behavior = .transient
        popover.delegate = self
        notePopover = popover
        noteTextView = textView
        noteAnnotation = a
        popover.show(relativeTo: convert(a.bounds, from: page), of: self, preferredEdge: .maxX)
        popover.contentViewController?.view.window?.makeFirstResponder(textView)
    }

    func popoverDidClose(_ notification: Notification) {
        guard let a = noteAnnotation, let text = noteTextView?.string else { return }
        notePopover = nil
        noteTextView = nil
        noteAnnotation = nil
        let old = a.contents ?? ""
        guard text != old, a.page != nil else { return }
        perform("Edit Note", annotation: a, { a.contents = text }, undo: { a.contents = old })
    }
}
