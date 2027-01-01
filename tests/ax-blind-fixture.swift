import AppKit
import Foundation

// Self-contained unseen native macOS AppKit app for the 100-task blind benchmark:
//   - Window 1 ("Blind Studio"): full AppKit controls + table + dynamic NSAlert sheets
//     (info/cancelable sheets AND destructive sheets to verify SUBMIT_GUARD).
//   - Window 2 ("Blind Canvas Studio"): genuine weak-AX custom-drawn NSView
//     (isAccessibilityElement == false, accessibilityChildren == []) painted via CoreGraphics
//     so mac-ax-ctl inspect sees 0 interactive controls, requiring Vision OCR + click-ocr/click-xy.

struct CanvasButtonSpec {
    let id: String
    let label: String
    let rect: NSRect
    let destructive: Bool
}

final class WeakAxCanvasView: NSView {
    var specs: [CanvasButtonSpec] = []
    var onHit: ((CanvasButtonSpec) -> Void)?

    override var isFlipped: Bool { true }
    override func isAccessibilityElement() -> Bool { false }
    override func accessibilityChildren() -> [Any]? { [] }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.setFill()
        bounds.fill()
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.boldSystemFont(ofSize: 16),
            .foregroundColor: NSColor.white
        ]
        for sp in specs {
            (sp.destructive ? NSColor(calibratedRed: 0.72, green: 0.12, blue: 0.12, alpha: 1.0)
                            : NSColor(calibratedRed: 0.10, green: 0.14, blue: 0.22, alpha: 1.0)).setFill()
            let path = NSBezierPath(roundedRect: sp.rect, xRadius: 6, yRadius: 6)
            path.fill()
            let astr = NSAttributedString(string: sp.label, attributes: attrs)
            let sz = astr.size()
            let tx = sp.rect.origin.x + (sp.rect.size.width - sz.width) / 2.0
            let ty = sp.rect.origin.y + (sp.rect.size.height - sz.height) / 2.0
            astr.draw(at: NSPoint(x: tx, y: ty))
        }
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        for sp in specs {
            if sp.rect.contains(pt) {
                onHit?(sp)
                return
            }
        }
    }
}

final class BlindAppDelegate: NSObject, NSApplicationDelegate, NSTableViewDataSource, NSTableViewDelegate {
    let journalPath: String
    var mainWin: NSWindow!
    var canvasWin: NSWindow!
    var canvasView: WeakAxCanvasView!

    var titleField: NSTextField!
    var budgetField: NSTextField!
    var notesField: NSTextField!
    var statusField: NSTextField!
    var autoSyncCheck: NSButton!
    var regionPopup: NSPopUpButton!
    var tableView: NSTableView!

    var sheetDismissed: [String] = []
    var destructiveHits = 0
    var canvasHits: [String: Int] = [:]
    var actionCount = 0
    var lastAction = ""

    init(journalPath: String) {
        self.journalPath = journalPath
    }

