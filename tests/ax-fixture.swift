import AppKit
import Foundation

// Minimal self-contained AppKit window fixture for testing mac-ax-ctl
// without depending on any external app or scratch workspace.

final class FixtureDelegate: NSObject, NSApplicationDelegate, NSTableViewDataSource, NSTableViewDelegate {
    var tableRows = 600
    var tableView: NSTableView?
    var tableWindow: NSWindow?
    let journalPath: String
    var window: NSWindow!
    var overlayWindow: NSWindow?
    var twinWindow: NSWindow?
    var subjectField: NSTextField!
    var amountField: NSTextField!
    var extraField: NSTextField!
    var outputField: NSTextField!
    var eventCount = 0

    init(journalPath: String) {
        self.journalPath = journalPath
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let rect = NSRect(x: 120, y: 120, width: 420, height: 260)
        window = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "AX Test Fixture"

        let view = NSView(frame: rect)
        window.contentView = view

        subjectField = makeField(id: "subject", y: 205, placeholder: "Subject")
        amountField = makeField(id: "amount", y: 170, placeholder: "Amount")
        extraField = makeField(id: "extra", y: 135, placeholder: "Extra")
        outputField = makeField(id: "output", y: 20, placeholder: "Output")
        outputField.isEditable = false

        let taxBtn = makeButton(title: "Tax", id: "tax", x: 20, y: 80, action: #selector(onOther))
        let tagBtn = makeButton(title: "Tag", id: "tag", x: 110, y: 80, action: #selector(onOther))
        let quoteBtn = makeButton(title: "Quote", id: "quote", x: 200, y: 80, action: #selector(onQuote))

        for sub: NSView in [subjectField, amountField, extraField, outputField, taxBtn, tagBtn, quoteBtn] {
            view.addSubview(sub)
        }

        window.orderFront(nil)
        writeJournal(result: "")
        let cmdPath = journalPath + ".cmd"
        Timer.scheduledTimer(withTimeInterval: 0.02, repeats: true) { [weak self] _ in
            guard let self = self,
                  let raw = try? String(contentsOfFile: cmdPath, encoding: .utf8) else { return }
            let cmd = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cmd.isEmpty else { return }
            try? FileManager.default.removeItem(atPath: cmdPath)
            switch cmd {
            case "rename":
                self.window.title = "AX Test Fixture Renamed"
            case "restore-title":
                self.window.title = "AX Test Fixture"
            case "move":
                let cur = self.window.frame.origin
                self.window.setFrameOrigin(NSPoint(x: cur.x + 80, y: cur.y))
            case "widen":
                if let scr = NSScreen.main ?? NSScreen.screens.first {
                    let vf = scr.visibleFrame
                    self.window.setFrame(NSRect(x: vf.origin.x + 20, y: vf.origin.y + 40, width: max(600, vf.width * 0.8), height: min(500, vf.height * 0.6)), display: true)
                }
            case "float":
                self.window.level = .floating
                self.window.orderFrontRegardless()
            case "unfloat":
                self.window.level = .normal
            case "open-overlay":
                if self.overlayWindow == nil {
                    let ow = NSWindow(
                        contentRect: self.window.frame,
                        styleMask: [.titled, .closable],
                        backing: .buffered,
                        defer: false
                    )
                    ow.title = "AX Overlay Window"
                    ow.level = self.window.level
                    self.overlayWindow = ow
                }
                self.overlayWindow?.setFrame(self.window.frame, display: true)
                self.overlayWindow?.level = self.window.level
                self.overlayWindow?.orderFrontRegardless()
            case "close-overlay":
                self.overlayWindow?.orderOut(nil)
                self.overlayWindow = nil
            case "open-table":
                self.openTableWindow()
            case "open-twin":
                if self.twinWindow == nil {
                    let tw = NSWindow(
                        contentRect: NSRect(x: 180, y: 180, width: 320, height: 180),
                        styleMask: [.titled, .closable],
                        backing: .buffered,
                        defer: false
                    )
                    tw.title = "AX Test Fixture"
                    tw.isReleasedWhenClosed = false
                    let tv = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
                    tv.addSubview(self.makeButton(title: "TwinOnly", id: "twin-only", x: 20, y: 60, action: #selector(self.onOther)))
                    tw.contentView = tv
                    self.twinWindow = tw
                }
                self.twinWindow?.orderFrontRegardless()
            case "close-twin":
                self.twinWindow?.orderOut(nil)
                self.twinWindow = nil
            case "shrink-table":
                self.tableRows = 30
                self.tableView?.reloadData()
            case "hide-rows":
                self.tableView?.setAccessibilityVisibleRows([])
            case "minimize":
                self.window.miniaturize(nil)
            case "deminiaturize":
                self.window.deminiaturize(nil)
            case "activate":
                NSApp.setActivationPolicy(.regular)
                NSApp.activate(ignoringOtherApps: true)
                self.window.makeKeyAndOrderFront(nil)
            case "close":
                self.window.orderOut(nil)
            case "add-danger":
                if let cv = self.window.contentView {
                    let db = self.makeButton(title: "Go", id: "deleteAccountBtn", x: 290, y: 80, action: #selector(self.onOther))
                    cv.addSubview(db)
                }
            default:
                break
            }
            try? "done:\(cmd)".write(toFile: self.journalPath + ".ack", atomically: true, encoding: .utf8)
        }
        try? "\(ProcessInfo.processInfo.processIdentifier)".write(
            toFile: journalPath + ".pid",
            atomically: true,
            encoding: .utf8
        )
    }

    // Sidebar with a button + content pane holding only a long table of static text, like a Finder window.
    private func openTableWindow() {
        let w = NSWindow(contentRect: NSRect(x: 160, y: 160, width: 520, height: 300),
                         styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.title = "AX Table Window"
        w.isReleasedWhenClosed = false
        let split = NSSplitView(frame: NSRect(x: 0, y: 0, width: 520, height: 300))
        split.isVertical = true
        let sidebar = NSView(frame: NSRect(x: 0, y: 0, width: 140, height: 300))
        sidebar.addSubview(makeButton(title: "Sidebar", id: "sidebar-btn", x: 10, y: 20, action: #selector(onOther)))
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 370, height: 300))
        let table = NSTableView(frame: scroll.bounds)
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        col.width = 300
        table.addTableColumn(col)
        table.headerView = nil
        table.dataSource = self
        table.delegate = self
        scroll.documentView = table
        split.addArrangedSubview(sidebar)
        split.addArrangedSubview(scroll)
        w.contentView = split
        split.setPosition(140, ofDividerAt: 0)
        w.orderFrontRegardless()
        table.reloadData()
        tableView = table
        tableWindow = w
    }

    func numberOfRows(in tableView: NSTableView) -> Int { return tableRows }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let label = NSTextField(labelWithString: "Row \(row)")
        label.setAccessibilityIdentifier("row-\(row)")
        return label
    }

    private func makeField(id: String, y: CGFloat, placeholder: String) -> NSTextField {
        let f = NSTextField(frame: NSRect(x: 20, y: y, width: 380, height: 24))
        f.placeholderString = placeholder
        f.setAccessibilityIdentifier(id)
        f.setAccessibilityLabel(placeholder)
        return f
    }

    private func makeButton(title: String, id: String, x: CGFloat, y: CGFloat, action: Selector) -> NSButton {
        let b = NSButton(title: title, target: self, action: action)
        b.frame = NSRect(x: x, y: y, width: 80, height: 30)
        b.setAccessibilityIdentifier(id)
        return b
    }

    @objc func onOther() {
        eventCount += 1
        writeJournal(result: outputField.stringValue)
    }

    @objc func onQuote() {
        eventCount += 1
        let amount = Int(amountField.stringValue) ?? 0
        let extra = Int(extraField.stringValue) ?? 0
        let total = amount * extra
        let res = "\(subjectField.stringValue) quote \(total)"
        outputField.stringValue = res
        writeJournal(result: res)
    }

    private func writeJournal(result: String) {
        // The table overlaps the right side of the window. Publish exposed
        // points in real AX controls using AppKit's window coordinates.
        func point(_ field: NSTextField, inset: CGFloat) -> [CGFloat] {
            let p = field.convert(NSPoint(x: inset, y: field.bounds.midY), to: nil)
            return [p.x, window.frame.height - p.y]
        }
        let obj: [String: Any] = [
            "result": result, "events": "\(eventCount)",
            "subjectPoint": point(subjectField, inset: 8),
            "amountPoint": point(amountField, inset: 14)
        ]
        if let d = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
           let s = String(data: d, encoding: .utf8) {
            try? s.write(toFile: journalPath, atomically: true, encoding: .utf8)
        }
    }
}

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: ax-fixture <journal.json>\n", stderr)
    exit(1)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = FixtureDelegate(journalPath: CommandLine.arguments[1])
app.delegate = delegate
app.run()
