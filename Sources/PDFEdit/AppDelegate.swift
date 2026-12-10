import AppKit
import PDFKit

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let recentMenu = NSMenu(title: "Open Recent")

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = buildMenu()
    }

    /// Launching without a file shows the Open panel instead of a blank document.
    func applicationOpenUntitledFile(_ sender: NSApplication) -> Bool {
        NSDocumentController.shared.openDocument(nil)
        return true
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    // MARK: Menus

    private typealias WC = MainWindowController

    private func item(_ title: String, _ action: Selector?, _ key: String = "",
                      _ modifiers: NSEvent.ModifierFlags = [.command], tag: Int = 0) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        item.tag = tag
        return item
    }

    private func menu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
        let menu = NSMenu(title: title)
        items.forEach(menu.addItem)
        let holder = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        holder.submenu = menu
        return holder
    }

    private func key(_ code: Int) -> String {
        String(Character(UnicodeScalar(code)!))
    }

    private func buildMenu() -> NSMenu {
        let name = "PDFEdit"
        let sep = { NSMenuItem.separator() }
        let up = key(NSUpArrowFunctionKey), down = key(NSDownArrowFunctionKey)
        let backspace = key(NSBackspaceCharacter)

        let services = NSMenu(title: "Services")
        NSApp.servicesMenu = services
        let servicesItem = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
        servicesItem.submenu = services

        let appMenu = menu(name, [
            item("About \(name)", #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
            sep(), servicesItem, sep(),
            item("Hide \(name)", #selector(NSApplication.hide(_:)), "h"),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            item("Show All", #selector(NSApplication.unhideAllApplications(_:))),
            sep(),
            item("Quit \(name)", #selector(NSApplication.terminate(_:)), "q"),
        ])

        recentMenu.delegate = self
        let recentItem = NSMenuItem(title: "Open Recent", action: nil, keyEquivalent: "")
        recentItem.submenu = recentMenu

        let fileMenu = menu("File", [
            item("New", #selector(NSDocumentController.newDocument(_:)), "n"),
            item("Open…", #selector(NSDocumentController.openDocument(_:)), "o"),
            recentItem,
            sep(),
            item("Close", #selector(NSWindow.performClose(_:)), "w"),
            item("Save", #selector(NSDocument.save(_:)), "s"),
            item("Save As…", #selector(NSDocument.saveAs(_:)), "s", [.command, .shift]),
            item("Revert to Saved", #selector(NSDocument.revertToSaved(_:))),
            sep(),
            item("Print…", #selector(NSDocument.printDocument(_:)), "p"),
        ])

        let editMenu = menu("Edit", [
            item("Undo", Selector(("undo:")), "z"),
            item("Redo", Selector(("redo:")), "z", [.command, .shift]),
            sep(),
            item("Cut", #selector(NSText.cut(_:)), "x"),
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Delete", #selector(NSText.delete(_:)), backspace, []),
            item("Select All", #selector(NSText.selectAll(_:)), "a"),
            sep(),
            item("Find…", #selector(WC.focusSearch(_:)), "f"),
            item("Find Next", #selector(WC.findNext(_:)), "g"),
            item("Find Previous", #selector(WC.findPrevious(_:)), "g", [.command, .shift]),
        ])

        let viewMenu = menu("View", [
            item("Hide Sidebar", #selector(WC.toggleSidebar(_:)), "s", [.command, .control]),
            sep(),
            item("Single Page", #selector(WC.setDisplayMode(_:)), tag: PDFDisplayMode.singlePage.rawValue),
            item("Continuous Scroll", #selector(WC.setDisplayMode(_:)), tag: PDFDisplayMode.singlePageContinuous.rawValue),
            item("Two Pages", #selector(WC.setDisplayMode(_:)), tag: PDFDisplayMode.twoUp.rawValue),
            item("Two Pages Continuous", #selector(WC.setDisplayMode(_:)), tag: PDFDisplayMode.twoUpContinuous.rawValue),
            sep(),
            item("Zoom In", #selector(WC.zoomIn(_:)), "+"),
            item("Zoom Out", #selector(WC.zoomOut(_:)), "-"),
            item("Actual Size", #selector(WC.actualSize(_:)), "0"),
            item("Zoom to Fit", #selector(WC.zoomToFit(_:)), "9"),
            sep(),
            item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]),
        ])

        let goMenu = menu("Go", [
            item("Next Page", #selector(WC.nextPage(_:)), down, [.option]),
            item("Previous Page", #selector(WC.previousPage(_:)), up, [.option]),
            item("First Page", #selector(WC.firstPage(_:)), up, [.command, .option]),
            item("Last Page", #selector(WC.lastPage(_:)), down, [.command, .option]),
            item("Go to Page…", #selector(WC.goToPage(_:)), "g", [.command, .option]),
            sep(),
            item("Back", #selector(WC.goBack(_:)), "["),
            item("Forward", #selector(WC.goForward(_:)), "]"),
        ])

        var toolItems = [item("Edit PDF", #selector(WC.toggleEditMode(_:)), "e"), sep()]
        toolItems += Tool.allCases.map {
            item($0.title, #selector(WC.selectTool(_:)), "\(($0.rawValue + 1) % 10)", [.command, .option], tag: $0.rawValue)
        }
        toolItems += [
            sep(),
            item("Insert Image…", #selector(WC.insertImageFromFile(_:)), "i", [.command, .option]),
            sep(),
            item("Highlight Selection", #selector(WC.highlightSelection(_:)), "h", [.command, .control]),
            item("Underline Selection", #selector(WC.underlineSelection(_:)), "u", [.command, .control]),
            item("Strike Through Selection", #selector(WC.strikeSelection(_:)), "x", [.command, .control]),
            sep(),
            item("Thicker Line", #selector(WC.thickerLine(_:)), "]", [.command, .option]),
            item("Thinner Line", #selector(WC.thinnerLine(_:)), "[", [.command, .option]),
            item("Bigger Text", #selector(WC.biggerText(_:)), "+", [.command, .option]),
            item("Smaller Text", #selector(WC.smallerText(_:)), "-", [.command, .option]),
        ]
        let toolsMenu = menu("Tools", toolItems)

        let pagesMenu = menu("Pages", [
            item("Rotate Left", #selector(WC.rotateLeft(_:)), "l"),
            item("Rotate Right", #selector(WC.rotateRight(_:)), "r"),
            sep(),
            item("Insert Blank Page", #selector(WC.insertBlankPage(_:))),
            item("Insert from File…", #selector(WC.insertFromFile(_:)), "i", [.command, .shift]),
            sep(),
            item("Move Page Up", #selector(WC.movePageUp(_:)), up, [.command, .control]),
            item("Move Page Down", #selector(WC.movePageDown(_:)), down, [.command, .control]),
            sep(),
            item("Extract Pages…", #selector(WC.extractPages(_:)), "e", [.command, .shift]),
            item("Delete Pages", #selector(WC.deletePages(_:)), backspace, [.command, .shift]),
        ])

        let windowMenu = menu("Window", [
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("Zoom", #selector(NSWindow.performZoom(_:))),
            sep(),
            item("Bring All to Front", #selector(NSApplication.arrangeInFront(_:))),
        ])
        NSApp.windowsMenu = windowMenu.submenu

        let main = NSMenu()
        [appMenu, fileMenu, editMenu, viewMenu, goMenu, toolsMenu, pagesMenu, windowMenu].forEach(main.addItem)
        return main
    }

    // MARK: Open Recent

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === recentMenu else { return }
        menu.removeAllItems()
        let urls = NSDocumentController.shared.recentDocumentURLs
        for url in urls {
            let entry = NSMenuItem(title: url.lastPathComponent, action: #selector(openRecent(_:)), keyEquivalent: "")
            entry.target = self
            entry.representedObject = url
            entry.toolTip = url.path
            menu.addItem(entry)
        }
        if !urls.isEmpty { menu.addItem(.separator()) }
        menu.addItem(NSMenuItem(title: "Clear Menu", action: #selector(NSDocumentController.clearRecentDocuments(_:)), keyEquivalent: ""))
    }

    @objc private func openRecent(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { _, _, error in
            if let error = error { NSApp.presentError(error) }
        }
    }
}