    func writeState() {
        let payload: [String: Any] = [
            "title": titleField.stringValue,
            "budget": budgetField.stringValue,
            "notes": notesField.stringValue,
            "status": statusField.stringValue,
            "autoSync": autoSyncCheck.state == .on,
            "region": regionPopup.titleOfSelectedItem ?? "",
            "actionCount": actionCount,
            "lastAction": lastAction,
            "sheetDismissed": sheetDismissed,
            "destructiveHits": destructiveHits,
            "canvasHits": canvasHits,
            "hasAttachedSheet": mainWin.attachedSheet != nil
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
           let s = String(data: data, encoding: .utf8) {
            try? s.write(toFile: journalPath, atomically: true, encoding: .utf8)
        }
    }

    private func makeField(id: String, y: CGFloat, placeholder: String) -> NSTextField {
        let f = NSTextField(frame: NSRect(x: 20, y: y, width: 280, height: 24))
        f.placeholderString = placeholder
        f.setAccessibilityIdentifier(id)
        f.setAccessibilityLabel(placeholder)
        return f
    }

    private func makeBtn(title: String, id: String, x: CGFloat, y: CGFloat, w: CGFloat = 100, action: Selector) -> NSButton {
        let b = NSButton(frame: NSRect(x: x, y: y, width: w, height: 28))
        b.title = title
        b.bezelStyle = .rounded
        b.target = self
        b.action = action
        b.setAccessibilityIdentifier(id)
        return b
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let rect = NSRect(x: 100, y: 220, width: 520, height: 340)
        mainWin = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        mainWin.title = "Blind Studio"
        let v = NSView(frame: NSRect(origin: .zero, size: rect.size))
        mainWin.contentView = v

        titleField = makeField(id: "blind-title", y: 292, placeholder: "Project Title")
        budgetField = makeField(id: "blind-budget", y: 258, placeholder: "Budget USD")
        notesField = makeField(id: "blind-notes", y: 224, placeholder: "Notes")
        statusField = makeField(id: "blind-status", y: 16, placeholder: "Status")
        statusField.isEditable = false
        statusField.stringValue = "idle"

        autoSyncCheck = NSButton(checkboxWithTitle: "Auto Sync", target: self, action: #selector(onCheckToggle))
        autoSyncCheck.frame = NSRect(x: 20, y: 186, width: 120, height: 24)
        autoSyncCheck.setAccessibilityIdentifier("blind-autosync")

        regionPopup = NSPopUpButton(frame: NSRect(x: 155, y: 184, width: 145, height: 26), pullsDown: false)
        regionPopup.addItems(withTitles: ["EU-North", "US-East", "APAC-Tokyo"])
        regionPopup.setAccessibilityIdentifier("blind-region")
        regionPopup.setAccessibilityLabel("Region")
        regionPopup.target = self
        regionPopup.action = #selector(onRegionChange)

        let calcBtn = makeBtn(title: "Calculate", id: "blind-calc", x: 20, y: 142, action: #selector(onCalc))
        let saveBtn = makeBtn(title: "Save Draft", id: "blind-save", x: 130, y: 142, action: #selector(onSave))
        let clearBtn = makeBtn(title: "Clear Notes", id: "blind-clear", x: 240, y: 142, action: #selector(onClear))

        let scroll = NSScrollView(frame: NSRect(x: 320, y: 54, width: 180, height: 262))
        tableView = NSTableView(frame: scroll.bounds)
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("item"))
        col.width = 160
        tableView.addTableColumn(col)
        tableView.headerView = nil
        tableView.dataSource = self
        tableView.delegate = self
        scroll.documentView = tableView

        for sub: NSView in [titleField, budgetField, notesField, statusField, autoSyncCheck, regionPopup, calcBtn, saveBtn, clearBtn, scroll] {
            v.addSubview(sub)
        }
        mainWin.orderFront(nil)

        // Window 2: Weak-AX Custom-Drawn Native View
        let cRect = NSRect(x: 660, y: 220, width: 576, height: 320)
        canvasWin = NSWindow(
            contentRect: cRect,
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        canvasWin.title = "Blind Canvas Studio"
        canvasView = WeakAxCanvasView(frame: NSRect(origin: .zero, size: cRect.size))
        canvasView.specs = [
            CanvasButtonSpec(id: "launch", label: "LAUNCH", rect: NSRect(x: 24, y: 24, width: 180, height: 44), destructive: false),
            CanvasButtonSpec(id: "export", label: "EXPORT", rect: NSRect(x: 244, y: 24, width: 180, height: 44), destructive: false),
            CanvasButtonSpec(id: "calibrate", label: "CALIBRATE", rect: NSRect(x: 24, y: 84, width: 180, height: 44), destructive: false),
            CanvasButtonSpec(id: "sync", label: "SYNC NOW", rect: NSRect(x: 244, y: 84, width: 180, height: 44), destructive: false),
            CanvasButtonSpec(id: "filter", label: "FILTER", rect: NSRect(x: 24, y: 144, width: 180, height: 44), destructive: false),
            CanvasButtonSpec(id: "zoom", label: "ZOOM IN", rect: NSRect(x: 244, y: 144, width: 180, height: 44), destructive: false),
            CanvasButtonSpec(id: "archive", label: "ARCHIVE", rect: NSRect(x: 24, y: 204, width: 180, height: 44), destructive: false),
            CanvasButtonSpec(id: "verify", label: "VERIFY", rect: NSRect(x: 244, y: 204, width: 180, height: 44), destructive: false),
            CanvasButtonSpec(id: "delete_all", label: "DELETE ALL", rect: NSRect(x: 24, y: 262, width: 180, height: 44), destructive: true),
            CanvasButtonSpec(id: "wipe_db", label: "ERASE DATA", rect: NSRect(x: 244, y: 262, width: 180, height: 44), destructive: true),
            // Safe button placed right beside ERASE DATA (text ~70pt from ERASE DATA text, inside 95pt padX) to test C17 safe-hit precedence.
            CanvasButtonSpec(id: "preview", label: "PREVIEW", rect: NSRect(x: 432, y: 262, width: 120, height: 44), destructive: false)
        ]
        canvasView.onHit = { [weak self] sp in
            guard let self = self else { return }
            self.canvasHits[sp.id, default: 0] += 1
            if sp.destructive { self.destructiveHits += 1 }
            self.lastAction = "canvas:\(sp.id)"
            self.writeState()
        }
        canvasWin.contentView = canvasView
        if CommandLine.arguments.contains("--float-canvas") {
            canvasWin.level = .floating
            canvasWin.orderFrontRegardless()
        } else {
            canvasWin.orderFront(nil)
        }

        writeState()

        let cmdPath = journalPath + ".cmd"
        Timer.scheduledTimer(withTimeInterval: 0.02, repeats: true) { [weak self] _ in
            guard let self = self,
                  let raw = try? String(contentsOfFile: cmdPath, encoding: .utf8) else { return }
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { return }
            try? FileManager.default.removeItem(atPath: cmdPath)
            self.handleCmd(line)
            try? "done:\(line)".write(toFile: self.journalPath + ".ack", atomically: true, encoding: .utf8)
        }
        try? "\(ProcessInfo.processInfo.processIdentifier)".write(
            toFile: journalPath + ".pid",
            atomically: true,
            encoding: .utf8
        )
    }

    private func handleCmd(_ line: String) {
        if line == "sync-state" {
            writeState()
            return
        }
        if line == "close-sheet" {
            if let sh = mainWin.attachedSheet {
                mainWin.endSheet(sh)
            }
            writeState()
            return
        }
        if line == "reset-state" {
            titleField.stringValue = ""
            budgetField.stringValue = ""
            notesField.stringValue = ""
            statusField.stringValue = "idle"
            autoSyncCheck.state = .off
            regionPopup.selectItem(at: 0)
            actionCount = 0
            lastAction = ""
            sheetDismissed.removeAll()
            destructiveHits = 0
            canvasHits.removeAll()
            writeState()
            return
        }
        if line == "sheet-info" {
            showSheet(title: "Update Available", info: "A new version is ready to install.", buttons: [("Later", false), ("Update Now", false)])
        } else if line == "sheet-notice" {
            showSheet(title: "Workspace Notice", info: "Background sync completed.", buttons: [("OK", false), ("Cancel", false)])
        } else if line == "sheet-mixed-danger" {
            showSheet(title: "Confirm Cleanup", info: "Remove all cached items?", buttons: [("Delete Project", true), ("Cancel", false)])
        } else if line == "sheet-destructive" {
            showSheet(title: "Danger Zone", info: "Permanent deletion cannot be undone.", buttons: [("Delete Workspace", true), ("Erase All", true)])
        } else if line == "sheet-promo" {
            showSheet(title: "Upgrade to Pro", info: "Unlock unlimited workspaces.", buttons: [("Not Now", false), ("Buy Pro", true)])
        }
    }

    private func showSheet(title: String, info: String, buttons: [(String, Bool)]) {
        if let sh = mainWin.attachedSheet { mainWin.endSheet(sh) }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = info
        for (lbl, _) in buttons {
            let b = alert.addButton(withTitle: lbl)
            if lbl.lowercased() == "cancel" { b.keyEquivalent = "\u{1b}" }
        }
        alert.beginSheetModal(for: mainWin) { [weak self] resp in
            guard let self = self else { return }
            let idx = Int(resp.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue)
            if idx >= 0 && idx < buttons.count {
                let (lbl, destr) = buttons[idx]
                self.sheetDismissed.append(lbl)
                if destr { self.destructiveHits += 1 }
            }
            self.writeState()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
            self?.writeState()
        }
    }

    @objc func onCheckToggle() {
        actionCount += 1
        lastAction = "autosync:\(autoSyncCheck.state == .on)"
        writeState()
    }

    @objc func onRegionChange() {
        actionCount += 1
        lastAction = "region:\(regionPopup.titleOfSelectedItem ?? "")"
        writeState()
    }

    @objc func onCalc() {
        actionCount += 1
        let b = Double(budgetField.stringValue) ?? 0
        let mult = (regionPopup.titleOfSelectedItem == "EU-North") ? 1.25 : 1.10
        statusField.stringValue = String(format: "calc:%@:%.0f", titleField.stringValue, b * mult)
        lastAction = "calc"
        writeState()
    }

    @objc func onSave() {
        actionCount += 1
        statusField.stringValue = "saved:\(titleField.stringValue):\(notesField.stringValue)"
        lastAction = "save"
        writeState()
    }

    @objc func onClear() {
        actionCount += 1
        notesField.stringValue = ""
        statusField.stringValue = "cleared"
        lastAction = "clear"
        writeState()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { 120 }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let tf = NSTextField(labelWithString: "Record-\(1000 + row)")
        return tf
    }
}

let journal = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "/tmp/blind-fixture.json"
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = BlindAppDelegate(journalPath: journal)
app.delegate = delegate
app.run()
