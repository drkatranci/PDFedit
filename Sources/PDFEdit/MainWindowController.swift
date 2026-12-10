import AppKit
import PDFKit

private extension NSToolbarItem.Identifier {
    static let sidebar = NSToolbarItem.Identifier("sidebar")
    static let edit = NSToolbarItem.Identifier("edit")
    static let tools = NSToolbarItem.Identifier("tools")
    static let color = NSToolbarItem.Identifier("color")
    static let font = NSToolbarItem.Identifier("font")
    static let image = NSToolbarItem.Identifier("image")
    static let zoom = NSToolbarItem.Identifier("zoom")
    static let page = NSToolbarItem.Identifier("page")
    static let search = NSToolbarItem.Identifier("search")
}

/// A stable tree built from the PDF's table of contents for NSOutlineView.
private final class OutlineNode: NSObject {
    let title: String
    let outline: PDFOutline
    let children: [OutlineNode]

    init(_ outline: PDFOutline) {
        self.outline = outline
        title = outline.label ?? ""
        children = (0..<outline.numberOfChildren).compactMap { outline.child(at: $0) }.map(OutlineNode.init)
    }
}

final class MainWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate, NSMenuItemValidation,
    NSOutlineViewDataSource, NSOutlineViewDelegate {
    let pdfView = EditorPDFView(frame: .zero)

    private let splitView = NSSplitView()
    private let sidebar = NSView()
    private let sidebarMode = NSSegmentedControl(labels: ["Pages", "Contents"], trackingMode: .selectOne, target: nil, action: nil)
    private let thumbnailView = PDFThumbnailView(frame: .zero)
    private let outlineScroll = NSScrollView()
    private let outlineView = NSOutlineView()
    private var outlineNodes: [OutlineNode] = []

    private let editButton = NSButton(title: "Edit", target: nil, action: nil)
    private let toolControl = NSSegmentedControl()

    /// The window opens as a viewer; the editing tools appear once Edit is switched on.
    private(set) var isEditMode = false
    private let colorWell = NSColorWell()
    private let fontPopUp = NSPopUpButton(frame: .zero, pullsDown: false)
    /// A menu rather than a type-in box: a menu does not take the keyboard away from the
    /// text box being typed in, so the size can change while typing.
    private let sizePopUp = NSPopUpButton(frame: .zero, pullsDown: false)
    private static let textSizes: [CGFloat] = [6, 7, 8, 9, 10, 11, 12, 13, 14, 16, 18, 20, 22, 24, 28, 32, 36, 40, 48, 56, 64, 72, 96, 144]
    private let pageField = NSTextField()
    private let pageCountLabel = NSTextField(labelWithString: "of 0")
    private let searchField = NSSearchField()

    private var searchResults: [PDFSelection] = []
    private var searchIndex = 0
    private var observers: [NSObjectProtocol] = []

    private var pdf: PDFDocument? { pdfView.document }

    // MARK: Setup

    init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 800),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.minSize = NSSize(width: 640, height: 400)
        super.init(window: window)
        window.delegate = self
        window.center()
        windowFrameAutosaveName = "PDFEditWindow"
        buildContent()
        buildToolbar()
        observe()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    private func buildContent() {
        pdfView.autoScales = true
        pdfView.displayMode = .singlePageContinuous
        pdfView.displaysPageBreaks = true
        pdfView.backgroundColor = .underPageBackgroundColor
        pdfView.onStateChange = { [weak self] in self?.updateControls() }
        pdfView.onFormEdit = { [weak self] in self?.document?.updateChangeCount(.changeDone) }

        thumbnailView.pdfView = pdfView
        thumbnailView.thumbnailSize = NSSize(width: 110, height: 150)
        thumbnailView.allowsMultipleSelection = true
        thumbnailView.backgroundColor = .clear

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("title"))
        column.isEditable = false
        outlineView.addTableColumn(column)
        outlineView.outlineTableColumn = column
        outlineView.headerView = nil
        outlineView.dataSource = self
        outlineView.delegate = self
        outlineView.backgroundColor = .clear
        outlineScroll.documentView = outlineView
        outlineScroll.hasVerticalScroller = true
        outlineScroll.drawsBackground = false
        outlineScroll.isHidden = true

        sidebarMode.selectedSegment = 0
        sidebarMode.controlSize = .small
        sidebarMode.target = self
        sidebarMode.action = #selector(sidebarModeChanged(_:))

        for view in [sidebarMode, thumbnailView, outlineScroll] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            sidebar.addSubview(view)
        }
        var constraints = [
            sidebarMode.topAnchor.constraint(equalTo: sidebar.topAnchor, constant: 8),
            sidebarMode.centerXAnchor.constraint(equalTo: sidebar.centerXAnchor),
            sidebar.widthAnchor.constraint(greaterThanOrEqualToConstant: 150),
            sidebar.widthAnchor.constraint(lessThanOrEqualToConstant: 360),
            pdfView.widthAnchor.constraint(greaterThanOrEqualToConstant: 300),
        ]
        for view in [thumbnailView, outlineScroll] as [NSView] {
            constraints += [
                view.topAnchor.constraint(equalTo: sidebarMode.bottomAnchor, constant: 8),
                view.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor),
                view.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor),
            ]
        }

        splitView.isVertical = true
        splitView.dividerStyle = .thin
        splitView.addArrangedSubview(sidebar)
        splitView.addArrangedSubview(pdfView)
        splitView.setHoldingPriority(NSLayoutConstraint.Priority(260), forSubviewAt: 0)
        splitView.autosaveName = "PDFEditSplit"
        window?.contentView = splitView
        NSLayoutConstraint.activate(constraints)
        splitView.setPosition(180, ofDividerAt: 0)
    }

    private func observe() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .PDFViewPageChanged, object: pdfView, queue: .main) { [weak self] _ in
            self?.updateControls()
        })
        // Typing into a PDF form field does not go through our undo manager.
        observers.append(center.addObserver(forName: NSText.didChangeNotification, object: nil, queue: .main) { [weak self] note in
            guard let self = self, let text = note.object as? NSTextView,
                  text.isDescendant(of: self.pdfView), text.superview !== self.pdfView else { return }
            self.document?.updateChangeCount(.changeDone)
        })
    }

    /// Called when the document is first shown and again after File > Revert.
    func documentDidLoad() {
        guard let document = document as? Document else { return }
        pdfView.document = document.pdf
        pdfView.documentWasSet()
        thumbnailView.pdfView = pdfView
        clearSearch()
        // Start at the top of the first page once the view has its final size.
        DispatchQueue.main.async { [weak self] in
            guard let self = self, let first = self.pdf?.page(at: 0) else { return }
            let box = first.bounds(for: .cropBox)
            self.pdfView.go(to: PDFDestination(page: first, at: CGPoint(x: box.minX, y: box.maxY)))
        }

        // A brand-new blank document is only useful for editing.
        setEditMode(document.fileURL == nil)

        outlineNodes = document.pdf.outlineRoot.map { OutlineNode($0).children } ?? []
        outlineView.reloadData()
        sidebarMode.setEnabled(!outlineNodes.isEmpty, forSegment: 1)
        if outlineNodes.isEmpty { showSidebarMode(0) }
        updateControls()
    }

    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? {
        document?.undoManager
    }

    // MARK: Toolbar

    private func buildToolbar() {
        let toolbar = NSToolbar(identifier: "PDFEditToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        window?.toolbar = toolbar
        if #available(macOS 11.0, *) {
            window?.toolbarStyle = .unified
        }
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.sidebar, .edit, .flexibleSpace, .zoom, .page, .search]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.sidebar, .edit, .tools, .image, .color, .font, .flexibleSpace, .zoom, .page, .search]
    }

    // MARK: Edit mode

    func setEditMode(_ on: Bool) {
        isEditMode = on
        pdfView.isEditingEnabled = on
        editButton.title = on ? "Done" : "Edit"
        editButton.state = on ? .on : .off
        editButton.toolTip = on ? "Hide the editing tools" : "Show the editing tools"

        // The tools and colour well sit right after the Edit button, only while editing.
        guard let toolbar = window?.toolbar else { return }
        let shown = toolbar.items.contains { $0.itemIdentifier == .tools }
        if on, !shown, let index = toolbar.items.firstIndex(where: { $0.itemIdentifier == .edit }) {
            toolbar.insertItem(withItemIdentifier: .tools, at: index + 1)
            toolbar.insertItem(withItemIdentifier: .image, at: index + 2)
            toolbar.insertItem(withItemIdentifier: .color, at: index + 3)
            toolbar.insertItem(withItemIdentifier: .font, at: index + 4)
        } else if !on, shown {
            for identifier in [NSToolbarItem.Identifier.font, .color, .image, .tools] {
                if let index = toolbar.items.firstIndex(where: { $0.itemIdentifier == identifier }) {
                    toolbar.removeItem(at: index)
                }
            }
        }
        updateControls()
    }

    @objc func toggleEditMode(_ sender: Any?) {
        setEditMode(!isEditMode)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: identifier)
        switch identifier {
        case .sidebar:
            item.label = "Sidebar"
            item.toolTip = "Show or hide the sidebar"
            let button: NSButton
            if let image = symbolImage("sidebar.left", "Sidebar") {
                button = NSButton(image: image, target: self, action: #selector(toggleSidebar(_:)))
            } else {
                button = NSButton(title: "Sidebar", target: self, action: #selector(toggleSidebar(_:)))
            }
            button.bezelStyle = .texturedRounded
            item.view = button

        case .edit:
            item.label = "Edit"
            editButton.setButtonType(.pushOnPushOff)
            editButton.bezelStyle = .texturedRounded
            editButton.target = self
            editButton.action = #selector(toggleEditMode(_:))
            editButton.toolTip = "Show the editing tools"
            item.view = editButton

        case .tools:
            item.label = "Tools"
            toolControl.segmentCount = Tool.allCases.count
            toolControl.trackingMode = .selectOne
            toolControl.segmentStyle = .texturedRounded
            for tool in Tool.allCases {
                if let image = symbolImage(tool.symbol, tool.title) {
                    toolControl.setImage(image, forSegment: tool.rawValue)
                    toolControl.setWidth(32, forSegment: tool.rawValue)
                } else {
                    toolControl.setLabel(tool.shortTitle, forSegment: tool.rawValue)
                }
                toolControl.setToolTip(tool.title, forSegment: tool.rawValue)
            }
            toolControl.selectedSegment = pdfView.tool.rawValue
            toolControl.target = self
            toolControl.action = #selector(toolControlChanged(_:))
            item.view = toolControl

        case .color:
            item.label = "Colour"
            item.toolTip = "Colour for new and selected annotations"
            colorWell.color = pdfView.activeColor
            colorWell.target = self
            colorWell.action = #selector(colorChanged(_:))
            if colorWell.translatesAutoresizingMaskIntoConstraints {
                colorWell.translatesAutoresizingMaskIntoConstraints = false
                colorWell.widthAnchor.constraint(equalToConstant: 38).isActive = true
                colorWell.heightAnchor.constraint(equalToConstant: 24).isActive = true
            }
            item.view = colorWell

        case .image:
            item.label = "Image"
            item.toolTip = "Choose a JPEG or PNG file and place it on the page"
            let button: NSButton
            if let picture = symbolImage("photo", "Insert Image") {
                button = NSButton(image: picture, target: self, action: #selector(insertImageFromFile(_:)))
            } else {
                button = NSButton(title: "Image", target: self, action: #selector(insertImageFromFile(_:)))
            }
            button.bezelStyle = .texturedRounded
            button.toolTip = item.toolTip
            item.view = button

        case .font:
            item.label = "Font"
            if fontPopUp.numberOfItems == 0 {
                let installed = NSFontManager.shared.availableFontFamilies.filter { !$0.hasPrefix(".") }
                let common = ["Helvetica", "Helvetica Neue", "Arial", "Times New Roman", "Georgia", "Palatino",
                              "Verdana", "Trebuchet MS", "Courier New", "Menlo"].filter(installed.contains)
                fontPopUp.addItems(withTitles: common)
                fontPopUp.menu?.addItem(.separator())
                fontPopUp.addItems(withTitles: installed.filter { !common.contains($0) })
                fontPopUp.bezelStyle = .texturedRounded
                fontPopUp.toolTip = "Font for new and selected text"
                fontPopUp.target = self
                fontPopUp.action = #selector(fontChanged(_:))
                fontPopUp.translatesAutoresizingMaskIntoConstraints = false
                fontPopUp.widthAnchor.constraint(equalToConstant: 140).isActive = true

                sizePopUp.bezelStyle = .texturedRounded
                sizePopUp.toolTip = "Text size in points"
                sizePopUp.target = self
                sizePopUp.action = #selector(fontSizeChanged(_:))
                sizePopUp.translatesAutoresizingMaskIntoConstraints = false
                sizePopUp.widthAnchor.constraint(equalToConstant: 64).isActive = true
            }
            let stack = NSStackView(views: [fontPopUp, sizePopUp])
            stack.spacing = 6
            item.view = stack

        case .zoom:
            item.label = "Zoom"
            let zoom = NSSegmentedControl()
            zoom.segmentCount = 2
            zoom.trackingMode = .momentary
            zoom.segmentStyle = .texturedRounded
            for (index, entry) in [("minus.magnifyingglass", "Zoom Out", "−"), ("plus.magnifyingglass", "Zoom In", "+")].enumerated() {
                if let image = symbolImage(entry.0, entry.1) {
                    zoom.setImage(image, forSegment: index)
                } else {
                    zoom.setLabel(entry.2, forSegment: index)
                }
                zoom.setWidth(32, forSegment: index)
                zoom.setToolTip(entry.1, forSegment: index)
            }
            zoom.target = self
            zoom.action = #selector(zoomControlClicked(_:))
            item.view = zoom

        case .page:
            item.label = "Page"
            pageField.alignment = .right
            pageField.target = self
            pageField.action = #selector(pageFieldChanged(_:))
            pageField.translatesAutoresizingMaskIntoConstraints = false
            pageField.widthAnchor.constraint(equalToConstant: 46).isActive = true
            pageCountLabel.textColor = .secondaryLabelColor
            let stack = NSStackView(views: [pageField, pageCountLabel])
            stack.spacing = 5
            item.view = stack

        case .search:
            item.label = "Search"
            searchField.placeholderString = "Search"
            searchField.sendsWholeSearchString = true
            searchField.target = self
            searchField.action = #selector(searchFieldChanged(_:))
            searchField.translatesAutoresizingMaskIntoConstraints = false
            let width = searchField.widthAnchor.constraint(equalToConstant: 190)
            width.priority = .defaultHigh
            width.isActive = true
            item.view = searchField

        default:
            return nil
        }
        return item
    }

    private func updateControls() {
        toolControl.selectedSegment = pdfView.tool.rawValue
        if !colorWell.isActive { colorWell.color = pdfView.activeColor }
        if fontPopUp.numberOfItems > 0 {
            let family = pdfView.activeFontFamily
            if fontPopUp.item(withTitle: family) == nil { fontPopUp.addItem(withTitle: family) }
            fontPopUp.selectItem(withTitle: family)
            // Standard sizes plus the current one, so an unusual size (e.g. 13.5) is still shown.
            let current = pdfView.activeFontSize
            let sizes = (Self.textSizes + [current]).sorted()
            sizePopUp.removeAllItems()
            var previous: CGFloat = -1
            for size in sizes where abs(size - previous) > 0.01 {
                previous = size
                sizePopUp.addItem(withTitle: size == size.rounded() ? "\(Int(size))" : String(format: "%.1f", size))
                sizePopUp.lastItem?.representedObject = size
                if abs(size - current) < 0.01 { sizePopUp.select(sizePopUp.lastItem) }
            }
        }
        let count = pdf?.pageCount ?? 0
        let current = pdfView.currentPage.flatMap { pdf?.index(for: $0) } ?? 0
        pageField.stringValue = count > 0 ? "\(current + 1)" : ""
        pageCountLabel.stringValue = "of \(count)"
    }

    // MARK: Tools

    @objc private func toolControlChanged(_ sender: NSSegmentedControl) {
        pdfView.tool = Tool(rawValue: sender.selectedSegment) ?? .select
    }

    @objc func selectTool(_ sender: NSMenuItem) {
        guard isEditMode else { return }
        pdfView.tool = Tool(rawValue: sender.tag) ?? .select
    }

    @objc private func colorChanged(_ sender: NSColorWell) {
        pdfView.applyColor(sender.color)
    }

    @objc private func fontChanged(_ sender: NSPopUpButton) {
        guard let family = sender.titleOfSelectedItem else { return }
        pdfView.applyFont(family: family, size: nil)
    }

    @objc private func fontSizeChanged(_ sender: NSPopUpButton) {
        guard let size = sender.selectedItem?.representedObject as? CGFloat else { return }
        pdfView.applyFont(family: nil, size: size)
    }

    /// Browse for a picture and place it on the page being viewed.
    @objc func insertImageFromFile(_ sender: Any?) {
        guard isEditMode, let window = window else { return }
        let panel = NSOpenPanel()
        panel.allowedFileTypes = ["jpg", "jpeg", "png", "tiff", "tif", "heic", "gif", "bmp"]
        panel.allowsMultipleSelection = false
        panel.message = "Choose an image to place on the page."
        panel.prompt = "Insert"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url, let self = self else { return }
            if let image = NSImage(contentsOf: url), self.pdfView.insertImage(image) { return }
            let alert = NSAlert()
            alert.messageText = "The image could not be inserted."
            alert.informativeText = url.lastPathComponent
            alert.beginSheetModal(for: window, completionHandler: nil)
        }
    }

    @objc func highlightSelection(_ sender: Any?) { pdfView.markUpSelection(.highlight) }
    @objc func underlineSelection(_ sender: Any?) { pdfView.markUpSelection(.underline) }
    @objc func strikeSelection(_ sender: Any?) { pdfView.markUpSelection(.strikeOut) }
    @objc func thickerLine(_ sender: Any?) { pdfView.adjustLineWidth(by: 1) }
    @objc func thinnerLine(_ sender: Any?) { pdfView.adjustLineWidth(by: -1) }
    @objc func biggerText(_ sender: Any?) { pdfView.adjustFontSize(by: 1) }
    @objc func smallerText(_ sender: Any?) { pdfView.adjustFontSize(by: -1) }

    // MARK: View

    @objc func toggleSidebar(_ sender: Any?) {
        sidebar.isHidden.toggle()
        splitView.adjustSubviews()
    }

    @objc private func sidebarModeChanged(_ sender: NSSegmentedControl) {
        showSidebarMode(sender.selectedSegment)
    }

    private func showSidebarMode(_ mode: Int) {
        sidebarMode.selectedSegment = mode
        thumbnailView.isHidden = mode != 0
        outlineScroll.isHidden = mode != 1
    }

    @objc private func zoomControlClicked(_ sender: NSSegmentedControl) {
        if sender.selectedSegment == 0 { pdfView.zoomOut(nil) } else { pdfView.zoomIn(nil) }
    }

    @objc func zoomIn(_ sender: Any?) { pdfView.zoomIn(sender) }
    @objc func zoomOut(_ sender: Any?) { pdfView.zoomOut(sender) }
    @objc func zoomToFit(_ sender: Any?) { pdfView.autoScales = true }

    @objc func actualSize(_ sender: Any?) {
        pdfView.autoScales = false
        pdfView.scaleFactor = 1
    }

    @objc func setDisplayMode(_ sender: NSMenuItem) {
        guard let mode = PDFDisplayMode(rawValue: sender.tag) else { return }
        pdfView.displayMode = mode
    }

    // MARK: Navigation

    @objc func nextPage(_ sender: Any?) { pdfView.goToNextPage(sender) }
    @objc func previousPage(_ sender: Any?) { pdfView.goToPreviousPage(sender) }
    @objc func firstPage(_ sender: Any?) { pdfView.goToFirstPage(sender) }
    @objc func lastPage(_ sender: Any?) { pdfView.goToLastPage(sender) }
    @objc func goBack(_ sender: Any?) { pdfView.goBack(sender) }
    @objc func goForward(_ sender: Any?) { pdfView.goForward(sender) }

    @objc func goToPage(_ sender: Any?) {
        window?.makeFirstResponder(pageField)
    }

    @objc private func pageFieldChanged(_ sender: NSTextField) {
        if let pdf = pdf, let page = pdf.page(at: min(max(sender.integerValue, 1), pdf.pageCount) - 1) {
            pdfView.go(to: page)
        }
        updateControls()
        window?.makeFirstResponder(pdfView)
    }

    // MARK: Search

    @objc func focusSearch(_ sender: Any?) {
        window?.makeFirstResponder(searchField)
    }

    @objc private func searchFieldChanged(_ sender: NSSearchField) {
        let query = sender.stringValue.trimmingCharacters(in: .whitespaces)
        clearSearch()
        guard !query.isEmpty, let pdf = pdf else { return }
        searchResults = pdf.findString(query, withOptions: [.caseInsensitive])
        searchResults.forEach { $0.color = NSColor.systemYellow.withAlphaComponent(0.6) }
        pdfView.highlightedSelections = searchResults
        if searchResults.isEmpty {
            NSSound.beep()
            setSubtitle("No matches")
        } else {
            showSearchResult(0)
        }
    }

    private func clearSearch() {
        searchResults = []
        searchIndex = 0
        pdfView.highlightedSelections = nil
        setSubtitle("")
    }

    private func showSearchResult(_ index: Int) {
        guard !searchResults.isEmpty else { return }
        searchIndex = (index + searchResults.count) % searchResults.count
        let result = searchResults[searchIndex]
        pdfView.setCurrentSelection(result, animate: true)
        pdfView.go(to: result)
        setSubtitle("Match \(searchIndex + 1) of \(searchResults.count)")
    }

    private func setSubtitle(_ text: String) {
        if #available(macOS 11.0, *) {
            window?.subtitle = text
        }
    }

    @objc func findNext(_ sender: Any?) { showSearchResult(searchIndex + 1) }
    @objc func findPrevious(_ sender: Any?) { showSearchResult(searchIndex - 1) }

    // MARK: Pages

    /// Pages selected in the sidebar, or the page being viewed.
    private var targetPages: [PDFPage] {
        guard let current = pdfView.currentPage else { return [] }
        // Only trust a sidebar selection that includes the page on screen, so a stale
        // selection can never redirect a command to pages the user is not looking at.
        if !sidebar.isHidden, !thumbnailView.isHidden, let selected = thumbnailView.selectedPages,
           selected.count > 1, selected.contains(current) {
            return selected
        }
        return [current]
    }

    private func perform(_ name: String, _ action: @escaping () -> Void, undo: @escaping () -> Void) {
        guard isEditMode || document?.undoManager?.isUndoing == true || document?.undoManager?.isRedoing == true else {
            NSSound.beep()
            return
        }
        pdfView.commitTextEditing()
        action()
        pagesChanged()
        document?.undoManager?.registerUndo(withTarget: self) { controller in
            controller.perform(name, undo, undo: action)
        }
        document?.undoManager?.setActionName(name)
    }

    private func pagesChanged() {
        if pdfView.selectedAnnotation?.page?.document == nil { pdfView.selectedAnnotation = nil }
        pdfView.layoutDocumentView()
        thumbnailView.pdfView = nil
        thumbnailView.pdfView = pdfView
        clearSearch()
        // Start at the top of the first page once the view has its final size.
        DispatchQueue.main.async { [weak self] in
            guard let self = self, let first = self.pdf?.page(at: 0) else { return }
            let box = first.bounds(for: .cropBox)
            self.pdfView.go(to: PDFDestination(page: first, at: CGPoint(x: box.minX, y: box.maxY)))
        }
        updateControls()
    }

    private func rotate(by degrees: Int) {
        let pages = targetPages
        guard !pages.isEmpty else { return }
        let turn: (Int) -> Void = { amount in
            pages.forEach { $0.rotation = (($0.rotation + amount) % 360 + 360) % 360 }
        }
        perform(degrees > 0 ? "Rotate Right" : "Rotate Left", { turn(degrees) }, undo: { turn(-degrees) })
    }

    @objc func rotateLeft(_ sender: Any?) { rotate(by: -90) }
    @objc func rotateRight(_ sender: Any?) { rotate(by: 90) }

    private func insert(_ pages: [PDFPage], at index: Int, name: String) {
        guard let pdf = pdf, !pages.isEmpty else { return }
        let start = min(max(index, 0), pdf.pageCount)
        perform(name, { [weak self] in
            for (offset, page) in pages.enumerated() { pdf.insert(page, at: start + offset) }
            self?.pdfView.go(to: pages[0])
        }, undo: {
            for offset in pages.indices.reversed() { pdf.removePage(at: start + offset) }
        })
    }

    private var insertionIndex: Int {
        guard let pdf = pdf, let current = pdfView.currentPage else { return 0 }
        return pdf.index(for: current) + 1
    }

    @objc func insertBlankPage(_ sender: Any?) {
        let page = PDFPage()
        if let current = pdfView.currentPage {
            page.setBounds(current.bounds(for: .mediaBox), for: .mediaBox)
            page.rotation = current.rotation
        }
        insert([page], at: insertionIndex, name: "Insert Blank Page")
    }

    @objc func insertFromFile(_ sender: Any?) {
        guard let window = window else { return }
        let panel = NSOpenPanel()
        panel.allowedFileTypes = ["pdf", "png", "jpg", "jpeg", "tiff", "tif", "heic", "gif", "bmp"]
        panel.allowsMultipleSelection = true
        panel.message = "Choose PDF files or images to insert after the current page."
        panel.prompt = "Insert"
        let index = insertionIndex
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK else { return }
            var pages: [PDFPage] = []
            var failed: [String] = []
            for url in panel.urls {
                if url.pathExtension.lowercased() == "pdf" {
                    guard let source = PDFDocument(url: url), !source.isLocked else {
                        failed.append(url.lastPathComponent)
                        continue
                    }
                    for i in 0..<source.pageCount {
                        if let copy = source.page(at: i)?.copy() as? PDFPage { pages.append(copy) }
                    }
                } else if let image = NSImage(contentsOf: url), let page = PDFPage(image: image) {
                    pages.append(page)
                } else {
                    failed.append(url.lastPathComponent)
                }
            }
            self?.insert(pages, at: index, name: pages.count == 1 ? "Insert Page" : "Insert Pages")
            if !failed.isEmpty {
                let alert = NSAlert()
                alert.messageText = "Some files could not be inserted."
                alert.informativeText = failed.joined(separator: "\n")
                alert.beginSheetModal(for: window, completionHandler: nil)
            }
        }
    }

    @objc func deletePages(_ sender: Any?) {
        guard let pdf = pdf else { return }
        let entries = targetPages.map { (index: pdf.index(for: $0), page: $0) }.sorted { $0.index < $1.index }
        guard !entries.isEmpty, entries.count < pdf.pageCount else {
            NSSound.beep() // a PDF needs at least one page
            return
        }
        perform(entries.count == 1 ? "Delete Page" : "Delete Pages", {
            for entry in entries.reversed() { pdf.removePage(at: entry.index) }
        }, undo: {
            for entry in entries { pdf.insert(entry.page, at: entry.index) }
        })
    }

    private func moveCurrentPage(by offset: Int) {
        guard let pdf = pdf, let page = pdfView.currentPage else { return }
        let from = pdf.index(for: page)
        let to = from + offset
        guard to >= 0, to < pdf.pageCount else {
            NSSound.beep()
            return
        }
        let swap = { [weak self] in
            pdf.exchangePage(at: from, withPageAt: to)
            self?.pdfView.go(to: page)
            return
        }
        perform(offset < 0 ? "Move Page Up" : "Move Page Down", swap, undo: swap)
    }

    @objc func movePageUp(_ sender: Any?) { moveCurrentPage(by: -1) }
    @objc func movePageDown(_ sender: Any?) { moveCurrentPage(by: 1) }

    @objc func extractPages(_ sender: Any?) {
        guard let window = window, let pdf = pdf else { return }
        pdfView.commitTextEditing()
        let pages = targetPages.sorted { pdf.index(for: $0) < pdf.index(for: $1) }
        guard !pages.isEmpty else { return }
        let panel = NSSavePanel()
        panel.allowedFileTypes = ["pdf"]
        let base = (document?.displayName as NSString?)?.deletingPathExtension ?? "Document"
        panel.nameFieldStringValue = pages.count == 1 ? "\(base) – page \(pdf.index(for: pages[0]) + 1).pdf" : "\(base) – extract.pdf"
        panel.message = pages.count == 1 ? "Save the current page as a new PDF." : "Save the \(pages.count) selected pages as a new PDF."
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            let output = PDFDocument()
            for page in pages {
                if let copy = page.copy() as? PDFPage { output.insert(copy, at: output.pageCount) }
            }
            if !output.write(to: url) {
                let alert = NSAlert()
                alert.messageText = "The pages could not be saved."
                alert.beginSheetModal(for: window, completionHandler: nil)
            }
        }
    }

    // MARK: Menu validation

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(toggleEditMode(_:)):
            item.title = isEditMode ? "Stop Editing" : "Edit PDF"
        case #selector(selectTool(_:)):
            item.state = isEditMode && item.tag == pdfView.tool.rawValue ? .on : .off
            return isEditMode
        case #selector(thickerLine(_:)), #selector(thinnerLine(_:)), #selector(biggerText(_:)), #selector(smallerText(_:)),
             #selector(insertImageFromFile(_:)),
             #selector(rotateLeft(_:)), #selector(rotateRight(_:)), #selector(insertBlankPage(_:)),
             #selector(insertFromFile(_:)), #selector(movePageUp(_:)), #selector(movePageDown(_:)):
            return isEditMode
        case #selector(setDisplayMode(_:)):
            item.state = item.tag == pdfView.displayMode.rawValue ? .on : .off
        case #selector(toggleSidebar(_:)):
            item.title = sidebar.isHidden ? "Show Sidebar" : "Hide Sidebar"
        case #selector(highlightSelection(_:)), #selector(underlineSelection(_:)), #selector(strikeSelection(_:)):
            return isEditMode && !(pdfView.currentSelection?.string ?? "").isEmpty
        case #selector(findNext(_:)), #selector(findPrevious(_:)):
            return !searchResults.isEmpty
        case #selector(nextPage(_:)):
            return pdfView.canGoToNextPage
        case #selector(previousPage(_:)):
            return pdfView.canGoToPreviousPage
        case #selector(goBack(_:)):
            return pdfView.canGoBack
        case #selector(goForward(_:)):
            return pdfView.canGoForward
        case #selector(deletePages(_:)):
            return isEditMode && (pdf?.pageCount ?? 0) > 1
        default:
            break
        }
        return true
    }

    // MARK: Outline

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        (item as? OutlineNode)?.children.count ?? outlineNodes.count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        (item as? OutlineNode)?.children[index] ?? outlineNodes[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        !((item as? OutlineNode)?.children.isEmpty ?? true)
    }

    func outlineView(_ outlineView: NSOutlineView, objectValueFor tableColumn: NSTableColumn?, byItem item: Any?) -> Any? {
        (item as? OutlineNode)?.title
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard let node = outlineView.item(atRow: outlineView.selectedRow) as? OutlineNode else { return }
        if let destination = node.outline.destination {
            pdfView.go(to: destination)
        } else if let action = node.outline.action {
            pdfView.perform(action)
        }
    }
}
