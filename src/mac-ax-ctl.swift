import AppKit
import ApplicationServices
import Darwin
import Foundation
import ImageIO
import MachO
import Vision

// mac-ax-ctld - Native Swift macOS Accessibility daemon & oneshot engine
// Uses pre-bridged CFArray AXUIElementCopyMultipleAttributeValues + O(1) role set + warm
// Unix socket daemon (background accept queue + live RunLoop.main) behind a 2 ms pure-C client.

let interactiveRoles: Set<String> = [
    "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXSlider",
    "AXTextField", "AXTextArea", "AXMenuButton", "AXTab", "AXTabGroup",
    "AXComboBox", "AXSwitch", "AXToggle", "AXDisclosureTriangle", "AXIncrementor"
]

let kMaxFrameBytes = 32 * 1024 * 1024

struct AxReturn: Error {
    let code: Int32
    let stdout: String
    let stderr: String
}

func nowMs() -> Double {
    ProcessInfo.processInfo.systemUptime * 1000.0
}

func jsonString(_ object: Any, pretty: Bool = true) -> String {
    var opts: JSONSerialization.WritingOptions = [.withoutEscapingSlashes, .sortedKeys]
    if pretty { opts.insert(.prettyPrinted) }
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: opts),
          let str = String(data: data, encoding: .utf8) else {
        return "{\"ok\":false,\"error\":\"JSON serialization failed\"}"
    }
    return str
}

func fail(_ message: String, code: Int32 = 1, errorCode: String? = nil, extra: [String: Any]? = nil) throws -> Never {
    var payload: [String: Any] = ["ok": false, "error": message]
    if let ec = errorCode { payload["errorCode"] = ec }
    if let extra = extra {
        for (k, v) in extra { payload[k] = v }
    }
    throw AxReturn(code: code, stdout: "", stderr: jsonString(payload, pretty: false) + "\n")
}

func printJSON(_ object: Any) throws -> Never {
    throw AxReturn(code: 0, stdout: jsonString(object, pretty: true) + "\n", stderr: "")
}

func stringValue(of raw: Any?) -> String {
    guard let raw = raw else { return "" }
    if let s = raw as? String { return s }
    if let n = raw as? NSNumber {
        if CFGetTypeID(n) == CFBooleanGetTypeID() {
            return n.boolValue ? "true" : "false"
        }
        return n.stringValue
    }
    return ""
}

func boolValue(of raw: Any?) -> Bool? {
    guard let n = raw as? NSNumber else { return nil }
    return n.boolValue
}

func fetchAttributesCF(_ element: AXUIElement, _ cfNames: CFArray, count: Int) -> [Any]? {
    var cfValues: CFArray?
    let err = AXUIElementCopyMultipleAttributeValues(element, cfNames, [], &cfValues)
    guard err == .success, let list = cfValues as? [Any], list.count == count else {
        return nil
    }
    return list
}

func fetchAttributes(_ element: AXUIElement, _ names: [String]) -> [Any]? {
    return fetchAttributesCF(element, names as CFArray, count: names.count)
}

func fetchSingleAttributeChecked(_ element: AXUIElement, _ name: String) -> (Any?, AXError) {
    var value: CFTypeRef?
    let err = AXUIElementCopyAttributeValue(element, name as CFString, &value)
    if err != .success { return (nil, err) }
    return (value, .success)
}

func fetchSingleAttribute(_ element: AXUIElement, _ name: String) -> Any? {
    return fetchSingleAttributeChecked(element, name).0
}

@_silgen_name("proc_name")
func c_proc_name(_ pid: Int32, _ buffer: UnsafeMutableRawPointer, _ buffersize: UInt32) -> Int32

struct ResolvedApp {
    let pid: pid_t
    let name: String
    let runningApp: NSRunningApplication?
}

func processNameForPid(_ pid: pid_t) -> String {
    var buf = [CChar](repeating: 0, count: 256)
    let n = buf.withUnsafeMutableBytes { raw -> Int32 in
        guard let base = raw.baseAddress else { return 0 }
        return c_proc_name(pid, base, UInt32(raw.count))
    }
    if n > 0 {
        let s = String(cString: buf)
        if !s.isEmpty { return s }
    }
    return "pid:\(pid)"
}

struct LiveProcEntry {
    let pid: pid_t
    let startSec: Int
    let startUsec: Int32
}

func liveUserProcs() -> [LiveProcEntry] {
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_UID, Int32(getuid())]
    var size = 0
    guard mib.withUnsafeMutableBufferPointer({ sysctl($0.baseAddress, UInt32($0.count), nil, &size, nil, 0) }) == 0,
          size > 0 else {
        return []
    }
    let count = size / MemoryLayout<kinfo_proc>.stride + 16
    var procs = [kinfo_proc](repeating: kinfo_proc(), count: count)
    size = count * MemoryLayout<kinfo_proc>.stride
    let rc = mib.withUnsafeMutableBufferPointer { mibBuf in
        procs.withUnsafeMutableBytes { raw in
            sysctl(mibBuf.baseAddress, UInt32(mibBuf.count), raw.baseAddress, &size, nil, 0)
        }
    }
    guard rc == 0, size > 0 else { return [] }
    let actual = min(count, size / MemoryLayout<kinfo_proc>.stride)
    var out: [LiveProcEntry] = []
    out.reserveCapacity(actual)
    for i in 0..<actual {
        let p = procs[i].kp_proc.p_pid
        if p > 0 {
            out.append(LiveProcEntry(
                pid: p,
                startSec: procs[i].kp_proc.p_starttime.tv_sec,
                startUsec: procs[i].kp_proc.p_starttime.tv_usec
            ))
        }
    }
    return out
}

// Cache processes that are confirmed non-AppKit (NSRunningApplication(pid) == nil)
// keyed by (pid, startSec, startUsec) so we never pay 330+ LaunchServices IPCs per call.
// Only caches processes started >2s ago so newly launching GUI apps are never mis-cached.
final class RunningAppCache: @unchecked Sendable {
    private let lock = NSLock()
    private var nonAppIdentities: [pid_t: (ident: ProcessIdentity, cachedAt: Double)] = [:]
    private var extraApps: [pid_t: (ident: ProcessIdentity, app: NSRunningApplication)] = [:]
    private let negativeTtlSec: Double = 10.0

    func liveApplications(bypassNegativeCache: Bool = false) -> [NSRunningApplication] {
        let procs = liveUserProcs()
        var procMap: [pid_t: ProcessIdentity] = [:]
        procMap.reserveCapacity(procs.count)
        for e in procs {
            procMap[e.pid] = ProcessIdentity(pid: e.pid, startSec: e.startSec, startUsec: e.startUsec)
        }
        var seen = Set<pid_t>()
        seen.reserveCapacity(64)
        var out: [NSRunningApplication] = []
        out.reserveCapacity(64)

        for app in NSWorkspace.shared.runningApplications {
            let pid = app.processIdentifier
            if pid <= 0 { continue }
            if !procMap.isEmpty && procMap[pid] == nil { continue }
            if seen.insert(pid).inserted { out.append(app) }
        }

        let nowEpoch = Int(Date().timeIntervalSince1970)
        let nowUp = ProcessInfo.processInfo.systemUptime
        var needProbe: [LiveProcEntry] = []

        lock.lock()
        // Prune exited or expired entries from caches
        if !nonAppIdentities.isEmpty {
            nonAppIdentities = nonAppIdentities.filter {
                procMap[$0.key] == $0.value.ident && (nowUp - $0.value.cachedAt) < negativeTtlSec
            }
        }
        if !extraApps.isEmpty {
            extraApps = extraApps.filter { procMap[$0.key] == $0.value.ident }
        }
        for e in procs where !seen.contains(e.pid) {
            let ident = ProcessIdentity(pid: e.pid, startSec: e.startSec, startUsec: e.startUsec)
            if let cached = extraApps[e.pid], cached.ident == ident {
                if seen.insert(e.pid).inserted { out.append(cached.app) }
                continue
            }
            if !bypassNegativeCache, let nonApp = nonAppIdentities[e.pid], nonApp.ident == ident {
                continue
            }
            needProbe.append(e)
        }
        lock.unlock()

        if !needProbe.isEmpty {
            var newNonApps: [(pid_t, ProcessIdentity)] = []
            var newExtras: [(pid_t, ProcessIdentity, NSRunningApplication)] = []
            for e in needProbe {
                let ident = ProcessIdentity(pid: e.pid, startSec: e.startSec, startUsec: e.startUsec)
                if let app = NSRunningApplication(processIdentifier: e.pid) {
                    if seen.insert(e.pid).inserted { out.append(app) }
                    newExtras.append((e.pid, ident, app))
                } else if nowEpoch - e.startSec >= 2 {
                    newNonApps.append((e.pid, ident))
                }
            }
            if !newNonApps.isEmpty || !newExtras.isEmpty {
                lock.lock()
                for (p, id) in newNonApps { nonAppIdentities[p] = (id, nowUp) }
                for (p, id, a) in newExtras { extraApps[p] = (id, a); nonAppIdentities.removeValue(forKey: p) }
                lock.unlock()
            }
        }
        return out
    }
}

let gAppCache = RunningAppCache()

// NSWorkspace.shared.runningApplications stays stale in a RunLoop-only background daemon
// without NSApplication; merge it with live kernel UID processes via cached NSRunningApplication(pid).
func liveRunningApplications(bypassNegativeCache: Bool = false) -> [NSRunningApplication] {
    return gAppCache.liveApplications(bypassNegativeCache: bypassNegativeCache)
}

func matchAppInList(_ spec: String, _ list: [NSRunningApplication], verifyAlive: Bool) -> ResolvedApp? {
    func alive(_ app: NSRunningApplication) -> Bool {
        if !verifyAlive { return true }
        let p = app.processIdentifier
        return p > 0 && (kill(p, 0) == 0 || errno == EPERM)
    }
    if let match = list.first(where: { $0.activationPolicy == .regular && $0.localizedName == spec && alive($0) }) {
        return ResolvedApp(pid: match.processIdentifier, name: match.localizedName ?? spec, runningApp: match)
    }
    if let match = list.first(where: { $0.localizedName == spec && alive($0) }) {
        return ResolvedApp(pid: match.processIdentifier, name: match.localizedName ?? spec, runningApp: match)
    }
    let lower = spec.lowercased()
    if let match = list.first(where: { $0.activationPolicy == .regular && $0.localizedName?.lowercased() == lower && alive($0) }) {
        return ResolvedApp(pid: match.processIdentifier, name: match.localizedName ?? spec, runningApp: match)
    }
    if let match = list.first(where: { $0.localizedName?.lowercased() == lower && alive($0) }) {
        return ResolvedApp(pid: match.processIdentifier, name: match.localizedName ?? spec, runningApp: match)
    }
    if let match = list.first(where: { $0.bundleIdentifier?.lowercased() == lower && alive($0) }) {
        return ResolvedApp(pid: match.processIdentifier, name: match.localizedName ?? spec, runningApp: match)
    }
    return nil
}

func resolveApp(_ spec: String) throws -> ResolvedApp {
    let pidVal: Int32?
    if spec.hasPrefix("pid:"), let pid = Int32(spec.dropFirst(4)), pid > 0 {
        pidVal = pid
    } else if let pid = Int32(spec), pid > 0 {
        pidVal = pid
    } else {
        pidVal = nil
    }
    if let pid = pidVal {
        if let app = NSRunningApplication(processIdentifier: pid) {
            return ResolvedApp(pid: pid, name: app.localizedName ?? processNameForPid(pid), runningApp: app)
        }
        // Fallback when LaunchServices has not yet pushed a newly-launched .accessory or non-AppKit process
        if kill(pid, 0) == 0 || errno == EPERM {
            return ResolvedApp(pid: pid, name: processNameForPid(pid), runningApp: nil)
        }
        try fail("Process not running for pid: \(pid)", code: 2)
    }
    // O(1) fast path: check NSWorkspace's already-loaded .regular apps (verified live via kill(pid,0))
    // before touching sysctl(KERN_PROC_UID). Handles Finder/Safari/Terminal/etc. in ~10 microseconds.
    let wsApps = NSWorkspace.shared.runningApplications
    if let fast = matchAppInList(spec, wsApps, verifyAlive: true),
       fast.runningApp?.activationPolicy == .regular {
        return fast
    }
    let running = liveRunningApplications()
    if let hit = matchAppInList(spec, running, verifyAlive: false) {
        return hit
    }
    // Re-probe cached non-app PIDs once before failing (handles late-starting Python/Tk/Qt GUI apps)
    let fresh = liveRunningApplications(bypassNegativeCache: true)
    if let hit = matchAppInList(spec, fresh, verifyAlive: false) {
        return hit
    }
    try fail("Process not running: \(spec)", code: 2)
}

func pickWindow(appElement: AXUIElement, appName: String, windowFilter: String?) throws -> (AXUIElement, String) {
    let (raw, err) = fetchSingleAttributeChecked(appElement, kAXWindowsAttribute)
    if err != .success && err != .noValue {
        try fail("Failed to query windows in \(appName) (AXError \(err.rawValue))", code: 2)
    }
    guard let rawWindows = raw as? [AXUIElement], !rawWindows.isEmpty else {
        try fail("No open window in \(appName)", code: 2)
    }
    if let filter = windowFilter, !filter.isEmpty {
        let lower = filter.lowercased()
        for win in rawWindows {
            let title = stringValue(of: fetchSingleAttribute(win, kAXTitleAttribute))
            if title.lowercased().contains(lower) {
                return (win, title)
            }
        }
        try fail("No open window matching '\(filter)' in \(appName)", code: 2)
    }
    let first = rawWindows[0]
    let title = stringValue(of: fetchSingleAttribute(first, kAXTitleAttribute))
    return (first, title)
}

nonisolated(unsafe) let splitAttrCFArray: CFArray = ["AXRole", "AXChildren"] as CFArray
nonisolated(unsafe) let rowAttrCFArray: CFArray = ["AXRows", "AXVisibleRows"] as CFArray
nonisolated(unsafe) let winTitleSubroleCFArray: CFArray = ["AXTitle", "AXSubrole"] as CFArray

// Single-pass top-2-level split group finder: avoids fetching AXChildren twice per child
// and stops as soon as a direct child is an AXSplitGroup (skipping grandchild IPCs).
func findNonSidebarRoots(window: AXUIElement) -> [AXUIElement]? {
    guard let kids = fetchSingleAttribute(window, kAXChildrenAttribute) as? [AXUIElement], !kids.isEmpty else {
        return nil
    }
    var grandkids: [AXUIElement] = []
    for child in kids {
        guard let attrs = fetchAttributesCF(child, splitAttrCFArray, count: 2) else { continue }
        let role = isAXValueError(attrs[0]) ? "" : stringValue(of: attrs[0])
        if role == "AXSplitGroup", let parts = attrs[1] as? [AXUIElement], parts.count >= 2 {
            return Array(parts.dropFirst())
        }
        if let sub = attrs[1] as? [AXUIElement], !sub.isEmpty {
            grandkids.append(contentsOf: sub)
        }
    }
    for node in grandkids {
        guard let attrs = fetchAttributesCF(node, splitAttrCFArray, count: 2) else { continue }
        let role = isAXValueError(attrs[0]) ? "" : stringValue(of: attrs[0])
        if role == "AXSplitGroup", let parts = attrs[1] as? [AXUIElement], parts.count >= 2 {
            return Array(parts.dropFirst())
        }
    }
    return nil
}

struct ControlInfo {
    let element: AXUIElement
    let index: Int
    let role: String
    let subrole: String
    let id: String
    let name: String
    let title: String
    let desc: String
    let val: String
    let enabled: Bool?

    var haystack: String {
        var seen = Set<String>()
        var parts: [String] = []
        for s in [name, title, desc, id] where !s.isEmpty {
            if seen.insert(s).inserted { parts.append(s) }
        }
        return parts.joined(separator: " | ")
    }

    func toDict() -> [String: Any] {
        var d: [String: Any] = [
            "index": index,
            "role": role,
            "subrole": subrole,
            "id": id,
            "name": name,
            "title": title,
            "desc": desc,
            "val": val
        ]
        if let en = enabled {
            d["enabled"] = en
        } else {
            d["enabled"] = NSNull()
        }
        return d
    }
}

func isInteractive(role: String) -> Bool {
    if interactiveRoles.contains(role) { return true }
    return role.contains("Button") || role.contains("Field") || role.contains("ComboBox") || role.contains("CheckBox")
}

struct ScanResult {
    let controls: [ControlInfo]
    let scannedNodes: Int
    let truncated: Bool // stopped early or unreadable; rows skipped on purpose are counted in offscreenRows
    let hitLimit: Bool
    let readErrors: Int
    let offscreenRows: Int
}

// Tables below this size are walked whole; larger ones cost ~1 ms per off-screen row.
let kInspectPruneAbove = 50

// Returns the children worth walking when only on-screen rows matter, plus the number of rows skipped.
// Falls back to every child when the app does not expose its visible rows. An empty list may be an app error, so inspect
// (pruneAbove > 0) falls back then too; an explicit --visible (0) takes it at its word.
func onscreenChildren(of el: AXUIElement, role: String, children: [AXUIElement], pruneAbove: Int) -> ([AXUIElement], Int) {
    guard children.count > pruneAbove else { return (children, 0) }
    switch role {
    case "AXOutline", "AXTable":
        guard let attrs = fetchAttributesCF(el, rowAttrCFArray, count: 2),
              let rows = attrs[0] as? [AXUIElement],
              let visible = attrs[1] as? [AXUIElement], !visible.isEmpty || pruneAbove == 0 else { return (children, 0) }
        let rowSet = Set(rows)
        let kept = visible + children.filter { !rowSet.contains($0) }
        return (kept, max(0, children.count - kept.count))
    case "AXList":
        guard let visible = fetchSingleAttribute(el, "AXVisibleChildren") as? [AXUIElement],
              !visible.isEmpty || pruneAbove == 0, visible.count < children.count else { return (children, 0) }
        return (visible, children.count - visible.count)
    default:
        return (children, 0)
    }
}

let scanAttrNames = [
    "AXRole",
    "AXSubrole",
    "AXIdentifier",
    "AXTitle",
    "AXDescription",
    "AXValue",
    "AXEnabled",
    "AXChildren"
]
nonisolated(unsafe) let scanAttrCFArray: CFArray = scanAttrNames as CFArray
let scanAttrCount = scanAttrNames.count

func isAXValueError(_ raw: Any?) -> Bool {
    guard let raw = raw else { return false }
    let ref = raw as AnyObject
    if CFGetTypeID(ref) == AXValueGetTypeID() {
        let axv = ref as! AXValue
        return AXValueGetType(axv) == .axError
    }
    return false
}

// M6: Distinguish benign "attribute unsupported / no value" from real AX read errors (timeouts, IPC failure, etc.)
func isFatalAXValueError(_ raw: Any?) -> Bool {
    guard let raw = raw else { return false }
    let ref = raw as AnyObject
    guard CFGetTypeID(ref) == AXValueGetTypeID() else { return false }
    let axv = ref as! AXValue
    guard AXValueGetType(axv) == .axError else { return false }
    var axErr = AXError.success
    if !AXValueGetValue(axv, .axError, &axErr) { return true }
    return axErr != .success && axErr != .attributeUnsupported && axErr != .noValue && axErr != .illegalArgument
}

func scanTree(
    roots: [AXUIElement],
    maxNodes: Int,
    limit: Int,
    allRoles: Bool,
    pruneAbove: Int?,
    seen: inout Set<AXUIElement>,
    filter: ((ControlInfo) -> Bool)? = nil
) -> ScanResult {
    var enqueued = seen
    var queue: [AXUIElement] = []
    queue.reserveCapacity(min(maxNodes, max(roots.count, 16)))
    for r in roots {
        if enqueued.insert(r).inserted {
            queue.append(r)
        }
    }
    var offscreenRows = 0
    var controls: [ControlInfo] = []
    var cursor = 0
    var scanned = 0
    var truncated = false
    var hitLimit = false
    var readErrors = 0

    while cursor < queue.count {
        if scanned >= maxNodes {
            truncated = true
            break
        }
        let el = queue[cursor]
        cursor += 1
        if !seen.insert(el).inserted { continue }
        scanned += 1

        guard let attrs = fetchAttributesCF(el, scanAttrCFArray, count: scanAttrCount) else {
            readErrors += 1
            truncated = true
            continue
        }
        // M6: Count fatal AX read errors on traversal and matcher-critical attributes
        // (AXRole=0, AXIdentifier=2, AXTitle=3, AXDescription=4, AXChildren=7).
        // Optional display metadata (AXSubrole=1, AXValue=5, AXEnabled=6) can return -25200 on
        // SwiftUI toolbar buttons without affecting completeness or --id uniqueness.
        for idx in [0, 2, 3, 4, 7] {
            if isFatalAXValueError(attrs[idx]) {
                readErrors += 1
                truncated = true
            }
        }
        let role = isAXValueError(attrs[0]) ? "" : stringValue(of: attrs[0])
        let subrole = isAXValueError(attrs[1]) ? "" : stringValue(of: attrs[1])
        let id = isAXValueError(attrs[2]) ? "" : stringValue(of: attrs[2])
        let title = isAXValueError(attrs[3]) ? "" : stringValue(of: attrs[3])
        let desc = isAXValueError(attrs[4]) ? "" : stringValue(of: attrs[4])
        let rawVal = isAXValueError(attrs[5]) ? "" : stringValue(of: attrs[5])
        let val = rawVal.count > 120 ? String(rawVal.prefix(120)) : rawVal
        let enabled: Bool? = isAXValueError(attrs[6]) ? nil : boolValue(of: attrs[6])
        let name = !title.isEmpty ? title : (!desc.isEmpty ? desc : id)

        if allRoles || isInteractive(role: role) {
            if allRoles || !name.isEmpty || !title.isEmpty || !desc.isEmpty || !val.isEmpty || !id.isEmpty {
                let info = ControlInfo(
                    element: el,
                    index: scanned - 1,
                    role: role,
                    subrole: subrole,
                    id: id,
                    name: name,
                    title: title,
                    desc: desc,
                    val: val,
                    enabled: enabled
                )
                if filter == nil || filter!(info) {
                    controls.append(info)
                    if controls.count >= limit {
                        hitLimit = true
                        break
                    }
                }
            }
        }

        if let allChildren = attrs[7] as? [AXUIElement], !allChildren.isEmpty {
            let (children, skipped) = pruneAbove.map {
                onscreenChildren(of: el, role: role, children: allChildren, pruneAbove: $0)
            } ?? (allChildren, 0)
            offscreenRows += skipped
            for child in children {
                if !enqueued.insert(child).inserted { continue }
                if queue.count < maxNodes {
                    queue.append(child)
                } else {
                    truncated = true
                    break
                }
            }
        }
    }

    return ScanResult(controls: controls, scannedNodes: scanned, truncated: truncated, hitLimit: hitLimit, readErrors: readErrors, offscreenRows: offscreenRows)
}

func scanWindow(
    window: AXUIElement,
    allPanes: Bool,
    maxNodes: Int,
    limit: Int,
    allRoles: Bool,
    pruneAbove: Int? = nil, // skip off-screen rows in lists longer than this; nil walks every row
    filter: ((ControlInfo) -> Bool)? = nil
) -> ScanResult {
    // `seen` spans both passes so the fallback walks only what the content-pane pass did not already rule out.
    var seen = Set<AXUIElement>()
    var first: ScanResult? = nil
    if !allPanes, let roots = findNonSidebarRoots(window: window) {
        let res = scanTree(roots: roots, maxNodes: maxNodes, limit: limit, allRoles: allRoles, pruneAbove: pruneAbove, seen: &seen, filter: filter)
        if !res.controls.isEmpty { return res }
        first = res
    }
    let res = scanTree(roots: [window], maxNodes: maxNodes, limit: limit, allRoles: allRoles, pruneAbove: pruneAbove, seen: &seen, filter: filter)
    guard let f = first else { return res }
    return ScanResult(
        controls: res.controls,
        scannedNodes: f.scannedNodes + res.scannedNodes,
        truncated: f.truncated || res.truncated,
        hitLimit: res.hitLimit,
        readErrors: f.readErrors + res.readErrors,
        offscreenRows: f.offscreenRows + res.offscreenRows
    )
}

func usage() -> String {
    """
    mac-ax-ctl: native macOS Accessibility inspector and driver

    Commands:
      mac-ax-ctl doctor
      mac-ax-ctl apps [<AppName>] [--compact]
      mac-ax-ctl launch <AppName|BundleId|Path.app> [--activate] [--hide]
      mac-ax-ctl inspect <AppName|pid:N> [--all-panes] [--limit 80] [--max-nodes 4000] [--window <substr>] [--query <regex>] [--all-roles] [--all-rows] [--enable-ax] [--compact] [--diff] [--state-ttl 60]
      mac-ax-ctl click <AppName|pid:N> [<regex>] [--id <axId>] [--role <role>] [--all-panes] [--window <substr>] [--strict] [--visible] [--no-activate] [--inspect [--all-roles] [--query <regex>] [--compact] [--diff]] [--state-id <id>]
      mac-ax-ctl batch <AppName|pid:N> <json|-> [--window <substr>] [--all-panes] [--no-activate] [--allow-submit] [--done-when <json>] [--checkpoint <id>] [--compact] [--inspect [--all-roles] [--query <regex>] [--compact] [--diff]]
      mac-ax-ctl inspect-resume <checkpoint-id> [--compact]
      mac-ax-ctl resume <checkpoint-id> [--allow-submit] [--done-when <json>] [--no-activate] [--all-panes] [--compact] [--inspect [--all-roles] [--query <regex>] [--compact] [--diff]]
      mac-ax-ctl click-xy <x> <y> [--app <AppName|pid:N> [--window <substr>] [--allow-submit] [--no-activate]] [--double] [--right] [--modifiers <cmd,shift,alt,ctrl>] [--timeout <sec>] [--state-id <id>] [--dry-run]
      mac-ax-ctl move-xy <x> <y> [--modifiers <cmd,shift,alt,ctrl>] [--timeout <sec>] [--state-id <id>] [--dry-run]
      mac-ax-ctl drag-xy <x1> <y1> <x2> <y2> [--app <AppName|pid:N> [--window <substr>] [--allow-submit] [--no-activate]] [--steps 12] [--modifiers <cmd,shift,alt,ctrl>] [--timeout <sec>] [--state-id <id>] [--dry-run]
      mac-ax-ctl type [--timeout <sec>] [--state-id <id>] [--dry-run] [--] <text>   (pass --timeout for >10k chars)
      mac-ax-ctl hotkey <combo> [--hold-ms <ms>] [--timeout <sec>] [--state-id <id>] [--dry-run]
      mac-ax-ctl get <AppName|pid:N> [<regex>] [--id <axId>] [--role <role>] [--field auto|AXValue|AXTitle|AXDescription|AXEnabled] [--all-panes] [--window <substr>] [--strict] [--visible] [--compact]
      mac-ax-ctl set <AppName|pid:N> [<regex>] [<value>] [--id <axId>] [--role <role>] [--replace <old> --with <new>] [--append <text>] [--all-panes] [--window <substr>] [--visible] [--no-verify] [--compact] [--state-id <id>]
      mac-ax-ctl screenshot <AppName|pid:N> <out.png> [--window <substr>] [--grid] [--step <px>]
      mac-ax-ctl grid <in.png> <out.png> [--scale <dpr>] [--step <px>]
      mac-ax-ctl ocr [<AppName|pid:N>] [--window <substr>] [--image <path>] [--scale <dpr>] [--query <text>] [--exact] [--fast] [--compact] [--min-confidence <0..1>]
      mac-ax-ctl click-ocr <AppName|pid:N> <query> [--window <substr>] [--allow-submit] [--double] [--right] [--fast] [--exact] [--no-activate] [--min-confidence <0..1>] [--dry-run] [--timeout <sec>]
      mac-ax-ctl obstacles <AppName|pid:N> [--window <substr>]
      mac-ax-ctl dismiss <AppName|pid:N> [--window <substr>] [--prefer cancel|close|dismiss|ok] [--allow-submit] [--dry-run]
      mac-ax-ctl tile <LeftApp> <RightApp> [--activate | --no-activate]
      mac-ax-ctl pipe
      mac-ax-ctl daemon <status|stop|restart>
    """
}

func requireTrust() throws {
    guard AXIsProcessTrusted() else {
        try fail("Accessibility permission not granted for this process (AXIsProcessTrusted == false).", code: 2)
    }
}

func verifyPrivateDir(_ dir: String) -> Int32 {
    let uid = getuid()
    var st = stat()
    if lstat(dir, &st) != 0 {
        if mkdir(dir, 0o700) != 0 && errno != EEXIST { return -1 }
    }
    let dfd = Darwin.open(dir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    if dfd < 0 { return -1 }
    var fst = stat()
    if fstat(dfd, &fst) != 0 || (fst.st_mode & S_IFMT) != S_IFDIR || fst.st_uid != uid {
        Darwin.close(dfd)
        return -1
    }
    if (fst.st_mode & 0o77) != 0 {
        if fchmod(dfd, 0o700) != 0 {
            Darwin.close(dfd)
            return -1
        }
    }
    return dfd
}

// Cross-daemon OS input serialization lock (shared with safari-ctld)
func withOsInputLock<T>(
    deadlineMs: Double? = nil,
    cancelCheck: (() -> String?)? = nil,
    _ body: () throws -> T
) throws -> T {
    let dir = "/tmp/mac-use-input-\(getuid())"
    let dfd = verifyPrivateDir(dir)
    guard dfd >= 0 else {
        try fail("Failed to verify private OS input lock directory: \(dir)", code: 2)
    }
    defer { Darwin.close(dfd) }
    let lfd = openat(dfd, "input.lock", O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
    guard lfd >= 0 else {
        try fail("Failed to open OS input lock file", code: 2)
    }
    defer {
        _ = flock(lfd, LOCK_UN)
        Darwin.close(lfd)
    }
    var st = stat()
    if fstat(lfd, &st) != 0 || st.st_uid != getuid() {
        try fail("OS input lock file ownership check failed", code: 2)
    }
    if deadlineMs == nil && cancelCheck == nil {
        if flock(lfd, LOCK_EX) != 0 {
            try fail("Failed to acquire OS input lock", code: 2)
        }
    } else {
        while true {
            if let reason = cancelCheck?() {
                let code: Int32 = (reason == "signal") ? 130 : 2
                throw InputAbortError(
                    reason: reason,
                    errorCode: "input_\(reason)",
                    exitCode: code,
                    message: "Physical input aborted while waiting for OS lock (\(reason))"
                )
            }
            if let dl = deadlineMs, nowMs() >= dl {
                throw InputAbortError(
                    reason: "timeout",
                    errorCode: "input_timeout",
                    exitCode: 2,
                    message: "Physical input timed out waiting for OS lock"
                )
            }
            if flock(lfd, LOCK_EX | LOCK_NB) == 0 { break }
            if errno != EWOULDBLOCK && errno != EAGAIN && errno != EINTR {
                try fail("Failed to acquire OS input lock", code: 2)
            }
            usleep(5_000)
        }
    }
    return try body()
}

func makeMatcher(pattern: String?, idFilter: String?, roleFilter: String?) throws -> (ControlInfo) -> Bool {
    var regex: NSRegularExpression? = nil
    if let p = pattern, !p.isEmpty {
        do {
            regex = try NSRegularExpression(pattern: p, options: [.caseInsensitive])
        } catch {
            try fail("Invalid regex /\(p)/: \(error.localizedDescription)", code: 1)
        }
    }
    return { info in
        if let idF = idFilter, info.id != idF { return false }
        if let rF = roleFilter, info.role.caseInsensitiveCompare(rF) != .orderedSame { return false }
        if let re = regex {
            let candidates = [info.haystack, info.title, info.desc, info.id, info.name]
            let matched = candidates.contains { s in
                guard !s.isEmpty else { return false }
                let range = NSRange(location: 0, length: s.utf16.count)
                return re.firstMatch(in: s, options: [], range: range) != nil
            }
            if !matched { return false }
        }
        return true
    }
}

// --- State-bound Observation Store (stateId + focus/window/epoch validation) ---

struct ProcessIdentity: Equatable {
    let pid: pid_t
    let startSec: Int
    let startUsec: Int32
}

func processIdentity(for pid: pid_t) -> ProcessIdentity? {
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    let rc = mib.withUnsafeMutableBufferPointer { buf in
        sysctl(buf.baseAddress, UInt32(buf.count), &info, &size, nil, 0)
    }
    guard rc == 0, size == MemoryLayout<kinfo_proc>.stride, info.kp_proc.p_pid == pid else {
        return nil
    }
    return ProcessIdentity(
        pid: pid,
        startSec: info.kp_proc.p_starttime.tv_sec,
        startUsec: info.kp_proc.p_starttime.tv_usec
    )
}

func extractCGPoint(_ raw: Any?) -> CGPoint? {
    guard let raw = raw else { return nil }
    let ref = raw as AnyObject
    guard CFGetTypeID(ref) == AXValueGetTypeID() else { return nil }
    var pt = CGPoint.zero
    return AXValueGetValue(ref as! AXValue, .cgPoint, &pt) ? pt : nil
}

func extractCGSize(_ raw: Any?) -> CGSize? {
    guard let raw = raw else { return nil }
    let ref = raw as AnyObject
    guard CFGetTypeID(ref) == AXValueGetTypeID() else { return nil }
    var sz = CGSize.zero
    return AXValueGetValue(ref as! AXValue, .cgSize, &sz) ? sz : nil
}

struct WindowSnapshot: Equatable {
    let title: String
    let bounds: CGRect
    let minimized: Bool
}

let windowStateAttrNames = ["AXTitle", "AXPosition", "AXSize", "AXMinimized"]
nonisolated(unsafe) let windowStateAttrCFArray: CFArray = windowStateAttrNames as CFArray

func readWindowSnapshot(_ window: AXUIElement) -> WindowSnapshot? {
    guard let attrs = fetchAttributesCF(window, windowStateAttrCFArray, count: 4) else {
        return nil
    }
    if isFatalAXValueError(attrs[0]) || isFatalAXValueError(attrs[3]) { return nil }
    guard !isAXValueError(attrs[1]), let pos = extractCGPoint(attrs[1]),
          !isAXValueError(attrs[2]), let size = extractCGSize(attrs[2]) else {
        return nil
    }
    let title = isAXValueError(attrs[0]) ? "" : stringValue(of: attrs[0])
    let minimized = isAXValueError(attrs[3]) ? false : (boolValue(of: attrs[3]) ?? false)
    return WindowSnapshot(title: title, bounds: CGRect(origin: pos, size: size), minimized: minimized)
}

func axElementsEqual(_ a: AXUIElement?, _ b: AXUIElement?) -> Bool {
    switch (a, b) {
    case (nil, nil): return true
    case (let x?, let y?): return CFEqual(x, y)
    default: return false
    }
}

func currentFocusedPid() -> pid_t {
    // Never call AXUIElementSetMessagingTimeout on the system-wide element:
    // Apple documents that doing so changes the process-global default AX timeout.
    let sys = AXUIElementCreateSystemWide()
    if let raw = fetchSingleAttribute(sys, kAXFocusedApplicationAttribute) {
        let ref = raw as AnyObject
        if CFGetTypeID(ref) == AXUIElementGetTypeID() {
            var pid: pid_t = -1
            if AXUIElementGetPid(ref as! AXUIElement, &pid) == .success, pid > 0 {
                return pid
            }
        }
    }
    return NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1
}

func focusedWindowForPid(_ pid: pid_t) -> AXUIElement? {
    guard pid > 0 else { return nil }
    let axApp = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(axApp, 0.3)
    guard let raw = fetchSingleAttribute(axApp, kAXFocusedWindowAttribute) else { return nil }
    let ref = raw as AnyObject
    guard CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
    return (ref as! AXUIElement)
}

struct AxStateRecord {
    let id: String
    let expiresAt: Double
    let ttlSec: Double
    let pid: pid_t
    let processIdentity: ProcessIdentity
    let appName: String
    let window: AXUIElement
    let windowTitle: String
    let windowBounds: CGRect
    let windowMinimized: Bool
    let frontmostPid: pid_t
    let frontmostWindow: AXUIElement?
    let appEpoch: UInt64
}

final class AxStateStore: @unchecked Sendable {
    private let lock = NSLock()
    private let maxRecords = 128
    private let daemonNonce: String
    private var seq: UInt64 = 0
    private var records: [String: AxStateRecord] = [:]
    private var order: [String] = []
    private var appEpochs: [pid_t: UInt64] = [:]
    private var activeMutations: [pid_t: Int] = [:]
    private var pidLocks: [pid_t: NSLock] = [:]
    private var pidLockRefs: [pid_t: Int] = [:]

    init() {
        var bytes = [UInt8](repeating: 0, count: 8)
        arc4random_buf(&bytes, bytes.count)
        self.daemonNonce = bytes.map { String(format: "%02x", $0) }.joined()
    }

    func withPidMutationLock<T>(
        _ pid: pid_t,
        deadlineMs: Double? = nil,
        cancelCheck: (() -> String?)? = nil,
        _ body: () throws -> T
    ) throws -> T {
        lock.lock()
        let pLock: NSLock
        if let existing = pidLocks[pid] {
            pLock = existing
        } else {
            let created = NSLock()
            pidLocks[pid] = created
            if pidLocks.count > 256 {
                pidLocks = pidLocks.filter { $0.key == pid || (pidLockRefs[$0.key] ?? 0) > 0 || (activeMutations[$0.key] ?? 0) > 0 || kill($0.key, 0) == 0 || errno == EPERM }
            }
            pLock = created
        }
        pidLockRefs[pid, default: 0] += 1
        lock.unlock()
        defer {
            lock.lock()
            let left = (pidLockRefs[pid] ?? 1) - 1
            if left <= 0 { pidLockRefs.removeValue(forKey: pid) } else { pidLockRefs[pid] = left }
            lock.unlock()
        }

        if deadlineMs == nil && cancelCheck == nil {
            pLock.lock()
        } else {
            while true {
                if let reason = cancelCheck?() {
                    let code: Int32 = (reason == "signal") ? 130 : 2
                    throw InputAbortError(
                        reason: reason,
                        errorCode: "input_\(reason)",
                        exitCode: code,
                        message: "Physical input aborted while waiting for target lock (\(reason))"
                    )
                }
                if let dl = deadlineMs, nowMs() >= dl {
                    throw InputAbortError(
                        reason: "timeout",
                        errorCode: "input_timeout",
                        exitCode: 2,
                        message: "Physical input timed out waiting for target lock"
                    )
                }
                if pLock.try() { break }
                usleep(5_000)
            }
        }
        lock.lock()
        activeMutations[pid] = (activeMutations[pid] ?? 0) + 1
        lock.unlock()
        defer {
            lock.lock()
            let left = (activeMutations[pid] ?? 1) - 1
            if left <= 0 {
                activeMutations.removeValue(forKey: pid)
            } else {
                activeMutations[pid] = left
            }
            lock.unlock()
            pLock.unlock()
        }
        return try body()
    }

    // Acquire multiple PID locks in strictly ascending PID order (deadlock-free).
    func withPidMutationLocks<T>(
        _ pids: [pid_t],
        deadlineMs: Double? = nil,
        cancelCheck: (() -> String?)? = nil,
        _ body: () throws -> T
    ) throws -> T {
        let uniqueSorted = Array(Set(pids.filter { $0 > 0 })).sorted()
        func acquireAt(_ idx: Int) throws -> T {
            if idx >= uniqueSorted.count { return try body() }
            return try withPidMutationLock(uniqueSorted[idx], deadlineMs: deadlineMs, cancelCheck: cancelCheck) {
                try acquireAt(idx + 1)
            }
        }
        return try acquireAt(0)
    }

    // Returns current epoch only when no mutation is currently active on this PID.
    func beginObservation(for pid: pid_t) -> UInt64? {
        lock.lock()
        defer { lock.unlock() }
        if (activeMutations[pid] ?? 0) > 0 { return nil }
        return appEpochs[pid] ?? 0
    }

    func peekPid(for stateId: String) -> pid_t? {
        lock.lock()
        defer { lock.unlock() }
        return records[stateId]?.pid
    }

    func epoch(for pid: pid_t) -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return appEpochs[pid] ?? 0
    }

    @discardableResult
    func bumpEpoch(for pid: pid_t) -> UInt64 {
        guard pid > 0 else { return 0 }
        lock.lock()
        defer { lock.unlock() }
        let next = (appEpochs[pid] ?? 0) &+ 1
        appEpochs[pid] = next
        if appEpochs.count > 512 {
            appEpochs = appEpochs.filter { kill($0.key, 0) == 0 || errno == EPERM }
        }
        return next
    }

    func store(
        pid: pid_t,
        processIdentity: ProcessIdentity,
        appName: String,
        window: AXUIElement,
        snapshot: WindowSnapshot,
        frontmostPid: pid_t,
        frontmostWindow: AXUIElement?,
        expectedEpoch: UInt64,
        requireIdle: Bool = false,
        ttlSec: Double
    ) -> AxStateRecord? {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        defer { lock.unlock() }

        // Refuse to mint a stateId if another mutation is active or advanced this PID's epoch.
        if requireIdle && (activeMutations[pid] ?? 0) > 0 { return nil }
        let curEpoch = appEpochs[pid] ?? 0
        guard curEpoch == expectedEpoch else { return nil }

        // Prune expired records first
        if !order.isEmpty {
            var kept: [String] = []
            kept.reserveCapacity(order.count)
            for key in order {
                if let r = records[key], r.expiresAt > now {
                    kept.append(key)
                } else {
                    records.removeValue(forKey: key)
                }
            }
            order = kept
        }
        while order.count >= maxRecords {
            let oldest = order.removeFirst()
            records.removeValue(forKey: oldest)
        }

        seq &+= 1
        let id = "st_\(daemonNonce)_\(seq)"
        let rec = AxStateRecord(
            id: id,
            expiresAt: now + ttlSec,
            ttlSec: ttlSec,
            pid: pid,
            processIdentity: processIdentity,
            appName: appName,
            window: window,
            windowTitle: snapshot.title,
            windowBounds: snapshot.bounds,
            windowMinimized: snapshot.minimized,
            frontmostPid: frontmostPid,
            frontmostWindow: frontmostWindow,
            appEpoch: curEpoch
        )
        records[id] = rec
        order.append(id)
        return rec
    }

    enum LookupResult {
        case found(AxStateRecord)
        case notFound
        case expired
    }

    func lookup(_ id: String) -> LookupResult {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        defer { lock.unlock() }
        guard let rec = records[id] else { return .notFound }
        if now > rec.expiresAt {
            records.removeValue(forKey: id)
            order.removeAll { $0 == id }
            return .expired
        }
        return .found(rec)
    }

    func count() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return records.count
    }
}

let gStateStore = AxStateStore()

enum StateBoundTarget {
    case semantic(expectedPid: pid_t, windowFilter: String?, expectedWindow: AXUIElement? = nil)
    case keyboardFocus
    case pointer(points: [CGPoint])
}

func hitElementBelongsToWindow(at point: CGPoint, expectedWindow: AXUIElement) -> Bool {
    let sys = AXUIElementCreateSystemWide()
    var hitEl: AXUIElement?
    let hitErr = AXUIElementCopyElementAtPosition(sys, Float(point.x), Float(point.y), &hitEl)
    guard hitErr == .success, let el = hitEl else { return false }
    if CFEqual(el, expectedWindow) { return true }
    if let rawWin = fetchSingleAttribute(el, kAXWindowAttribute) {
        let ref = rawWin as AnyObject
        if CFGetTypeID(ref) == AXUIElementGetTypeID() {
            return CFEqual(ref as! AXUIElement, expectedWindow)
        }
    }
    var cur: AXUIElement = el
    for _ in 0..<8 {
        guard let rawParent = fetchSingleAttribute(cur, kAXParentAttribute) else { break }
        let ref = rawParent as AnyObject
        guard CFGetTypeID(ref) == AXUIElementGetTypeID() else { break }
        let parent = ref as! AXUIElement
        if CFEqual(parent, expectedWindow) { return true }
        cur = parent
    }
    return false
}

func topWindowInfoAtPoint(_ point: CGPoint) -> (wid: UInt32, pid: pid_t)? {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
        return nil
    }
    for w in list {
        guard let layer = w[kCGWindowLayer as String] as? Int, layer >= 0, layer <= 101 else { continue }
        if let alpha = w[kCGWindowAlpha as String] as? Double, alpha <= 0.01 { continue }
        guard let bDict = w[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: bDict),
              rect.width >= 2, rect.height >= 2,
              rect.contains(point) else { continue }
        if let wn = w[kCGWindowNumber as String] as? NSNumber,
           let wp = w[kCGWindowOwnerPID as String] as? NSNumber {
            return (wn.uint32Value, pid_t(wp.int32Value))
        }
    }
    return nil
}

func isWindowHitUnoccluded(at point: CGPoint, expectedWindow: AXUIElement, expectedPid: pid_t, expectedWindowId: UInt32) -> Bool {
    // C4/G3/N5/C24: Exact CGWindowID wins; another window/sheet of the same PID always counts as occluded;
    // for another PID (e.g. transparent click-through overlay), fall back to AX hit-test.
    if let top = topWindowInfoAtPoint(point) {
        if top.wid == expectedWindowId { return true }
        if top.pid == expectedPid { return false }
        return hitElementBelongsToWindow(at: point, expectedWindow: expectedWindow)
    }
    return hitElementBelongsToWindow(at: point, expectedWindow: expectedWindow)
}

// Non-blocking WindowServer lookup (never messages a hung target app via AX IPC).
// Fetches the window list once for all points and collects every owning PID whose
// on-screen window (normal through popup-menu layers) contains any point, so
// click-through or system overlays can never mask the real target app's epoch bump.
func windowOwnerPidsAtPoints(_ points: [CGPoint]) -> [pid_t] {
    guard !points.isEmpty,
          let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
        return []
    }
    var seen = Set<pid_t>()
    var pids: [pid_t] = []
    for info in list {
        if let alpha = info[kCGWindowAlpha as String] as? Double, alpha <= 0.0 { continue }
        if let layer = info[kCGWindowLayer as String] as? Int, (layer < 0 || layer > 101) { continue }
        guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: boundsDict),
              let ownerPid = info[kCGWindowOwnerPID as String] as? Int32,
              ownerPid > 0 else {
            continue
        }
        let pid = pid_t(ownerPid)
        if seen.contains(pid) { continue }
        if points.contains(where: { rect.contains($0) }) {
            seen.insert(pid)
            pids.append(pid)
        }
    }
    return pids
}

func captureObservationState(
    pid: pid_t,
    appName: String,
    window: AXUIElement,
    expectedEpoch: UInt64,
    requireIdle: Bool = false,
    ttlSec: Double
) -> AxStateRecord? {
    guard let ident = processIdentity(for: pid),
          let snap = readWindowSnapshot(window) else {
        return nil
    }
    let frontPid = currentFocusedPid()
    let frontWin = focusedWindowForPid(frontPid)
    return gStateStore.store(
        pid: pid,
        processIdentity: ident,
        appName: appName,
        window: window,
        snapshot: snap,
        frontmostPid: frontPid,
        frontmostWindow: frontWin,
        expectedEpoch: expectedEpoch,
        requireIdle: requireIdle,
        ttlSec: ttlSec
    )
}

func boundsMatch(_ a: CGRect, _ b: CGRect, tolerance: CGFloat = 2.0) -> Bool {
    return abs(a.origin.x - b.origin.x) <= tolerance &&
        abs(a.origin.y - b.origin.y) <= tolerance &&
        abs(a.size.width - b.size.width) <= tolerance &&
        abs(a.size.height - b.size.height) <= tolerance
}

func validateStateBound(
    _ stateId: String,
    target: StateBoundTarget,
    isDaemon: Bool
) throws -> AxStateRecord {
    guard isDaemon else {
        try fail(
            "State-bound mutations require daemon mode (cannot verify --state-id in --no-daemon/--oneshot)",
            code: 5,
            errorCode: "state_unavailable"
        )
    }
    let rec: AxStateRecord
    switch gStateStore.lookup(stateId) {
    case .found(let r):
        rec = r
    case .notFound:
        try fail("Unknown or invalidated stateId '\(stateId)'", code: 5, errorCode: "state_not_found")
    case .expired:
        try fail("Observation stateId '\(stateId)' has expired; re-run inspect", code: 5, errorCode: "state_expired")
    }

    if case .semantic(let expPid, let wf, let expWin) = target {
        if expPid != rec.pid {
            try fail(
                "Target pid \(expPid) does not match stateId '\(stateId)' pid \(rec.pid) (\(rec.appName))",
                code: 5,
                errorCode: "state_target_mismatch"
            )
        }
        if let ew = expWin, !axElementsEqual(rec.window, ew) {
            try fail(
                "stateId '\(stateId)' belongs to window '\(rec.windowTitle)', not the targeted window in \(rec.appName)",
                code: 5,
                errorCode: "state_target_mismatch"
            )
        }
        if let wf = wf, !wf.isEmpty, !rec.windowTitle.lowercased().contains(wf.lowercased()) {
            try fail(
                "Window filter '\(wf)' does not match stateId '\(stateId)' window '\(rec.windowTitle)'",
                code: 5,
                errorCode: "state_target_mismatch"
            )
        }
    }
    guard let curIdent = processIdentity(for: rec.pid), curIdent == rec.processIdentity else {
        try fail(
            "Observed process \(rec.appName) (pid \(rec.pid)) exited or was replaced",
            code: 5,
            errorCode: "state_stale_process"
        )
    }
    let currentEpoch = gStateStore.epoch(for: rec.pid)
    if currentEpoch != rec.appEpoch {
        try fail(
            "Observed stateId '\(stateId)' is stale (epoch \(rec.appEpoch) != current \(currentEpoch)); re-run inspect",
            code: 5,
            errorCode: "state_stale_epoch"
        )
    }

    let axApp = AXUIElementCreateApplication(rec.pid)
    AXUIElementSetMessagingTimeout(axApp, 1.0)
    let (rawWins, winErr) = fetchSingleAttributeChecked(axApp, kAXWindowsAttribute)
    guard winErr == .success, let windows = rawWins as? [AXUIElement], windows.contains(rec.window) else {
        try fail(
            "Observed window '\(rec.windowTitle)' in \(rec.appName) is no longer open",
            code: 5,
            errorCode: "state_window_gone"
        )
    }
    guard let liveSnap = readWindowSnapshot(rec.window) else {
        try fail(
            "Observed window '\(rec.windowTitle)' in \(rec.appName) is no longer readable",
            code: 5,
            errorCode: "state_window_gone"
        )
    }
    if liveSnap.title != rec.windowTitle {
        try fail(
            "Observed window title changed from '\(rec.windowTitle)' to '\(liveSnap.title)'",
            code: 5,
            errorCode: "state_window_changed"
        )
    }
    if liveSnap.minimized != rec.windowMinimized {
        try fail(
            "Observed window minimized state changed in \(rec.appName)",
            code: 5,
            errorCode: "state_window_changed"
        )
    }
    if !boundsMatch(rec.windowBounds, liveSnap.bounds) {
        try fail(
            "Observed window bounds changed since inspect in \(rec.appName)",
            code: 5,
            errorCode: "state_window_moved"
        )
    }

    let currentFrontPid = currentFocusedPid()
    if currentFrontPid != rec.frontmostPid {
        try fail(
            "Frontmost app changed since inspect (expected pid \(rec.frontmostPid), now \(currentFrontPid))",
            code: 5,
            errorCode: "state_focus_changed"
        )
    }
    let curFrontWin = focusedWindowForPid(currentFrontPid)
    if !axElementsEqual(rec.frontmostWindow, curFrontWin) {
        try fail(
            "Focused window changed since inspect in frontmost app (pid \(currentFrontPid))",
            code: 5,
            errorCode: "state_focus_changed"
        )
    }

    switch target {
    case .semantic:
        break
    case .keyboardFocus:
        if currentFrontPid != rec.pid || !axElementsEqual(curFrontWin, rec.window) {
            try fail(
                "Observed window '\(rec.windowTitle)' in \(rec.appName) (pid \(rec.pid)) does not hold keyboard focus (focused pid \(currentFrontPid))",
                code: 5,
                errorCode: "state_target_mismatch"
            )
        }
    case .pointer(let points):
        for point in points {
            if !liveSnap.bounds.contains(point) {
                try fail(
                    "Pointer target (\(Int(point.x.rounded())),\(Int(point.y.rounded()))) is outside observed window bounds in \(rec.appName)",
                    code: 5,
                    errorCode: "state_target_mismatch"
                )
            }
            if !hitElementBelongsToWindow(at: point, expectedWindow: rec.window) {
                try fail(
                    "Pointer target (\(Int(point.x.rounded())),\(Int(point.y.rounded()))) does not hit observed window '\(rec.windowTitle)' in \(rec.appName)",
                    code: 5,
                    errorCode: "state_target_mismatch"
                )
            }
        }
    }
    return rec
}

func captureSuccessorStateId(
    from rec: AxStateRecord,
    expectedEpoch: UInt64,
    expectFocusedPid: pid_t? = nil,
    waitForSettle: Bool = false
) -> Any {
    let axApp = AXUIElementCreateApplication(rec.pid)
    AXUIElementSetMessagingTimeout(axApp, 0.5)
    if expectFocusedPid != nil || waitForSettle {
        let settleStart = nowMs()
        var prevSnap = readWindowSnapshot(rec.window)
        while nowMs() - settleStart < 120.0 {
            usleep(15_000)
            let focusReady = (expectFocusedPid == nil) || (currentFocusedPid() == expectFocusedPid!)
            let curSnap = readWindowSnapshot(rec.window)
            if focusReady, let a = prevSnap, let b = curSnap, a == b {
                break
            }
            prevSnap = curSnap
        }
    }
    guard let wins = fetchSingleAttribute(axApp, kAXWindowsAttribute) as? [AXUIElement],
          wins.contains(rec.window),
          let nextRec = captureObservationState(
              pid: rec.pid,
              appName: rec.appName,
              window: rec.window,
              expectedEpoch: expectedEpoch,
              ttlSec: rec.ttlSec
          ) else {
        return NSNull()
    }
    return nextRec.id
}

func escapeCompactField(_ s: String) -> String {
    var out = ""
    out.reserveCapacity(s.count)
    var prevSpace = false
    for scalar in s.unicodeScalars {
        let v = scalar.value
        if v <= 0x1F || (v >= 0x7F && v <= 0x9F) || v == 0x2028 || v == 0x2029 {
            if !prevSpace {
                out.append(" ")
                prevSpace = true
            }
            continue
        }
        prevSpace = false
        if scalar == "\\" {
            out.append("\\\\")
        } else if scalar == "\"" {
            out.append("\\\"")
        } else {
            out.unicodeScalars.append(scalar)
        }
    }
    return out
}

struct ControlSnap: Equatable {
    let key: String
    let index: Int
    let role: String
    let id: String
    let name: String
    let desc: String
    let val: String
    let enabled: Bool?

    func toCompactLine() -> String {
        let shortRole = escapeCompactField(role.hasPrefix("AX") ? String(role.dropFirst(2)) : role)
        var s = "[\(index)] \(shortRole)"
        if !id.isEmpty { s += "#\(escapeCompactField(id))" }
        if !name.isEmpty { s += " \"\(escapeCompactField(name))\"" }
        if !desc.isEmpty && desc != name { s += " desc=\"\(escapeCompactField(desc))\"" }
        if !val.isEmpty { s += " val=\"\(escapeCompactField(val))\"" }
        if enabled == false { s += " disabled" }
        return s
    }

    func toDict() -> [String: Any] {
        var d: [String: Any] = ["index": index, "role": role, "name": name]
        if !id.isEmpty { d["id"] = id }
        if !desc.isEmpty && desc != name { d["desc"] = desc }
        if !val.isEmpty { d["val"] = val }
        if let en = enabled { d["enabled"] = en }
        return d
    }
}

func makeControlSnaps(_ controls: [ControlInfo]) -> [ControlSnap] {
    var counts: [String: Int] = [:]
    var out: [ControlSnap] = []
    out.reserveCapacity(controls.count)
    for c in controls {
        let base = "\(c.role)|\(c.id.isEmpty ? c.name : c.id)"
        let occ = counts[base] ?? 0
        counts[base] = occ + 1
        out.append(ControlSnap(
            key: "\(base)#\(occ)",
            index: c.index,
            role: c.role,
            id: c.id,
            name: c.name,
            desc: c.desc,
            val: c.val,
            enabled: c.enabled
        ))
    }
    return out
}

struct InspectDiffKey: Hashable {
    let pid: pid_t
    let startSec: Int
    let startUsec: Int32
    let window: AXUIElement
    let allPanes: Bool
    let allRoles: Bool
    let allRows: Bool
    let limit: Int
    let maxNodes: Int
    let query: String
}

final class InspectDiffCache: @unchecked Sendable {
    private let lock = NSLock()
    private var lastByWin: [InspectDiffKey: [ControlSnap]] = [:]
    private var order: [InspectDiffKey] = []
    private let maxEntries = 64

    func storeBaseline(key: InspectDiffKey, current: [ControlSnap]) {
        lock.lock()
        lastByWin[key] = current
        order.removeAll { $0 == key }
        order.append(key)
        while order.count > maxEntries {
            let old = order.removeFirst()
            lastByWin.removeValue(forKey: old)
        }
        lock.unlock()
    }

    func updateAndDiff(key: InspectDiffKey, current: [ControlSnap]) -> (hasBase: Bool, added: [ControlSnap], changed: [(ControlSnap, ControlSnap)], removed: [ControlSnap]) {
        lock.lock()
        let prev = lastByWin[key]
        lastByWin[key] = current
        order.removeAll { $0 == key }
        order.append(key)
        while order.count > maxEntries {
            let old = order.removeFirst()
            lastByWin.removeValue(forKey: old)
        }
        lock.unlock()

        guard let prev = prev else {
            return (false, current, [], [])
        }
        var prevMap: [String: ControlSnap] = [:]
        prevMap.reserveCapacity(prev.count)
        for p in prev { prevMap[p.key] = p }
        var curMap: [String: ControlSnap] = [:]
        curMap.reserveCapacity(current.count)
        for c in current { curMap[c.key] = c }

        var added: [ControlSnap] = []
        var changed: [(ControlSnap, ControlSnap)] = []
        var removed: [ControlSnap] = []
        for c in current {
            if let old = prevMap[c.key] {
                if old.val != c.val || old.enabled != c.enabled || old.name != c.name || old.desc != c.desc {
                    changed.append((old, c))
                }
            } else {
                added.append(c)
            }
        }
        for p in prev {
            if curMap[p.key] == nil {
                removed.append(p)
            }
        }
        return (true, added, changed, removed)
    }
}

let gInspectDiffCache = InspectDiffCache()

func formatCompactInspect(_ out: [String: Any], controls: [ControlSnap], diff: (hasBase: Bool, added: [ControlSnap], changed: [(ControlSnap, ControlSnap)], removed: [ControlSnap])?) -> String {
    let app = escapeCompactField(out["app"] as? String ?? "")
    let pid = out["pid"] as? Int ?? 0
    let win = escapeCompactField(out["window"] as? String ?? "")
    let statePart = (out["stateId"] as? String).map { " state:\($0)" } ?? ""
    let truncPart = (out["truncated"] as? Bool == true) ? " truncated" : ""
    if let d = diff, d.hasBase {
        if d.added.isEmpty && d.changed.isEmpty && d.removed.isEmpty {
            return "# DIFF \(app) pid:\(pid) \"\(win)\"\(statePart)\(truncPart) unchanged\n"
        }
        var lines: [String] = ["# DIFF \(app) pid:\(pid) \"\(win)\"\(statePart) +\(d.added.count) ~\(d.changed.count) -\(d.removed.count)\(truncPart)"]
        for c in d.added { lines.append("+ \(c.toCompactLine())") }
        for (old, cur) in d.changed {
            var delta = "~ \(cur.toCompactLine())"
            if old.val != cur.val { delta += " (was val=\"\(escapeCompactField(old.val))\")" }
            else if old.desc != cur.desc { delta += " (was desc=\"\(escapeCompactField(old.desc))\")" }
            else if old.enabled != cur.enabled { delta += " (was enabled=\(String(describing: old.enabled)))" }
            lines.append(delta)
        }
        for r in d.removed { lines.append("- \(r.toCompactLine())") }
        return lines.joined(separator: "\n") + "\n"
    }
    let scanned = out["scannedNodes"] as? Int ?? 0
    var lines: [String] = ["# \(app) pid:\(pid) \"\(win)\"\(statePart) controls:\(controls.count) scanned:\(scanned)\(truncPart)"]
    lines.reserveCapacity(controls.count + 1)
    for c in controls {
        lines.append(c.toCompactLine())
    }
    return lines.joined(separator: "\n") + "\n"
}

final class ChromiumBundleCache: @unchecked Sendable {
    private static let exactBundles: Set<String> = [
        "com.google.chrome", "com.google.chrome.canary", "com.google.chrome.beta",
        "com.microsoft.vscode", "com.microsoft.vscodeinsiders", "com.todesktop.230313mzl4w4u92",
        "com.tinyspeck.slackmacgap", "com.hnc.discord", "com.brave.browser",
        "com.microsoft.edgemac", "company.thebrowser.browser", "com.spotify.client",
        "com.linear", "md.obsidian", "com.figma.desktop"
    ]
    private static let bundlePrefixes = ["org.chromium.", "com.electron.", "com.github.electron", "com.google.chrome."]

    private let lock = NSLock()
    private var byPath: [String: Bool] = [:]

    func isChromiumOrElectron(_ app: NSRunningApplication?) -> Bool {
        guard let app = app else { return false }
        let bid = (app.bundleIdentifier ?? "").lowercased()
        if Self.exactBundles.contains(bid) { return true }
        if Self.bundlePrefixes.contains(where: { bid.hasPrefix($0) }) { return true }
        guard let bPath = app.bundleURL?.path, !bPath.isEmpty else { return false }
        lock.lock()
        if let cached = byPath[bPath] {
            lock.unlock()
            return cached
        }
        lock.unlock()
        let fm = FileManager.default
        let fwDir = (bPath as NSString).appendingPathComponent("Contents/Frameworks")
        let detected = [
            "Electron Framework.framework",
            "Chromium Embedded Framework.framework",
            "Google Chrome Framework.framework"
        ].contains { fm.fileExists(atPath: (fwDir as NSString).appendingPathComponent($0)) }
        lock.lock()
        if byPath.count > 256 { byPath.removeAll() }
        byPath[bPath] = detected
        lock.unlock()
        return detected
    }
}

let gChromiumBundleCache = ChromiumBundleCache()

func isChromiumOrElectronApp(_ app: NSRunningApplication?) -> Bool {
    return gChromiumBundleCache.isChromiumOrElectron(app)
}

// Remember Chromium/Electron windows where hydration was already tried and remained .missing
// (e.g. native dialogs/palettes), so repeated inspect / click --inspect calls do not burn 400 ms each.
struct HydrationWindowKey: Hashable {
    let pid: pid_t
    let window: AXUIElement
}

final class HydrationAttemptCache: @unchecked Sendable {
    private let lock = NSLock()
    private var triedMissing: Set<HydrationWindowKey> = []

    func wasTriedMissing(pid: pid_t, window: AXUIElement) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return triedMissing.contains(HydrationWindowKey(pid: pid, window: window))
    }

    func markTriedMissing(pid: pid_t, window: AXUIElement) {
        lock.lock()
        if triedMissing.count > 256 { triedMissing.removeAll() }
        triedMissing.insert(HydrationWindowKey(pid: pid, window: window))
        lock.unlock()
    }

    func clear(pid: pid_t, window: AXUIElement) {
        lock.lock()
        triedMissing.remove(HydrationWindowKey(pid: pid, window: window))
        lock.unlock()
    }
}

let gHydrationAttemptCache = HydrationAttemptCache()

enum WebAreaState { case missing, empty, populated }

func webAreaState(in window: AXUIElement) -> WebAreaState {
    var queue: [AXUIElement] = [window]
    var cursor = 0
    var seen = Set<AXUIElement>()
    var sawEmpty = false
    while cursor < queue.count && cursor < 80 {
        let el = queue[cursor]
        cursor += 1
        if !seen.insert(el).inserted { continue }
        guard let attrs = fetchAttributesCF(el, splitAttrCFArray, count: 2) else { continue }
        let role = isAXValueError(attrs[0]) ? "" : stringValue(of: attrs[0])
        let kids = attrs[1] as? [AXUIElement] ?? []
        if role == "AXWebArea" {
            if !kids.isEmpty { return .populated }
            sawEmpty = true
            continue
        }
        if !kids.isEmpty && queue.count < 80 {
            queue.append(contentsOf: kids.prefix(80 - queue.count))
        }
    }
    return sawEmpty ? .empty : .missing
}

func maybeEnableEnhancedAX(_ axApp: AXUIElement, resolved: ResolvedApp, force: Bool) -> Bool {
    if !force && !isChromiumOrElectronApp(resolved.runningApp) {
        return false
    }
    let e1 = AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    let e2 = AXUIElementSetAttributeValue(axApp, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
    return e1 == .success || e2 == .success
}

struct InspectOptions {
    var allPanes = false
    var allRoles = false
    var allRows = false
    var enableAx = false
    var compact = false
    var diff = false
    var limit = 80
    var maxNodes = 4000
    var stateTtlSec = 60.0
    var query: String? = nil
}

// Shared by `inspect` and `click --inspect`. With settleMs > 0 it rescans until two consecutive scans agree.
// `window` pins the observation to one window; otherwise the app's front window (or the filter's match) is picked per scan.
func observeWindow(
    resolved: ResolvedApp,
    window pinned: AXUIElement? = nil,
    windowFilter: String?,
    options: InspectOptions,
    isDaemon: Bool,
    settleMs: Double = 0
) throws -> (dict: [String: Any], compactText: String?) {
    let t0 = nowMs()
    let axApp = AXUIElementCreateApplication(resolved.pid)
    AXUIElementSetMessagingTimeout(axApp, 1.0)
    let explicitAxEnabled = options.enableAx ? maybeEnableEnhancedAX(axApp, resolved: resolved, force: true) : false
    let queryMatcher: ((ControlInfo) -> Bool)? = try options.query.map {
        try makeMatcher(pattern: $0, idFilter: nil, roleFilter: nil)
    }
    var attemptedHydrationInCall = false

    func scanOnce() throws -> (epoch: UInt64?, window: AXUIElement, title: String, result: ScanResult) {
        let epoch = gStateStore.beginObservation(for: resolved.pid)
        let win: AXUIElement, title: String
        if let p = pinned {
            let (raw, err) = fetchSingleAttributeChecked(p, kAXTitleAttribute)
            if ![.success, .noValue, .attributeUnsupported].contains(err) { try fail("The clicked window is no longer readable (AXError \(err.rawValue))", code: 2) }
            (win, title) = (p, stringValue(of: raw))
        } else {
            (win, title) = try pickWindow(appElement: axApp, appName: resolved.name, windowFilter: windowFilter)
        }
        // Read initial webAreaState BEFORE the first scanWindow so a Chromium AXWebArea
        // populating mid-scan cannot bypass hydration and return a stale window-chrome scan.
        let isChromium = isChromiumOrElectronApp(resolved.runningApp)
        let shouldHydrate = !attemptedHydrationInCall && (explicitAxEnabled || (!options.enableAx && isChromium))
        let initialWebState: WebAreaState? = shouldHydrate ? webAreaState(in: win) : nil
        if initialWebState == .populated {
            gHydrationAttemptCache.clear(pid: resolved.pid, window: win)
        }
        var res = scanWindow(
            window: win,
            allPanes: options.allPanes,
            maxNodes: options.maxNodes,
            limit: options.limit,
            allRoles: options.allRoles,
            pruneAbove: options.allRows ? nil : kInspectPruneAbove,
            filter: queryMatcher
        )
        let chromeSubroles: Set<String> = ["AXCloseButton", "AXMinimizeButton", "AXZoomButton", "AXFullScreenButton"]
        let onlyChrome = !res.controls.isEmpty && res.controls.allSatisfy { chromeSubroles.contains($0.subrole) }
        let skipCachedMissing = !options.enableAx && initialWebState == .missing && gHydrationAttemptCache.wasTriedMissing(pid: resolved.pid, window: win)
        let emptyTriggersHydration = res.controls.isEmpty && !(queryMatcher != nil && (initialWebState == .populated || (initialWebState == .missing && res.scannedNodes > 0)))
        let needsHydration = shouldHydrate && !skipCachedMissing && (isChromium
            ? (emptyTriggersHydration || initialWebState != .populated)
            : (emptyTriggersHydration || initialWebState == .empty || onlyChrome))
        if needsHydration {
            attemptedHydrationInCall = true
            let enabledNow = explicitAxEnabled || maybeEnableEnhancedAX(axApp, resolved: resolved, force: true)
            if enabledNow {
                let beforeCount = res.controls.count
                let dl = nowMs() + 400.0
                var finalWebState = initialWebState ?? .missing
                while nowMs() < dl {
                    usleep(25_000)
                    let retryWebState = webAreaState(in: win)
                    finalWebState = retryWebState
                    if isChromium {
                        // Break on .populated and perform a single post-loop scanWindow.
                        if retryWebState == .populated { break }
                    } else {
                        let retry = scanWindow(
                            window: win,
                            allPanes: options.allPanes,
                            maxNodes: options.maxNodes,
                            limit: options.limit,
                            allRoles: options.allRoles,
                            pruneAbove: options.allRows ? nil : kInspectPruneAbove,
                            filter: queryMatcher
                        )
                        res = retry
                        if retryWebState == .populated || (!retry.controls.isEmpty && retry.controls.count > beforeCount && retryWebState != .empty) {
                            break
                        }
                    }
                }
                if isChromium {
                    res = scanWindow(
                        window: win,
                        allPanes: options.allPanes,
                        maxNodes: options.maxNodes,
                        limit: options.limit,
                        allRoles: options.allRoles,
                        pruneAbove: options.allRows ? nil : kInspectPruneAbove,
                        filter: queryMatcher
                    )
                }
                if finalWebState == .missing {
                    gHydrationAttemptCache.markTriedMissing(pid: resolved.pid, window: win)
                } else if finalWebState == .populated {
                    gHydrationAttemptCache.clear(pid: resolved.pid, window: win)
                }
            }
        }
        return (epoch, win, title, res)
    }
    func fingerprint(_ title: String, _ r: ScanResult) -> [String] {
        return [title] + r.controls.map { "\($0.role)|\($0.id)|\($0.name)|\($0.val)|\(String(describing: $0.enabled))" }
    }

    var obs = try scanOnce()
    var settled = settleMs <= 0
    while !settled && nowMs() - t0 < settleMs {
        usleep(20_000)
        let next = try scanOnce()
        settled = fingerprint(obs.title, obs.result) == fingerprint(next.title, next.result)
        obs = next
    }

    let res = obs.result
    let snaps = makeControlSnaps(res.controls)
    let procId = processIdentity(for: resolved.pid)
    let diffKey = InspectDiffKey(
        pid: resolved.pid,
        startSec: procId?.startSec ?? 0,
        startUsec: procId?.startUsec ?? 0,
        window: obs.window,
        allPanes: options.allPanes,
        allRoles: options.allRoles,
        allRows: options.allRows,
        limit: options.limit,
        maxNodes: options.maxNodes,
        query: options.query ?? ""
    )
    let diffRes: (hasBase: Bool, added: [ControlSnap], changed: [(ControlSnap, ControlSnap)], removed: [ControlSnap])?
    if options.diff {
        diffRes = gInspectDiffCache.updateAndDiff(key: diffKey, current: snaps)
    } else {
        gInspectDiffCache.storeBaseline(key: diffKey, current: snaps)
        diffRes = nil
    }

    var out: [String: Any] = [
        "ok": true,
        "app": resolved.name,
        "pid": Int(resolved.pid),
        "window": obs.title,
        "ms": Int((nowMs() - t0).rounded()),
        "scannedNodes": res.scannedNodes,
        "truncated": res.truncated || res.hitLimit || res.offscreenRows > 0,
        "hitLimit": res.hitLimit,
        "offscreenRows": res.offscreenRows,
        "readErrors": res.readErrors
    ]
    if !options.compact {
        if let d = diffRes, d.hasBase {
            out["diff"] = true
            out["changed"] = !(d.added.isEmpty && d.changed.isEmpty && d.removed.isEmpty)
            out["added"] = d.added.map { $0.toDict() }
            out["modified"] = d.changed.map { ["before": $0.0.toDict(), "after": $0.1.toDict()] }
            out["removed"] = d.removed.map { $0.toDict() }
        } else {
            if options.diff { out["diff"] = false }
            out["controls"] = res.controls.map { $0.toDict() }
        }
    }
    if settleMs > 0 { out["settled"] = settled }
    if isDaemon, let obsEp = obs.epoch, let stateRec = captureObservationState(
        pid: resolved.pid,
        appName: resolved.name,
        window: obs.window,
        expectedEpoch: obsEp,
        requireIdle: true,
        ttlSec: options.stateTtlSec
    ) {
        out["stateId"] = stateRec.id
        out["stateEpoch"] = Int(stateRec.appEpoch)
        out["stateTtlSec"] = stateRec.ttlSec
        out["frontmostPid"] = Int(stateRec.frontmostPid)
        let b = stateRec.windowBounds
        out["windowBounds"] = [
            Int(b.origin.x.rounded()),
            Int(b.origin.y.rounded()),
            Int(b.size.width.rounded()),
            Int(b.size.height.rounded())
        ]
    }
    let compactStr = options.compact ? formatCompactInspect(out, controls: snaps, diff: diffRes) : nil
    return (out, compactStr)
}

// --- Physical Input Session & Guaranteed Held-Input Cleanup ---

enum MouseButtonKind: String {
    case left
    case right

    var cgButton: CGMouseButton {
        switch self {
        case .left: return .left
        case .right: return .right
        }
    }

    var downType: CGEventType {
        switch self {
        case .left: return .leftMouseDown
        case .right: return .rightMouseDown
        }
    }

    var upType: CGEventType {
        switch self {
        case .left: return .leftMouseUp
        case .right: return .rightMouseUp
        }
    }

    var dragType: CGEventType {
        switch self {
        case .left: return .leftMouseDragged
        case .right: return .rightMouseDragged
        }
    }
}

enum ModifierKey: String, Equatable {
    case cmd
    case shift
    case alt
    case ctrl

    var keyCode: CGKeyCode {
        switch self {
        case .cmd: return 0x37   // kVK_Command
        case .shift: return 0x38 // kVK_Shift
        case .alt: return 0x3A   // kVK_Option
        case .ctrl: return 0x3B  // kVK_Control
        }
    }

    var flag: CGEventFlags {
        switch self {
        case .cmd: return .maskCommand
        case .shift: return .maskShift
        case .alt: return .maskAlternate
        case .ctrl: return .maskControl
        }
    }

    static func parse(_ token: String) -> ModifierKey? {
        switch token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "cmd", "command", "meta", "super": return .cmd
        case "shift": return .shift
        case "alt", "opt", "option": return .alt
        case "ctrl", "control": return .ctrl
        default: return nil
        }
    }
}

let namedKeyCodes: [String: CGKeyCode] = [
    "a": 0x00, "s": 0x01, "d": 0x02, "f": 0x03, "h": 0x04, "g": 0x05, "z": 0x06, "x": 0x07,
    "c": 0x08, "v": 0x09, "b": 0x0B, "q": 0x0C, "w": 0x0D, "e": 0x0E, "r": 0x0F, "y": 0x10,
    "t": 0x11, "1": 0x12, "2": 0x13, "3": 0x14, "4": 0x15, "6": 0x16, "5": 0x17, "=": 0x18,
    "equal": 0x18, "9": 0x19, "7": 0x1A, "-": 0x1B, "minus": 0x1B, "8": 0x1C, "0": 0x1D,
    "]": 0x1E, "o": 0x1F, "u": 0x20, "[": 0x21, "i": 0x22, "p": 0x23, "return": 0x24, "enter": 0x24,
    "l": 0x25, "j": 0x26, "'": 0x27, "k": 0x28, ";": 0x29, "\\": 0x2A, ",": 0x2B, "/": 0x2C,
    "n": 0x2D, "m": 0x2E, ".": 0x2F, "tab": 0x30, "space": 0x31, "`": 0x32, "delete": 0x33,
    "backspace": 0x33, "escape": 0x35, "esc": 0x35, "f1": 0x7A, "f2": 0x78, "f3": 0x63,
    "f4": 0x76, "f5": 0x60, "f6": 0x61, "f7": 0x62, "f8": 0x64, "f9": 0x65, "f10": 0x6D,
    "f11": 0x67, "f12": 0x6F, "home": 0x73, "pageup": 0x74, "forwarddelete": 0x75, "fwddelete": 0x75,
    "end": 0x77, "pagedown": 0x79, "left": 0x7B, "right": 0x7C, "down": 0x7D, "up": 0x7E
]

func parseModifiersList(_ raw: String) throws -> [ModifierKey] {
    let parts = raw.split { $0 == "," || $0 == "+" }
    guard !parts.isEmpty else {
        try fail("Empty --modifiers list", code: 1)
    }
    var out: [ModifierKey] = []
    for p in parts {
        let tok = String(p)
        guard let mod = ModifierKey.parse(tok) else {
            try fail("Unknown modifier '\(tok)'. Allowed: cmd, shift, alt, ctrl", code: 1)
        }
        if !out.contains(mod) { out.append(mod) }
    }
    return out
}

func parseHotkeySpec(_ raw: String) throws -> (modifiers: [ModifierKey], keyName: String, keyCode: CGKeyCode) {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
        try fail("Empty hotkey specification", code: 1)
    }
    let parts = trimmed.split(separator: "+", omittingEmptySubsequences: false).map { String($0).lowercased() }
    if parts.contains(where: { $0.isEmpty }) {
        try fail("Invalid hotkey '\(raw)': empty token", code: 1)
    }
    guard let last = parts.last else {
        try fail("Invalid hotkey '\(raw)'", code: 1)
    }
    guard let keyCode = namedKeyCodes[last] else {
        if ModifierKey.parse(last) != nil {
            try fail("Invalid hotkey '\(raw)': missing non-modifier key", code: 1)
        }
        try fail("Unknown key '\(last)' in hotkey '\(raw)'", code: 1)
    }
    var mods: [ModifierKey] = []
    for tok in parts.dropLast() {
        guard let mod = ModifierKey.parse(tok) else {
            try fail("Unknown modifier '\(tok)' in hotkey '\(raw)'", code: 1)
        }
        if !mods.contains(mod) { mods.append(mod) }
    }
    return (mods, last, keyCode)
}

func parseTimeoutSec(_ raw: String, defaultMax: Double = 300.0) throws -> Double {
    guard let v = Double(raw), v.isFinite, v >= 0.01, v <= defaultMax else {
        try fail("Invalid --timeout '\(raw)' (expected 0.01..\(Int(defaultMax)) seconds)", code: 1)
    }
    return v
}

func parseStateTtlSec(_ raw: String) throws -> Double {
    guard let v = Double(raw), v.isFinite, v >= 0.05, v <= 300.0 else {
        try fail("Invalid --state-ttl '\(raw)' (expected 0.05..300 seconds)", code: 1)
    }
    return v
}

func isValidCoord(_ v: Double) -> Bool {
    return v.isFinite && abs(v) <= 1_000_000.0
}

let arrowKeyCodes: Set<CGKeyCode> = [0x7B, 0x7C, 0x7D, 0x7E]
let fnKeyCodes: Set<CGKeyCode> = [
    0x7A, 0x78, 0x63, 0x76, 0x60, 0x61, 0x62, 0x64, 0x65, 0x6D, 0x67, 0x6F, // F1-F12
    0x73, 0x74, 0x75, 0x77, 0x79 // Home, PageUp, ForwardDelete, End, PageDown
]

func keyEventFlags(for keyCode: CGKeyCode, base: CGEventFlags) -> CGEventFlags {
    var flags = base
    if arrowKeyCodes.contains(keyCode) {
        flags.insert(.maskSecondaryFn)
        flags.insert(.maskNumericPad)
    } else if fnKeyCodes.contains(keyCode) {
        flags.insert(.maskSecondaryFn)
    }
    return flags
}

// Pre-allocated non-throwing release action prepared BEFORE posting a corresponding
// down event, eliminating CGEvent allocation failure during cleanup by construction.
typealias PreparedMouseRelease = (_ point: CGPoint, _ clickState: Int64, _ flags: CGEventFlags) -> Void
typealias PreparedKeyRelease = (_ flags: CGEventFlags) -> Void

protocol InputEventSink: AnyObject {
    var recordedEvents: [String] { get }
    func postMouseMove(to point: CGPoint, flags: CGEventFlags) throws
    func postMouseDown(_ button: MouseButtonKind, at point: CGPoint, clickState: Int64, flags: CGEventFlags) throws -> PreparedMouseRelease
    func postMouseDrag(_ button: MouseButtonKind, to point: CGPoint, flags: CGEventFlags) throws
    func postKeyDown(keyCode: CGKeyCode, name: String, flags: CGEventFlags) throws -> PreparedKeyRelease
    func postUnicode(units: [UniChar], flags: CGEventFlags) throws
    func currentCursorLocation(fallback: CGPoint) -> CGPoint
}

final class QuartzEventSink: InputEventSink {
    var recordedEvents: [String] { [] }

    func postMouseMove(to point: CGPoint, flags: CGEventFlags) throws {
        guard let ev = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) else {
            try fail("CGEventCreateMouseEvent failed for mouseMove", code: 3)
        }
        if !flags.isEmpty { ev.flags = flags }
        ev.post(tap: .cghidEventTap)
    }

    func postMouseDown(_ button: MouseButtonKind, at point: CGPoint, clickState: Int64, flags: CGEventFlags) throws -> PreparedMouseRelease {
        guard let dn = CGEvent(mouseEventSource: nil, mouseType: button.downType, mouseCursorPosition: point, mouseButton: button.cgButton),
              let up = CGEvent(mouseEventSource: nil, mouseType: button.upType, mouseCursorPosition: point, mouseButton: button.cgButton) else {
            try fail("CGEventCreateMouseEvent failed for \(button.rawValue) down/up", code: 3)
        }
        dn.setIntegerValueField(.mouseEventClickState, value: clickState)
        if !flags.isEmpty { dn.flags = flags }
        dn.post(tap: .cghidEventTap)
        return { releasePoint, releaseClickState, releaseFlags in
            up.location = releasePoint
            up.setIntegerValueField(.mouseEventClickState, value: releaseClickState)
            up.flags = releaseFlags
            up.post(tap: .cghidEventTap)
        }
    }

    func postMouseDrag(_ button: MouseButtonKind, to point: CGPoint, flags: CGEventFlags) throws {
        guard let ev = CGEvent(mouseEventSource: nil, mouseType: button.dragType, mouseCursorPosition: point, mouseButton: button.cgButton) else {
            try fail("CGEventCreateMouseEvent failed for \(button.rawValue) drag", code: 3)
        }
        if !flags.isEmpty { ev.flags = flags }
        ev.post(tap: .cghidEventTap)
    }

    func postKeyDown(keyCode: CGKeyCode, name: String, flags: CGEventFlags) throws -> PreparedKeyRelease {
        guard let dn = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: false) else {
            try fail("CGEventCreateKeyboardEvent failed for \(name) down/up", code: 3)
        }
        dn.flags = keyEventFlags(for: keyCode, base: flags)
        dn.post(tap: .cghidEventTap)
        return { releaseFlags in
            up.flags = keyEventFlags(for: keyCode, base: releaseFlags)
            up.post(tap: .cghidEventTap)
        }
    }

    func postUnicode(units: [UniChar], flags: CGEventFlags) throws {
        var mutable = units
        guard let dn = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else {
            try fail("CGEventCreateKeyboardEvent failed for type", code: 3)
        }
        dn.keyboardSetUnicodeString(stringLength: mutable.count, unicodeString: &mutable)
        up.keyboardSetUnicodeString(stringLength: mutable.count, unicodeString: &mutable)
        if !flags.isEmpty {
            dn.flags = flags
            up.flags = flags
        }
        dn.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    func currentCursorLocation(fallback: CGPoint) -> CGPoint {
        return CGEvent(source: nil)?.location ?? fallback
    }
}

final class RecordingDryRunSink: InputEventSink {
    private(set) var recordedEvents: [String] = []
    private var cursor: CGPoint = .zero

    private func fmtPt(_ p: CGPoint) -> String {
        "\(Int(p.x.rounded())),\(Int(p.y.rounded()))"
    }

    func postMouseMove(to point: CGPoint, flags: CGEventFlags) throws {
        cursor = point
        recordedEvents.append("mouse_move:\(fmtPt(point))")
    }

    func postMouseDown(_ button: MouseButtonKind, at point: CGPoint, clickState: Int64, flags: CGEventFlags) throws -> PreparedMouseRelease {
        cursor = point
        recordedEvents.append("mouse_down:\(button.rawValue)@\(fmtPt(point))")
        return { [weak self] releasePoint, _, _ in
            guard let self = self else { return }
            self.cursor = releasePoint
            self.recordedEvents.append("mouse_up:\(button.rawValue)@\(self.fmtPt(releasePoint))")
        }
    }

    func postMouseDrag(_ button: MouseButtonKind, to point: CGPoint, flags: CGEventFlags) throws {
        cursor = point
        recordedEvents.append("mouse_drag:\(button.rawValue)@\(fmtPt(point))")
    }

    func postKeyDown(keyCode: CGKeyCode, name: String, flags: CGEventFlags) throws -> PreparedKeyRelease {
        let prefix = ModifierKey.parse(name) != nil ? "modifier" : "key"
        recordedEvents.append("\(prefix)_down:\(name)")
        return { [weak self] _ in
            self?.recordedEvents.append("\(prefix)_up:\(name)")
        }
    }

    func postUnicode(units: [UniChar], flags: CGEventFlags) throws {
        let s = String(utf16CodeUnits: units, count: units.count)
        recordedEvents.append("unicode:\(s)")
    }

    func currentCursorLocation(fallback: CGPoint) -> CGPoint {
        return cursor
    }
}

struct InputAbortError: Error {
    let reason: String
    let errorCode: String
    let exitCode: Int32
    let message: String
}

struct CleanupReport {
    let reason: String
    let releasedMouseButtons: [String]
    let releasedKeys: [String]
    let releasedModifiers: [String]
    let unwoundOrder: [String]

    var unwoundCount: Int {
        releasedMouseButtons.count + releasedKeys.count + releasedModifiers.count
    }

    func toDict() -> [String: Any] {
        var d: [String: Any] = [
            "unwound": unwoundCount,
            "mouseButtons": releasedMouseButtons,
            "keys": releasedKeys,
            "modifiers": releasedModifiers
        ]
        if !reason.isEmpty { d["reason"] = reason }
        if !unwoundOrder.isEmpty { d["order"] = unwoundOrder }
        return d
    }
}

final class PhysicalInputSession {
    private let sink: InputEventSink
    private let deadlineMs: Double
    private let cancelCheck: () -> String?
    private let dryRun: Bool
    private let onFirstMutation: (() -> UInt64?)?
    private var heldButtons: [(button: MouseButtonKind, release: PreparedMouseRelease)] = []
    private var heldKeys: [(name: String, keyCode: CGKeyCode, release: PreparedKeyRelease)] = []
    private var heldModifiers: [(mod: ModifierKey, release: PreparedKeyRelease)] = []
    private var lastPoint: CGPoint = .zero
    private var didCleanup = false
    private(set) var didDispatch = false
    private(set) var mutatedEpoch: UInt64? = nil

    init(
        sink: InputEventSink,
        deadlineMs: Double,
        dryRun: Bool,
        cancelCheck: @escaping () -> String?,
        onFirstMutation: (() -> UInt64?)? = nil
    ) {
        self.sink = sink
        self.deadlineMs = deadlineMs
        self.dryRun = dryRun
        self.cancelCheck = cancelCheck
        self.onFirstMutation = onFirstMutation
    }

    var recordedEvents: [String] { sink.recordedEvents }

    private func noteFirstMutation() {
        if !didDispatch {
            didDispatch = true
            if !dryRun {
                mutatedEpoch = onFirstMutation?()
            }
        }
    }

    private func currentFlags() -> CGEventFlags {
        var flags: CGEventFlags = []
        for entry in heldModifiers { flags.insert(entry.mod.flag) }
        return flags
    }

    func checkActive() throws {
        if let reason = cancelCheck() {
            let code: Int32 = (reason == "signal") ? 130 : 2
            throw InputAbortError(
                reason: reason,
                errorCode: "input_\(reason)",
                exitCode: code,
                message: "Physical input aborted (\(reason)); held inputs released"
            )
        }
        if nowMs() >= deadlineMs {
            throw InputAbortError(
                reason: "timeout",
                errorCode: "input_timeout",
                exitCode: 2,
                message: "Physical input timed out; held inputs released"
            )
        }
    }

    func sleepInterruptible(microseconds: UInt32) throws {
        let targetEnd = nowMs() + Double(microseconds) / 1000.0
        try checkActive()
        while true {
            let remMs = targetEnd - nowMs()
            if remMs <= 0 { break }
            let sliceMs = min(remMs, 5.0)
            usleep(useconds_t(max(500.0, sliceMs * 1000.0)))
            try checkActive()
        }
    }

    func modifierDown(_ mod: ModifierKey) throws {
        try checkActive()
        guard !heldModifiers.contains(where: { $0.mod == mod }) else { return }
        var nextFlags = currentFlags()
        nextFlags.insert(mod.flag)
        noteFirstMutation()
        let release = try sink.postKeyDown(keyCode: mod.keyCode, name: mod.rawValue, flags: nextFlags)
        heldModifiers.append((mod: mod, release: release))
    }

    func modifierUp(_ mod: ModifierKey) {
        guard let idx = heldModifiers.lastIndex(where: { $0.mod == mod }) else { return }
        var remaining: CGEventFlags = []
        for (i, entry) in heldModifiers.enumerated() where i != idx { remaining.insert(entry.mod.flag) }
        heldModifiers[idx].release(remaining)
        heldModifiers.remove(at: idx)
    }

    func keyDown(name: String, keyCode: CGKeyCode) throws {
        try checkActive()
        noteFirstMutation()
        let release = try sink.postKeyDown(keyCode: keyCode, name: name, flags: currentFlags())
        heldKeys.append((name: name, keyCode: keyCode, release: release))
    }

    func keyUp(name: String, keyCode: CGKeyCode) {
        guard let idx = heldKeys.lastIndex(where: { $0.keyCode == keyCode }) else { return }
        heldKeys[idx].release(currentFlags())
        heldKeys.remove(at: idx)
    }

    func mouseMove(to point: CGPoint) throws {
        try checkActive()
        noteFirstMutation()
        try sink.postMouseMove(to: point, flags: currentFlags())
        lastPoint = point
    }

    func mouseDown(_ button: MouseButtonKind, at point: CGPoint, clickState: Int64 = 1) throws {
        try checkActive()
        noteFirstMutation()
        let release = try sink.postMouseDown(button, at: point, clickState: clickState, flags: currentFlags())
        lastPoint = point
        heldButtons.append((button: button, release: release))
    }

    func mouseUp(_ button: MouseButtonKind, at point: CGPoint, clickState: Int64 = 1) {
        guard let idx = heldButtons.lastIndex(where: { $0.button == button }) else { return }
        heldButtons[idx].release(point, clickState, currentFlags())
        lastPoint = point
        heldButtons.remove(at: idx)
    }

    func mouseDrag(_ button: MouseButtonKind, to point: CGPoint) throws {
        try checkActive()
        noteFirstMutation()
        try sink.postMouseDrag(button, to: point, flags: currentFlags())
        lastPoint = point
    }

    func typeUnicode(_ units: [UniChar]) throws {
        try checkActive()
        noteFirstMutation()
        try sink.postUnicode(units: units, flags: currentFlags())
    }

    // Guaranteed deterministic cleanup order using pre-allocated release events:
    // 1. Mouse buttons (reverse order)
    // 2. Non-modifier keys (reverse order)
    // 3. Modifiers (reverse acquisition order)
    @discardableResult
    func cleanup(reason: String = "") -> CleanupReport {
        if didCleanup {
            return CleanupReport(reason: reason, releasedMouseButtons: [], releasedKeys: [], releasedModifiers: [], unwoundOrder: [])
        }
        didCleanup = true
        var relButtons: [String] = []
        var relKeys: [String] = []
        var relMods: [String] = []
        var order: [String] = []

        // 1. Mouse buttons
        let releasePt = sink.currentCursorLocation(fallback: lastPoint)
        for entry in heldButtons.reversed() {
            entry.release(releasePt, 1, currentFlags())
            relButtons.append(entry.button.rawValue)
            order.append("mouse_up:\(entry.button.rawValue)")
        }
        heldButtons.removeAll()

        // 2. Non-modifier keys
        for entry in heldKeys.reversed() {
            entry.release(currentFlags())
            relKeys.append(entry.name)
            order.append("key_up:\(entry.name)")
        }
        heldKeys.removeAll()

        // 3. Modifiers in reverse acquisition order
        while let entry = heldModifiers.popLast() {
            entry.release(currentFlags())
            relMods.append(entry.mod.rawValue)
            order.append("modifier_up:\(entry.mod.rawValue)")
        }

        let report = CleanupReport(
            reason: reason,
            releasedMouseButtons: relButtons,
            releasedKeys: relKeys,
            releasedModifiers: relMods,
            unwoundOrder: order
        )
        if report.unwoundCount > 0 {
            gState.recordCleanup(report, dryRun: dryRun)
        }
        return report
    }
}

func makeCancelCheck(isDaemon: Bool, clientFd: Int32) -> () -> String? {
    return {
        gState.lock.lock()
        let ex = gState.shouldExit
        let sig = gState.oneshotSignalReason
        gState.lock.unlock()
        if let r = sig { return r }
        if ex { return "daemon_shutdown" }
        if isDaemon && isPeerDisconnected(clientFd) { return "client_disconnected" }
        return nil
    }
}

func runPhysicalInput(
    dryRun: Bool,
    timeoutSec: Double,
    stateId: String?,
    target: StateBoundTarget,
    expectFocusOnSuccess: Bool = false,
    isDaemon: Bool,
    cancelCheck: @escaping () -> String?,
    beforeBody: (() -> Void)? = nil,
    afterCleanup: (() -> Void)? = nil,
    body: (PhysicalInputSession) throws -> Void
) throws -> (cleanup: CleanupReport, events: [String], successorStateId: Any?) {
    // Compute absolute deadline BEFORE waiting on OS or PID locks.
    let deadlineMs = nowMs() + timeoutSec * 1000.0
    do {
        return try withOsInputLock(deadlineMs: deadlineMs, cancelCheck: cancelCheck) {
            let lockPids: [pid_t]
            if let sid = stateId, let pid = gStateStore.peekPid(for: sid) {
                lockPids = [pid]
            } else if dryRun && stateId == nil {
                // Skip external app lookups and PID locking for unbound dry-runs (OS lock still guards queueing).
                lockPids = []
            } else if case .semantic(let expectedPid, _, _) = target {
                // C10/G15/N1: Always lock & epoch-bump the targeted app PID for semantic --app physical actions.
                lockPids = expectedPid > 0 ? [expectedPid] : []
            } else if case .pointer(let points) = target {
                var found = windowOwnerPidsAtPoints(points)
                if found.isEmpty {
                    let fp = currentFocusedPid()
                    if fp > 0 { found.append(fp) }
                }
                lockPids = found
            } else {
                let fp = currentFocusedPid()
                lockPids = fp > 0 ? [fp] : []
            }

            func executeInner() throws -> (cleanup: CleanupReport, events: [String], successorStateId: Any?) {
                let validated: AxStateRecord? = try stateId.map {
                    try validateStateBound($0, target: target, isDaemon: isDaemon)
                }
                let epochPids: [pid_t]
                if let rec = validated {
                    epochPids = [rec.pid]
                } else {
                    epochPids = lockPids
                }
                let sink: InputEventSink = dryRun ? RecordingDryRunSink() : QuartzEventSink()
                let session = PhysicalInputSession(
                    sink: sink,
                    deadlineMs: deadlineMs,
                    dryRun: dryRun,
                    cancelCheck: cancelCheck,
                    onFirstMutation: {
                        var primaryEpoch: UInt64? = nil
                        for pid in epochPids where pid > 0 {
                            let ep = gStateStore.bumpEpoch(for: pid)
                            if primaryEpoch == nil || pid == validated?.pid {
                                primaryEpoch = ep
                            }
                        }
                        return primaryEpoch
                    }
                )
                gState.beginPhysicalInput()
                defer { gState.endPhysicalInput() }
                beforeBody?()
                do {
                    try body(session)
                    let report = session.cleanup(reason: "normal")
                    // C13/G5/G16/N2: Run focus/cursor restore strictly AFTER cleanup() and BEFORE successor stateId capture, inside OS lock.
                    afterCleanup?()
                    var nextStateId: Any? = nil
                    if !dryRun, let rec = validated, let ep = session.mutatedEpoch {
                        nextStateId = captureSuccessorStateId(
                            from: rec,
                            expectedEpoch: ep,
                            expectFocusedPid: expectFocusOnSuccess ? rec.pid : nil,
                            waitForSettle: true
                        )
                    }
                    return (report, session.recordedEvents, nextStateId)
                } catch let abort as InputAbortError {
                    let report = session.cleanup(reason: abort.reason)
                    afterCleanup?()
                    var extra: [String: Any] = ["cleanup": report.toDict()]
                    if dryRun { extra["events"] = session.recordedEvents }
                    try fail(abort.message, code: abort.exitCode, errorCode: abort.errorCode, extra: extra)
                } catch let ret as AxReturn {
                    let report = session.cleanup(reason: "error")
                    afterCleanup?()
                    if report.unwoundCount > 0 {
                        // C14/G17: Preserve original structured error (e.g. SUBMIT_GUARD / OCCLUDED / WINDOW_MOVED) when attaching cleanup report.
                        if let errData = ret.stderr.data(using: .utf8),
                           var obj = (try? JSONSerialization.jsonObject(with: errData)) as? [String: Any] {
                            obj["cleanup"] = report.toDict()
                            if dryRun { obj["events"] = session.recordedEvents }
                            throw AxReturn(code: ret.code, stdout: ret.stdout, stderr: jsonString(obj, pretty: false) + "\n")
                        }
                        var extra: [String: Any] = ["cleanup": report.toDict()]
                        if dryRun { extra["events"] = session.recordedEvents }
                        try fail("Physical input failed; held inputs released", code: ret.code, errorCode: "input_error", extra: extra)
                    }
                    throw ret
                } catch {
                    let report = session.cleanup(reason: "error")
                    afterCleanup?()
                    var extra: [String: Any] = ["cleanup": report.toDict()]
                    if dryRun { extra["events"] = session.recordedEvents }
                    try fail("Physical input error: \(error.localizedDescription)", code: 3, errorCode: "input_error", extra: extra)
                }
            }

            if !lockPids.isEmpty {
                return try gStateStore.withPidMutationLocks(lockPids, deadlineMs: deadlineMs, cancelCheck: cancelCheck) {
                    try executeInner()
                }
            }
            return try executeInner()
        }
    } catch let abort as InputAbortError {
        let emptyReport = CleanupReport(reason: abort.reason, releasedMouseButtons: [], releasedKeys: [], releasedModifiers: [], unwoundOrder: [])
        try fail(abort.message, code: abort.exitCode, errorCode: abort.errorCode, extra: ["cleanup": emptyReport.toDict()])
    }
}

func isPeerDisconnected(_ fd: Int32) -> Bool {
    guard fd >= 0 else { return false }
    var pfd = pollfd(fd: fd, events: Int16(POLLIN | POLLHUP | POLLERR), revents: 0)
    let rc = poll(&pfd, 1, 0)
    if rc <= 0 { return false }
    if (pfd.revents & Int16(POLLHUP | POLLERR | POLLNVAL)) != 0 {
        return true
    }
    if (pfd.revents & Int16(POLLIN)) != 0 {
        var b: UInt8 = 0
        let n = recv(fd, &b, 1, MSG_PEEK | MSG_DONTWAIT)
        if n == 0 { return true }
        if n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR { return true }
    }
    return false
}

// --- Thread-safe Daemon Lifecycle State ---

final class DaemonState: @unchecked Sendable {
    let lock = NSLock()
    var shouldExit = false
    var oneshotSignalReason: String? = nil
    var requests = 0
    var inFlight = 0
    var startedAt = ProcessInfo.processInfo.systemUptime
    var lastActivity = ProcessInfo.processInfo.systemUptime
    var socketPath = ""
    var versionStamp = ""
    var stopWriteFd: Int32 = -1
    var inputCleanupCount = 0
    var activePhysicalInputs = 0
    var lastCleanupSummary: [String: Any]? = nil

    func signalStop() {
        lock.lock()
        shouldExit = true
        let wfd = stopWriteFd
        lock.unlock()
        if wfd >= 0 {
            var b: UInt8 = 1
            _ = Darwin.write(wfd, &b, 1)
        }
    }

    func markOneshotSignal(_ reason: String) -> Int {
        lock.lock()
        oneshotSignalReason = reason
        let active = activePhysicalInputs
        lock.unlock()
        return active
    }

    func beginPhysicalInput() {
        lock.lock()
        activePhysicalInputs += 1
        lock.unlock()
    }

    func endPhysicalInput() {
        lock.lock()
        activePhysicalInputs = max(0, activePhysicalInputs - 1)
        lock.unlock()
    }

    func recordCleanup(_ report: CleanupReport, dryRun: Bool) {
        lock.lock()
        inputCleanupCount += 1
        var summary = report.toDict()
        summary["dryRun"] = dryRun
        lastCleanupSummary = summary
        lock.unlock()
    }
}

let gState = DaemonState()

func processRssKb() -> Int {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
    let kr: kern_return_t = withUnsafeMutablePointer(to: &info) { ptr in
        ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { iptr in
            task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), iptr, &count)
        }
    }
    return kr == KERN_SUCCESS ? Int(info.resident_size / 1024) : 0
}

func processOpenFdCount() -> Int {
    guard let dir = opendir("/dev/fd") else { return -1 }
    defer { closedir(dir) }
    var n = 0
    while let ent = readdir(dir) {
        let c0 = ent.pointee.d_name.0
        if c0 == Int8(UInt8(ascii: ".")) {
            let c1 = ent.pointee.d_name.1
            if c1 == 0 || (c1 == Int8(UInt8(ascii: ".")) && ent.pointee.d_name.2 == 0) { continue }
        }
        n += 1
    }
    return max(0, n - 1) // exclude dir fd itself
}

let axSubmitGuardRe: NSRegularExpression = {
    // Full parity with src/safari-runtime.js SUBMIT_GUARD_RE plus native destructive verbs (erase/wipe/reset/avsluta).
    let pattern = #"(?:^|[^\p{L}\p{N}_])(submit|send(\s+application)?|apply\s+now|confirm|pay|purchase|checkout|check\s+out|place\s+(your\s+)?order|complete\s+(your\s+)?order|(make|complete)\s+(your\s+)?payment|order(\s+now)?|buy(\s+now)?|transfer(\s+funds)?|withdraw(\s+funds)?|publish|subscribe|unsubscribe|cancel\s+subscription|close\s+account|deactivate|delete|remove|destroy|erase|wipe|reset|bekräfta|skicka(\s+in)?|betala|(lägg|slutför|genomför)\s+(din\s+|ditt\s+)?(köp(et)?|beställning(en)?|betalning(en)?)|beställ|till\s+kassan|lägg\s+order|överför|publicera|prenumerera|radera|ta\s+bort|köp|avsluta)(?=$|[^\p{L}\p{N}_])"#
    return try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
}()

let axInvisibleRe: NSRegularExpression = {
    return try! NSRegularExpression(pattern: "[\u{00AD}\u{034F}\u{115F}\u{1160}\u{17B4}\u{17B5}\u{180E}\u{200B}-\u{200F}\u{202A}-\u{202E}\u{2060}-\u{206F}\u{3164}\u{FE00}-\u{FE0F}\u{FEFF}\u{FFA0}]", options: [])
}()

func axIsDestructiveLabel(_ raw: String) -> Bool {
    let nfkc = raw.precomposedStringWithCompatibilityMapping
    let r0 = NSRange(nfkc.startIndex..., in: nfkc)
    if axSubmitGuardRe.firstMatch(in: nfkc, options: [], range: r0) != nil { return true }
    let stripped = axInvisibleRe.stringByReplacingMatches(in: nfkc, options: [], range: r0, withTemplate: "").precomposedStringWithCompatibilityMapping
    if stripped == nfkc { return false }
    let r1 = NSRange(stripped.startIndex..., in: stripped)
    return axSubmitGuardRe.firstMatch(in: stripped, options: [], range: r1) != nil
}

struct OcrHit {
    let text: String
    let lineText: String
    let confidence: Double
    let x: Double
    let y: Double
    let w: Double
    let h: Double
    let frame: CGRect
    let candidate: VNRecognizedText?
    var cx: Double { x + w / 2.0 }
    var cy: Double { y + h / 2.0 }

    private static func isWordChar(_ ch: Character) -> Bool {
        return ch.isLetter || ch.isNumber || ch == "_"
    }

    // C16/G4/N1 + C17/G25/N2 + C33: Emit one refined hit per non-overlapping occurrence in the Vision observation,
    // preserving full `lineText` for SUBMIT_GUARD, tracking whole-word boundaries and unresolved partial occurrences.
    func refinedMatches(for queryLower: String) -> (matches: [(hit: OcrHit, wholeWord: Bool)], unresolvedWhole: Int, unresolvedSub: Int) {
        guard let cand = candidate else {
            return ([(self, true)], 0, 0)
        }
        let raw = cand.string
        var results: [(OcrHit, Bool)] = []
        var unresolvedWhole = 0
        var unresolvedSub = 0
        var cursor = raw.startIndex
        while cursor < raw.endIndex,
              let range = raw.range(of: queryLower, options: [.caseInsensitive], range: cursor..<raw.endIndex) {
            let beforeOk = (range.lowerBound == raw.startIndex) || !OcrHit.isWordChar(raw[raw.index(before: range.lowerBound)])
            let afterOk = (range.upperBound == raw.endIndex) || !OcrHit.isWordChar(raw[range.upperBound])
            let whole = beforeOk && afterOk
            let isFullLine = (range.lowerBound == raw.startIndex && range.upperBound == raw.endIndex)
            if let subObs = try? cand.boundingBox(for: range) {
                let box = subObs.boundingBox
                if box.width > 0.0001 && box.height > 0.0001 {
                    let nx = Double(frame.origin.x) + Double(box.origin.x) * Double(frame.size.width)
                    let ny = Double(frame.origin.y) + (1.0 - Double(box.origin.y) - Double(box.size.height)) * Double(frame.size.height)
                    let nw = Double(box.size.width) * Double(frame.size.width)
                    let nh = Double(box.size.height) * Double(frame.size.height)
                    let hit = OcrHit(text: String(raw[range]), lineText: lineText, confidence: confidence, x: nx, y: ny, w: nw, h: nh, frame: frame, candidate: cand)
                    results.append((hit, whole))
                } else if isFullLine {
                    results.append((self, true))
                } else {
                    if whole { unresolvedWhole += 1 } else { unresolvedSub += 1 }
                }
            } else if isFullLine {
                results.append((self, true))
            } else {
                if whole { unresolvedWhole += 1 } else { unresolvedSub += 1 }
            }
            cursor = range.upperBound
        }
        return (results, unresolvedWhole, unresolvedSub)
    }

    func toDict(exact: Bool? = nil) -> [String: Any] {
        var d: [String: Any] = [
            "text": text,
            "confidence": (confidence * 1000.0).rounded() / 1000.0,
            "x": (x * 10.0).rounded() / 10.0,
            "y": (y * 10.0).rounded() / 10.0,
            "w": (w * 10.0).rounded() / 10.0,
            "h": (h * 10.0).rounded() / 10.0,
            "cx": (cx * 10.0).rounded() / 10.0,
            "cy": (cy * 10.0).rounded() / 10.0
        ]
        if lineText != text { d["lineText"] = lineText }
        if let ex = exact { d["exact"] = ex }
        return d
    }
}

func readAxFieldChecked(_ element: AXUIElement, field: String) -> (field: String, value: String, error: AXError) {
    if field != "auto" {
        let (rawVal, axErr) = fetchSingleAttributeChecked(element, field)
        if axErr != .success && axErr != .noValue {
            return (field, "", axErr)
        }
        return (field, stringValue(of: rawVal), .success)
    }
    var lastHardErr: AXError? = nil
    for cand in [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute] {
        let (rv, ae) = fetchSingleAttributeChecked(element, cand)
        if ae == .success {
            let s = stringValue(of: rv)
            if !s.isEmpty { return (cand, s, .success) }
        } else if ae != .noValue && ae != .attributeUnsupported {
            lastHardErr = ae
        }
    }
    if let err = lastHardErr {
        return ("auto", "", err)
    }
    return ("auto", "", .success)
}

func runVisionOCR(image: CGImage, frame: CGRect, fast: Bool, minConfidence: Double, allowFastFallback: Bool = true) throws -> [OcrHit] {
    func performOCR(cpuOnly: Bool, fastLevel: Bool, primaryError: Error? = nil) throws -> [VNRecognizedTextObservation] {
        return try autoreleasepool {
            var recognized: [VNRecognizedTextObservation] = []
            var reqErr: Error? = nil
            let req = VNRecognizeTextRequest { request, error in
                if let e = error { reqErr = e; return }
                recognized = (request.results as? [VNRecognizedTextObservation]) ?? []
            }
            req.recognitionLevel = fastLevel ? .fast : .accurate
            req.usesLanguageCorrection = !fastLevel
            if cpuOnly {
                if #available(macOS 14.0, *) {
                    var boundCpu = false
                    if let stages = try? req.supportedComputeStageDevices {
                        for (stage, devs) in stages {
                            if let cpuDev = devs.first(where: { if case .cpu = $0 { return true }; return false }) {
                                req.setComputeDevice(cpuDev, for: stage)
                                boundCpu = true
                            }
                        }
                    }
                    if !boundCpu, let orig = primaryError { throw orig }
                } else {
                    req.usesCPUOnly = true
                }
            }
            let handler = VNImageRequestHandler(cgImage: image, options: [:])
            try handler.perform([req])
            if let e = reqErr { throw e }
            return recognized
        }
    }

    // C3/G2/G6/G33: Check structured NSError domains (VNErrorDomain, CoreRecognition, TextRecognition, Metal/Espresso/ANE)
    // across the underlying-error chain before retrying on CPU (no free-text description matching).
    func isVisionComputeRetryable(_ err: Error) -> Bool {
        var cur: NSError? = err as NSError
        for _ in 0..<6 {
            guard let e = cur else { break }
            let d = e.domain
            if d == VNErrorDomain
                || d == "TextRecognition.CRImageReaderError"
                || d.hasPrefix("com.apple.Vision")
                || d.hasPrefix("com.apple.TextRecognition")
                || d.hasPrefix("com.apple.CoreRecognition")
                || d.hasPrefix("com.apple.espresso")
                || d.hasPrefix("MTL")
                || d.contains("Metal")
                || d.contains("ANE")
                || d.contains("Espresso")
                || d.contains("CRImageReader") {
                return true
            }
            cur = e.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    // G33/N-R5-2/soak-CRImageReader: 3-tier recovery for transient Vision/ANE failures during long-running daemon sessions:
    // 1) Requested level (fast path) inside autoreleasepool
    // 2) CPU compute device after 150ms settle
    // 3) CPU + .fast recognizer after 150ms settle if .accurate CRImageReader still fails (disabled for fail-closed guards)
    let recognized: [VNRecognizedTextObservation]
    do {
        recognized = try performOCR(cpuOnly: false, fastLevel: fast)
    } catch let firstErr {
        guard isVisionComputeRetryable(firstErr) else { throw firstErr }
        usleep(150_000)
        do {
            recognized = try performOCR(cpuOnly: true, fastLevel: fast, primaryError: firstErr)
        } catch let secondErr {
            guard allowFastFallback && !fast && isVisionComputeRetryable(secondErr) else { throw secondErr }
            usleep(150_000)
            recognized = try performOCR(cpuOnly: true, fastLevel: true, primaryError: firstErr)
        }
    }

    var hits: [OcrHit] = []
    hits.reserveCapacity(recognized.count)
    for obs in recognized {
        guard let top = obs.topCandidates(1).first else { continue }
        let conf = Double(top.confidence)
        if conf < minConfidence { continue }
        let text = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { continue }
        let box = obs.boundingBox
        let x = Double(frame.origin.x) + Double(box.origin.x) * Double(frame.size.width)
        let y = Double(frame.origin.y) + (1.0 - Double(box.origin.y) - Double(box.size.height)) * Double(frame.size.height)
        let w = Double(box.size.width) * Double(frame.size.width)
        let h = Double(box.size.height) * Double(frame.size.height)
        hits.append(OcrHit(text: text, lineText: text, confidence: conf, x: x, y: y, w: w, h: h, frame: frame, candidate: top))
    }
    hits.sort {
        if abs($0.y - $1.y) > 8.0 { return $0.y < $1.y }
        return $0.x < $1.x
    }
    return hits
}

func resolveClientPath(_ path: String, cwd: String?) throws -> String {
    if path.isEmpty { try fail("Path cannot be empty", code: 1) }
    let expanded = (path as NSString).expandingTildeInPath
    if expanded.hasPrefix("/") { return expanded }
    if let base = cwd, !base.isEmpty {
        return (base as NSString).appendingPathComponent(expanded)
    }
    return (FileManager.default.currentDirectoryPath as NSString).appendingPathComponent(expanded)
}

func writeCGImagePNGAtomic(_ img: CGImage, to resolvedPath: String) throws -> Int {
    let data = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else {
        try fail("Could not initialize PNG encoder", code: 2)
    }
    CGImageDestinationAddImage(dest, img, nil)
    guard CGImageDestinationFinalize(dest) else {
        try fail("Could not encode PNG image", code: 2)
    }
    let parentDir = (resolvedPath as NSString).deletingLastPathComponent
    guard !parentDir.isEmpty else {
        try fail("Invalid output path: \(resolvedPath)", code: 1)
    }
    let tmpl = (parentDir as NSString).appendingPathComponent(".mac-use-png-XXXXXX")
    var tmplBuf = Array(tmpl.utf8CString)
    let fd = mkstemp(&tmplBuf)
    guard fd >= 0 else {
        try fail("Could not create temporary file in '\(parentDir)': \(String(cString: strerror(errno)))", code: 1)
    }
    let tmpPath = String(cString: tmplBuf)
    var renamed = false
    defer {
        if !renamed { _ = unlink(tmpPath) }
    }
    let total = data.length
    var written = 0
    let bytes = data.bytes
    while written < total {
        let n = Darwin.write(fd, bytes.advanced(by: written), total - written)
        if n < 0 {
            if errno == EINTR { continue }
            let errStr = String(cString: strerror(errno))
            Darwin.close(fd)
            try fail("Failed writing PNG '\(resolvedPath)': \(errStr)", code: 1)
        }
        written += n
    }
    if Darwin.close(fd) != 0 {
        try fail("Failed closing PNG '\(resolvedPath)': \(String(cString: strerror(errno)))", code: 1)
    }
    if rename(tmpPath, resolvedPath) != 0 {
        try fail("Failed moving PNG into '\(resolvedPath)': \(String(cString: strerror(errno)))", code: 1)
    }
    renamed = true
    return total
}

func renderCoordinateGrid(on image: CGImage, logicalWidth: Double, logicalHeight: Double, step: Int) throws -> CGImage {
    let pw = image.width
    let ph = image.height
    guard pw > 0, ph > 0, pw <= 16384, ph <= 16384,
          logicalWidth.isFinite, logicalHeight.isFinite,
          logicalWidth > 0, logicalHeight > 0,
          logicalWidth <= 16384, logicalHeight <= 16384 else {
        try fail("Invalid or oversized image dimensions for coordinate grid (max 16384)", code: 1)
    }
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pw,
        pixelsHigh: ph,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else {
        try fail("Could not allocate bitmap for coordinate grid", code: 2)
    }
    rep.size = NSSize(width: pw, height: ph)
    guard let nsCtx = NSGraphicsContext(bitmapImageRep: rep) else {
        try fail("Could not create graphics context for coordinate grid", code: 2)
    }
    let scaleX = Double(pw) / logicalWidth
    let scaleY = Double(ph) / logicalHeight
    let scale = max(1.0, (scaleX + scaleY) / 2.0)

    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = nsCtx
    let cg = nsCtx.cgContext
    // Draw original image in standard bottom-left CG coordinates first.
    cg.draw(image, in: CGRect(x: 0, y: 0, width: pw, height: ph))
    // Flip to top-left origin so y=0 is top edge (matching screen/CSS coordinates for click-xy/drag-xy),
    // and wrap in a flipped NSGraphicsContext so NSAttributedString text draws right-side up.
    cg.translateBy(x: 0, y: CGFloat(ph))
    cg.scaleBy(x: 1.0, y: -1.0)
    NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: true)

    let majorColor = CGColor(srgbRed: 0.96, green: 0.12, blue: 0.56, alpha: 0.62)
    let minorColor = CGColor(srgbRed: 0.08, green: 0.72, blue: 0.92, alpha: 0.30)

    // C8/G12: Draw minor dashed lines at exact (k + 0.5) * step midpoints so odd steps never drift.
    cg.saveGState()
    cg.setStrokeColor(minorColor)
    cg.setLineWidth(CGFloat(max(1.0, 0.75 * scale)))
    cg.setLineDash(phase: 0, lengths: [CGFloat(4.0 * scale), CGFloat(4.0 * scale)])
    var kx = 0
    while true {
        let mx = (Double(kx) + 0.5) * Double(step)
        if mx >= logicalWidth { break }
        let px = CGFloat(mx * scaleX)
        cg.move(to: CGPoint(x: px, y: 0))
        cg.addLine(to: CGPoint(x: px, y: CGFloat(ph)))
        kx += 1
    }
    var ky = 0
    while true {
        let my = (Double(ky) + 0.5) * Double(step)
        if my >= logicalHeight { break }
        let py = CGFloat(my * scaleY)
        cg.move(to: CGPoint(x: 0, y: py))
        cg.addLine(to: CGPoint(x: CGFloat(pw), y: py))
        ky += 1
    }
    cg.strokePath()
    cg.restoreGState()

    // Major grid lines
    cg.saveGState()
    cg.setStrokeColor(majorColor)
    cg.setLineWidth(CGFloat(max(1.0, 1.1 * scale)))
    var gx = step
    while Double(gx) < logicalWidth {
        let px = CGFloat(Double(gx) * scaleX)
        cg.move(to: CGPoint(x: px, y: 0))
        cg.addLine(to: CGPoint(x: px, y: CGFloat(ph)))
        gx += step
    }
    var gy = step
    while Double(gy) < logicalHeight {
        let py = CGFloat(Double(gy) * scaleY)
        cg.move(to: CGPoint(x: 0, y: py))
        cg.addLine(to: CGPoint(x: CGFloat(pw), y: py))
        gy += step
    }
    cg.strokePath()
    cg.restoreGState()

    let fontSize = CGFloat(max(10.0, 11.0 * scale))
    let font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .bold)
    let textAttrs: [NSAttributedString.Key: Any] = [
        .font: font,
        .foregroundColor: NSColor.white
    ]
    let pillPadX = CGFloat(3.0 * scale)
    let pillPadY = CGFloat(1.5 * scale)
    func drawPill(_ text: String, at origin: CGPoint) {
        let s = NSAttributedString(string: text, attributes: textAttrs)
        let sz = s.size()
        var rx = origin.x
        var ry = origin.y
        let rw = sz.width + pillPadX * 2
        let rh = sz.height + pillPadY * 2
        if rx + rw > CGFloat(pw) { rx = max(0, CGFloat(pw) - rw) }
        if ry + rh > CGFloat(ph) { ry = max(0, CGFloat(ph) - rh) }
        cg.setFillColor(CGColor(srgbRed: 0.05, green: 0.05, blue: 0.08, alpha: 0.80))
        cg.fill(CGRect(x: rx, y: ry, width: rw, height: rh))
        s.draw(at: CGPoint(x: rx + pillPadX, y: ry + pillPadY))
    }

    // Top-edge X labels & left-edge Y labels
    drawPill("0,0", at: CGPoint(x: CGFloat(2.0 * scale), y: CGFloat(2.0 * scale)))
    gx = step
    while Double(gx) < logicalWidth {
        let px = CGFloat(Double(gx) * scaleX)
        drawPill("\(gx)", at: CGPoint(x: px + CGFloat(2.0 * scale), y: CGFloat(2.0 * scale)))
        gx += step
    }
    gy = step
    while Double(gy) < logicalHeight {
        let py = CGFloat(Double(gy) * scaleY)
        drawPill("\(gy)", at: CGPoint(x: CGFloat(2.0 * scale), y: py + CGFloat(2.0 * scale)))
        gy += step
    }
    // Interior intersection badges every 2*step for large images so VLMs can ground mid-scene targets directly
    let interiorStep = step * 2
    var ix = interiorStep
    while Double(ix) < logicalWidth - Double(step) * 0.5 {
        var iy = interiorStep
        while Double(iy) < logicalHeight - Double(step) * 0.5 {
            drawPill("\(ix),\(iy)", at: CGPoint(x: CGFloat(Double(ix) * scaleX) + CGFloat(2.0 * scale), y: CGFloat(Double(iy) * scaleY) + CGFloat(2.0 * scale)))
            iy += interiorStep
        }
        ix += interiorStep
    }

    guard let outImg = rep.cgImage else {
        try fail("Could not finalize coordinate grid image", code: 2)
    }
    return outImg
}

func resolveOnScreenWindowForApp(pid: pid_t, expectedBounds: CGRect?, titleHint: String, isMinimized: Bool) throws -> (frame: CGRect, wid: UInt32) {
    if isMinimized {
        try fail("Target window '\(titleHint)' is minimized and not on screen.", code: 2, errorCode: "WINDOW_OFFSCREEN")
    }
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
        try fail("Could not query on-screen windows.", code: 2)
    }
    struct WinCand {
        let wid: UInt32
        let frame: CGRect
        let title: String
    }
    var candidates: [WinCand] = []
    for w in list {
        guard let wp = w[kCGWindowOwnerPID as String] as? NSNumber, pid_t(wp.int32Value) == pid else { continue }
        guard let wn = w[kCGWindowNumber as String] as? NSNumber else { continue }
        let layer = (w[kCGWindowLayer as String] as? Int) ?? 0
        if layer < 0 || layer > 101 { continue }
        guard let bDict = w[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: bDict),
              rect.width >= 10, rect.height >= 10 else { continue }
        let title = (w[kCGWindowName as String] as? String) ?? ""
        candidates.append(WinCand(wid: wn.uint32Value, frame: rect, title: title))
    }
    guard !candidates.isEmpty else {
        try fail("No on-screen window found for pid \(pid).", code: 2, errorCode: "WINDOW_OFFSCREEN")
    }
    let lowerTitle = titleHint.lowercased()
    var bestOpt: WinCand? = nil
    if let exp = expectedBounds {
        var bestScore = Double.greatestFiniteMagnitude
        var bestDist = Double.greatestFiniteMagnitude
        var bestTieCount = 0
        for c in candidates {
            let d = abs(Double(c.frame.origin.x - exp.origin.x))
                  + abs(Double(c.frame.origin.y - exp.origin.y))
                  + abs(Double(c.frame.size.width - exp.size.width))
                  + abs(Double(c.frame.size.height - exp.size.height))
            let titleAdj: Double
            if lowerTitle.isEmpty {
                titleAdj = 0.0
            } else {
                let ct = c.title.lowercased()
                if ct == lowerTitle { titleAdj = -8.0 }
                else if !ct.isEmpty && ct.contains(lowerTitle) { titleAdj = -4.0 }
                else if ct.isEmpty { titleAdj = 0.0 }
                else { titleAdj = 10.0 }
            }
            let sc = d + titleAdj
            if sc < bestScore - 0.001 {
                bestScore = sc; bestDist = d; bestOpt = c; bestTieCount = 1
            } else if abs(sc - bestScore) <= 0.001 {
                bestTieCount += 1
            }
        }
        if bestDist > 24.0 {
            try fail("Target window '\(titleHint)' is not on screen (nearest window differs by \(Int(bestDist.rounded())) pt).", code: 2, errorCode: "WINDOW_OFFSCREEN")
        }
        if bestTieCount > 1 {
            try fail("Ambiguous on-screen windows matching '\(titleHint)' with identical geometry.", code: 4, errorCode: "AMBIGUOUS_WINDOW")
        }
    } else if !lowerTitle.isEmpty {
        bestOpt = candidates.first(where: { $0.title.lowercased().contains(lowerTitle) })
        if bestOpt == nil {
            try fail("Target window '\(titleHint)' is not on screen.", code: 2, errorCode: "WINDOW_OFFSCREEN")
        }
    } else {
        bestOpt = candidates[0]
    }
    guard let best = bestOpt else {
        try fail("Target window '\(titleHint)' not found on screen.", code: 2, errorCode: "WINDOW_OFFSCREEN")
    }
    return (best.frame, best.wid)
}

struct AppWindowTarget {
    let app: ResolvedApp
    let axApp: AXUIElement
    let win: AXUIElement
    let winTitle: String
    let frame: CGRect
    let wid: UInt32
}

struct SavedFocusAndCursor {
    let cursor: CGPoint?
    let frontPid: pid_t
    let frontWin: AXUIElement?

    static func capture() -> SavedFocusAndCursor {
        let pid = currentFocusedPid()
        return SavedFocusAndCursor(
            cursor: CGEvent(source: nil)?.location,
            frontPid: pid,
            frontWin: pid > 0 ? focusedWindowForPid(pid) : nil
        )
    }

    func restore(targetPid: pid_t, targetWin: AXUIElement, keepFocusForRightClick: Bool) {
        if let pc = cursor { CGWarpMouseCursorPosition(pc) }
        if keepFocusForRightClick || frontPid <= 0 { return }
        if frontPid == targetPid {
            // C12: Skip if target window was already the front window (avoid hiding a newly opened window);
            // for a different previous window of the same app, restore only if targetWin is still focused.
            guard let pw = frontWin, !axElementsEqual(pw, targetWin) else { return }
            if axElementsEqual(focusedWindowForPid(targetPid), targetWin) {
                _ = AXUIElementSetAttributeValue(pw, kAXMainAttribute as CFString, kCFBooleanTrue)
                _ = AXUIElementPerformAction(pw, kAXRaiseAction as CFString)
            }
            return
        }
        if currentFocusedPid() == targetPid {
            let prevAx = AXUIElementCreateApplication(frontPid)
            AXUIElementSetMessagingTimeout(prevAx, 0.5)
            if let pw = frontWin {
                _ = AXUIElementSetAttributeValue(pw, kAXMainAttribute as CFString, kCFBooleanTrue)
                _ = AXUIElementPerformAction(pw, kAXRaiseAction as CFString)
            }
            _ = AXUIElementSetAttributeValue(prevAx, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            _ = NSRunningApplication(processIdentifier: frontPid)?.activate(options: [])
            // Wait briefly for focus switch to settle so captureSuccessorStateId observes restored frontmost app.
            let dl = nowMs() + 120.0
            while nowMs() < dl {
                if currentFocusedPid() == frontPid { break }
                usleep(10_000)
            }
        }
    }
}

func prepareTargetWindowForInput(
    session: PhysicalInputSession,
    target: AppWindowTarget,
    points: [CGPoint],
    noActivate: Bool,
    dryRun: Bool
) throws {
    if dryRun { return }
    let occluded = points.contains { !isWindowHitUnoccluded(at: $0, expectedWindow: target.win, expectedPid: target.app.pid, expectedWindowId: target.wid) }
    let inactive = (currentFocusedPid() != target.app.pid)
    let isMainWin = boolValue(of: fetchSingleAttribute(target.win, kAXMainAttribute)) ?? false
    if occluded && noActivate {
        try fail("Target window '\(target.winTitle)' is occluded (remove --no-activate to raise).", code: 3, errorCode: "OCCLUDED")
    }
    if !noActivate && (occluded || inactive || !isMainWin) {
        _ = AXUIElementSetAttributeValue(target.win, kAXMainAttribute as CFString, kCFBooleanTrue)
        _ = AXUIElementPerformAction(target.win, kAXRaiseAction as CFString)
        _ = AXUIElementSetAttributeValue(target.axApp, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        _ = target.app.runningApp?.activate(options: [])
        let dl = nowMs() + 600.0
        while nowMs() < dl {
            let okHit = points.allSatisfy { isWindowHitUnoccluded(at: $0, expectedWindow: target.win, expectedPid: target.app.pid, expectedWindowId: target.wid) }
            let okFocus = (currentFocusedPid() == target.app.pid)
            let okMain = boolValue(of: fetchSingleAttribute(target.win, kAXMainAttribute)) ?? true
            if okHit && okFocus && okMain { break }
            _ = AXUIElementPerformAction(target.win, kAXRaiseAction as CFString)
            _ = AXUIElementSetAttributeValue(target.axApp, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            try session.sleepInterruptible(microseconds: 15_000)
        }
        if points.contains(where: { !isWindowHitUnoccluded(at: $0, expectedWindow: target.win, expectedPid: target.app.pid, expectedWindowId: target.wid) }) {
            try fail("Target window '\(target.winTitle)' remained occluded after raising.", code: 3, errorCode: "OCCLUDED")
        }
        try session.sleepInterruptible(microseconds: 40_000)
    }
    guard let liveSnap = readWindowSnapshot(target.win), boundsMatch(liveSnap.bounds, target.frame, tolerance: 2.0) else {
        try fail("Target window '\(target.winTitle)' moved or resized before input.", code: 3, errorCode: "WINDOW_MOVED")
    }
}

func axReturnErrorSummary(_ err: Error) -> String {
    if let ret = err as? AxReturn,
       let data = ret.stderr.data(using: .utf8),
       let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
       let msg = obj["error"] as? String, !msg.isEmpty {
        return msg
    }
    return err.localizedDescription
}

func normalizeAxIdentifierForGuard(_ raw: String) -> String {
    var spaced = ""
    spaced.reserveCapacity(raw.count + 8)
    var prevLower = false
    for ch in raw {
        if ch == "_" || ch == "-" || ch == "." || ch == ":" || ch == "/" {
            spaced.append(" ")
            prevLower = false
        } else {
            if ch.isUppercase && prevLower {
                spaced.append(" ")
            }
            spaced.append(ch)
            prevLower = ch.isLowercase || ch.isNumber
        }
    }
    return spaced
}

// G2/G3/G4/G7/C3/C4/C5/N4: Verify target window identity (even with --allow-submit) and check SUBMIT_GUARD
// via AX hit-testing (including child AXStaticText under actionable controls) with Vision OCR patch fallback
// for weak-AX canvases (e.g. WeakAxCanvasView) when AX exposes no actionable control at the point.
func guardNativePointForSubmit(
    at screenPt: CGPoint,
    target: AppWindowTarget,
    dryRun: Bool,
    allowSubmit: Bool,
    allowOcrFallback: Bool = true
) throws {
    if !dryRun {
        guard isWindowHitUnoccluded(at: screenPt, expectedWindow: target.win, expectedPid: target.app.pid, expectedWindowId: target.wid) else {
            try fail("Target window '\(target.winTitle)' became occluded at (\(Int(screenPt.x.rounded())),\(Int(screenPt.y.rounded()))).", code: 3, errorCode: "OCCLUDED")
        }
        guard let liveSnap = readWindowSnapshot(target.win), boundsMatch(liveSnap.bounds, target.frame, tolerance: 2.0) else {
            try fail("Target window '\(target.winTitle)' moved or resized before input.", code: 3, errorCode: "WINDOW_MOVED")
        }
    }
    if allowSubmit { return }

    let hitRoot = dryRun ? target.axApp : AXUIElementCreateSystemWide()
    var hitEl: AXUIElement?
    let err = AXUIElementCopyElementAtPosition(hitRoot, Float(screenPt.x), Float(screenPt.y), &hitEl)

    let stopContainerRoles: Set<String> = [
        "AXWindow", "AXApplication", "AXScrollArea", "AXSheet", "AXDialog", "AXSplitGroup", "AXWebArea"
    ]
    let actionableRoles: Set<String> = [
        "AXButton", "AXLink", "AXMenuItem", "AXPopUpButton", "AXCheckBox", "AXRadioButton",
        "AXMenuButton", "AXTab", "AXSwitch", "AXToggle"
    ]
    let textInputRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox"]

    var foundActionableControl = false
    if err == .success, let startEl = hitEl {
        var hop0StaticText = ""
        var cur: AXUIElement = startEl
        for hop in 0..<4 {
            let role = stringValue(of: fetchSingleAttribute(cur, kAXRoleAttribute))
            if stopContainerRoles.contains(role) { break }
            if hop > 0 && role == "AXGroup" { break }
            if hop == 0 && textInputRoles.contains(role) {
                foundActionableControl = true
                break
            }
            var sawNonEmptyLabel = false
            if hop == 0 && role == "AXStaticText" {
                hop0StaticText = stringValue(of: fetchSingleAttribute(cur, kAXValueAttribute)).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                let labelFields = [
                    stringValue(of: fetchSingleAttribute(cur, kAXTitleAttribute)).trimmingCharacters(in: .whitespacesAndNewlines),
                    stringValue(of: fetchSingleAttribute(cur, kAXDescriptionAttribute)).trimmingCharacters(in: .whitespacesAndNewlines),
                    stringValue(of: fetchSingleAttribute(cur, kAXHelpAttribute)).trimmingCharacters(in: .whitespacesAndNewlines)
                ]
                let idField = stringValue(of: fetchSingleAttribute(cur, kAXIdentifierAttribute)).trimmingCharacters(in: .whitespacesAndNewlines)
                for f in labelFields where !f.isEmpty {
                    sawNonEmptyLabel = true
                    if axIsDestructiveLabel(f) {
                        let shown = f.count > 100 ? String(f.prefix(100)) : f
                        try fail("Blocked destructive native target '\(shown)' at (\(Int(screenPt.x.rounded())),\(Int(screenPt.y.rounded()))) (pass --allow-submit to confirm).", code: 4, errorCode: "SUBMIT_GUARD", extra: [
                            "blocked": true, "reason": "SUBMIT_GUARD", "label": shown
                        ])
                    }
                }
                // G2/C18/C4: Check AXIdentifier (splitting underscores/hyphens/camelCase) on hop 0 or actionable roles only
                // (so an ancestor table named `orderTable` never false-blocks a safe cell), without skipping OCR.
                if (hop == 0 || actionableRoles.contains(role)) && !idField.isEmpty && (axIsDestructiveLabel(idField) || axIsDestructiveLabel(normalizeAxIdentifierForGuard(idField))) {
                    let shown = idField.count > 100 ? String(idField.prefix(100)) : idField
                    try fail("Blocked destructive native target '\(shown)' at (\(Int(screenPt.x.rounded())),\(Int(screenPt.y.rounded()))) (pass --allow-submit to confirm).", code: 4, errorCode: "SUBMIT_GUARD", extra: [
                        "blocked": true, "reason": "SUBMIT_GUARD", "label": shown
                    ])
                }
            }
            // C15: At hop 0, check AXGroup's own labels above, then stop climbing (never treat generic group as actionable unless labeled).
            if hop == 0 && role == "AXGroup" { break }
            if actionableRoles.contains(role) {
                if !hop0StaticText.isEmpty && axIsDestructiveLabel(hop0StaticText) {
                    let shown = hop0StaticText.count > 100 ? String(hop0StaticText.prefix(100)) : hop0StaticText
                    try fail("Blocked destructive native target '\(shown)' at (\(Int(screenPt.x.rounded())),\(Int(screenPt.y.rounded()))) (pass --allow-submit to confirm).", code: 4, errorCode: "SUBMIT_GUARD", extra: [
                        "blocked": true, "reason": "SUBMIT_GUARD", "label": shown
                    ])
                }
                // N4/G2/C18: Only skip OCR fallback if this actionable control exposed a non-empty trimmed title/description/help or child static text.
                if sawNonEmptyLabel || !hop0StaticText.isEmpty {
                    foundActionableControl = true
                }
                break
            }
            guard let rawParent = fetchSingleAttribute(cur, kAXParentAttribute) else { break }
            let ref = rawParent as AnyObject
            guard CFGetTypeID(ref) == AXUIElementGetTypeID() else { break }
            cur = (ref as! AXUIElement)
        }
    }

    // G2/G3/C4/C16/C17/C19: Weak-AX fail-closed fallback: if AX returned no labeled actionable control (e.g. WeakAxCanvasView),
    // OCR a generous horizontal patch around the target point to enforce SUBMIT_GUARD across full painted button widths.
    // Fails closed with rc=3 SUBMIT_GUARD_UNVERIFIED if permission, capture, or OCR fails (pass --allow-submit to bypass).
    if !foundActionableControl && allowOcrFallback {
        guard CGPreflightScreenCaptureAccess() else {
            try fail("Cannot verify SUBMIT_GUARD on weak-AX target without Screen Recording permission (grant Screen Recording or pass --allow-submit).", code: 3, errorCode: "SUBMIT_GUARD_UNVERIFIED")
        }
        let winImg: CGImage
        let capFrame: CGRect
        do {
            let cap = try captureWindowForOCR(pid: target.app.pid, expectedBounds: target.frame, titleHint: target.winTitle, isMinimized: false)
            winImg = cap.0
            capFrame = cap.1
        } catch {
            try fail("Cannot verify SUBMIT_GUARD: window capture failed (\(axReturnErrorSummary(error))).", code: 3, errorCode: "SUBMIT_GUARD_UNVERIFIED")
        }
        guard capFrame.size.width > 0, capFrame.size.height > 0 else {
            try fail("Cannot verify SUBMIT_GUARD: invalid captured window frame.", code: 3, errorCode: "SUBMIT_GUARD_UNVERIFIED")
        }
        let sx = Double(winImg.width) / Double(capFrame.size.width)
        let sy = Double(winImg.height) / Double(capFrame.size.height)
        let relX = Double(screenPt.x - capFrame.origin.x)
        let relY = Double(screenPt.y - capFrame.origin.y)
        let halfW = 220.0
        let halfH = 44.0
        let lx0 = max(0.0, relX - halfW)
        let ly0 = max(0.0, relY - halfH)
        let lx1 = min(Double(capFrame.size.width), relX + halfW)
        let ly1 = min(Double(capFrame.size.height), relY + halfH)
        let pxRect = CGRect(
            x: floor(lx0 * sx),
            y: floor(ly0 * sy),
            width: max(8.0, ceil((lx1 - lx0) * sx)),
            height: max(8.0, ceil((ly1 - ly0) * sy))
        ).intersection(CGRect(x: 0, y: 0, width: winImg.width, height: winImg.height))
        let cw = Int(pxRect.width.rounded(.down))
        let ch = Int(pxRect.height.rounded(.down))
        guard cw >= 8, ch >= 8, let rawCrop = winImg.cropping(to: pxRect),
              let patchCtx = CGContext(
                data: nil,
                width: cw,
                height: ch,
                bitsPerComponent: 8,
                bytesPerRow: cw * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            try fail("Cannot verify SUBMIT_GUARD: failed cropping OCR guard patch.", code: 3, errorCode: "SUBMIT_GUARD_UNVERIFIED")
        }
        // Materialize cropped ImageIO sub-image into a fresh contiguous RGBA buffer so CoreImage/Vision
        // never overruns the parent ImageIO guard page on bottom/right edge crops.
        patchCtx.draw(rawCrop, in: CGRect(x: 0, y: 0, width: cw, height: ch))
        guard let patch = patchCtx.makeImage() else {
            try fail("Cannot verify SUBMIT_GUARD: failed finalizing OCR guard patch.", code: 3, errorCode: "SUBMIT_GUARD_UNVERIFIED")
        }
        let patchScreenFrame = CGRect(
            x: Double(capFrame.origin.x) + Double(pxRect.origin.x) / sx,
            y: Double(capFrame.origin.y) + Double(pxRect.origin.y) / sy,
            width: Double(pxRect.size.width) / sx,
            height: Double(pxRect.size.height) / sy
        )
        let hits: [OcrHit]
        do {
            hits = try runVisionOCR(image: patch, frame: patchScreenFrame, fast: false, minConfidence: 0.35, allowFastFallback: false)
        } catch {
            try fail("Cannot verify SUBMIT_GUARD: Vision OCR failed (\(axReturnErrorSummary(error))).", code: 3, errorCode: "SUBMIT_GUARD_UNVERIFIED")
        }
        let ptX = Double(screenPt.x)
        let ptY = Double(screenPt.y)
        // C17/C1: Check whether the target point sits directly inside the tight box (6 pt pad) of a safe non-destructive label
        // that is visibly a separate control (NOT a wrapped 2nd line/subtitle directly under a destructive hit).
        let tightPad = 6.0
        func inTightBox(_ h: OcrHit) -> Bool {
            ptX >= h.x - tightPad && ptX <= h.x + h.w + tightPad && ptY >= h.y - tightPad && ptY <= h.y + h.h + tightPad
        }
        let tightSafeHits = hits.filter { !axIsDestructiveLabel($0.lineText) && inTightBox($0) }
        func isSeparateControl(_ safe: OcrHit, from destr: OcrHit) -> Bool {
            let horizOverlap = min(safe.x + safe.w, destr.x + destr.w) - max(safe.x, destr.x)
            if horizOverlap <= 0 { return true }
            let lineH = max(safe.h, destr.h)
            let vertGap = max(safe.y - (destr.y + destr.h), destr.y - (safe.y + safe.h))
            let centerDist = abs(safe.cy - destr.cy)
            return vertGap >= max(10.0, 0.7 * lineH) && centerDist >= max(24.0, 1.7 * lineH)
        }
        for h in hits {
            guard axIsDestructiveLabel(h.lineText) else { continue }
            let tightDestr = inTightBox(h)
            if !tightDestr && tightSafeHits.contains(where: { isSeparateControl($0, from: h) }) { continue }
            // G2: Expand hit box horizontally to cover wide painted buttons (e.g. 180pt buttons with centered text).
            let padX = max(95.0, h.w * 0.9)
            let padY = max(22.0, h.h * 0.8)
            if tightDestr || (ptX >= h.x - padX && ptX <= h.x + h.w + padX && ptY >= h.y - padY && ptY <= h.y + h.h + padY) {
                let shown = h.lineText.count > 100 ? String(h.lineText.prefix(100)) : h.lineText
                try fail("Blocked destructive painted target '\(shown)' at (\(Int(screenPt.x.rounded())),\(Int(screenPt.y.rounded()))) (pass --allow-submit to confirm).", code: 4, errorCode: "SUBMIT_GUARD", extra: [
                    "blocked": true, "reason": "SUBMIT_GUARD", "label": shown
                ])
            }
        }
        // C16: Repeat cheap identity & bounds check after OCR pass immediately before returning to mouseDown.
        if !dryRun {
            guard isWindowHitUnoccluded(at: screenPt, expectedWindow: target.win, expectedPid: target.app.pid, expectedWindowId: target.wid) else {
                try fail("Target window '\(target.winTitle)' became occluded during guard check.", code: 3, errorCode: "OCCLUDED")
            }
            guard let liveSnap = readWindowSnapshot(target.win), boundsMatch(liveSnap.bounds, target.frame, tolerance: 2.0) else {
                try fail("Target window '\(target.winTitle)' moved or resized during guard check.", code: 3, errorCode: "WINDOW_MOVED")
            }
        }
    }
}

func loadCGImageFromPath(_ path: String, cwd: String? = nil) throws -> CGImage {
    let resolvedPath = try resolveClientPath(path, cwd: cwd)
    let url = URL(fileURLWithPath: resolvedPath)
    guard let data = try? Data(contentsOf: url), !data.isEmpty,
          let src = CGImageSourceCreateWithData(data as CFData, nil),
          let img = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else {
        try fail("Could not load image for OCR: \(path)", code: 1)
    }
    return img
}

func captureWindowForOCR(pid: pid_t, expectedBounds: CGRect?, titleHint: String, isMinimized: Bool) throws -> (CGImage, CGRect, UInt32) {
    if isMinimized {
        try fail("Target window '\(titleHint)' is minimized and not on screen for OCR.", code: 2, errorCode: "WINDOW_OFFSCREEN")
    }
    guard CGPreflightScreenCaptureAccess() else {
        try fail("Screen Recording permission required for live window OCR (grant permission in System Settings > Privacy & Security > Screen Recording, or pass --image <path>).", code: 2, errorCode: "NO_SCREEN_RECORDING")
    }
    let best = try resolveOnScreenWindowForApp(pid: pid, expectedBounds: expectedBounds, titleHint: titleHint, isMinimized: isMinimized)

    // N9: Private 0700 temp directory via mkdtemp prevents symlink TOCTOU in shared temp dirs.
    let tmplStr = (NSTemporaryDirectory() as NSString).appendingPathComponent("mac-use-ocr-XXXXXX")
    var tmplBuf = Array(tmplStr.utf8CString)
    guard mkdtemp(&tmplBuf) != nil else {
        try fail("Could not create private temp directory for OCR capture.", code: 2)
    }
    let tmpDir = String(cString: tmplBuf)
    let tmpPath = (tmpDir as NSString).appendingPathComponent("capture.png")
    defer {
        _ = unlink(tmpPath)
        _ = rmdir(tmpDir)
    }

    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    proc.arguments = ["-x", "-o", "-l", String(best.wid), tmpPath]
    proc.standardOutput = FileHandle.nullDevice
    let errPipe = Pipe()
    proc.standardError = errPipe
    let readHandle = errPipe.fileHandleForReading
    let writeHandle = errPipe.fileHandleForWriting
    defer { try? readHandle.close() }
    final class ErrBox: @unchecked Sendable { var data = Data() }
    let ebox = ErrBox()
    let errGroup = DispatchGroup()
    errGroup.enter()
    DispatchQueue.global(qos: .utility).async {
        ebox.data = (try? readHandle.readToEnd()) ?? Data()
        errGroup.leave()
    }
    do {
        try proc.run()
    } catch {
        try? writeHandle.close()
        _ = errGroup.wait(timeout: .now() + 0.5)
        try fail("Failed to launch /usr/sbin/screencapture: \(error.localizedDescription)", code: 2)
    }
    try? writeHandle.close()
    let dl = nowMs() + 5000.0
    while proc.isRunning && nowMs() < dl {
        usleep(10_000)
    }
    if proc.isRunning {
        proc.terminate()
        usleep(50_000)
        if proc.isRunning { kill(proc.processIdentifier, SIGKILL) }
        proc.waitUntilExit()
        _ = errGroup.wait(timeout: .now() + 0.5)
        try fail("Timed out capturing window screenshot for OCR.", code: 2)
    }
    proc.waitUntilExit()
    let errDrained = (errGroup.wait(timeout: .now() + 1.0) == .success)
    if proc.terminationStatus != 0 {
        let msg = errDrained ? (String(data: ebox.data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") : ""
        try fail("Window screenshot capture failed (exit \(proc.terminationStatus)): \(msg)", code: 2)
    }
    let cgImg = try loadCGImageFromPath(tmpPath)
    return (cgImg, best.frame, best.wid)
}

func filterOcrHits(_ hits: [OcrHit], query: String, exactOnly: Bool) -> (matches: [(hit: OcrHit, exact: Bool)], unresolved: Int) {
    let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if q.isEmpty { return (hits.map { ($0, false) }, 0) }
    var exact: [(OcrHit, Bool)] = []
    var wholePartial: [(OcrHit, Bool)] = []
    var subPartial: [(OcrHit, Bool)] = []
    var unresolvedWhole = 0
    var unresolvedSub = 0
    for h in hits {
        let t = h.text.lowercased()
        if t == q {
            exact.append((h, true))
        } else if !exactOnly && t.contains(q) {
            let r = h.refinedMatches(for: q)
            unresolvedWhole += r.unresolvedWhole
            unresolvedSub += r.unresolvedSub
            for (rh, whole) in r.matches {
                if whole { wholePartial.append((rh, false)) }
                else { subPartial.append((rh, false)) }
            }
        }
    }
    if !exact.isEmpty { return (exact, 0) }
    if !wholePartial.isEmpty || unresolvedWhole > 0 { return (wholePartial, unresolvedWhole) }
    return (subPartial, unresolvedSub)
}

struct NativeObstacleButton {
    let element: AXUIElement
    let title: String
    let identifier: String
    let isDefault: Bool
    let isCancel: Bool
    let isDestructive: Bool
    let safeDismiss: Bool

    func toDict() -> [String: Any] {
        return [
            "title": title,
            "id": identifier,
            "isDefault": isDefault,
            "isCancel": isCancel,
            "isDestructive": isDestructive,
            "safeDismiss": safeDismiss
        ]
    }
}

struct NativeObstacle {
    let element: AXUIElement
    let kind: String
    let role: String
    let subrole: String
    let title: String
    let message: String
    let buttons: [NativeObstacleButton]

    func toDict() -> [String: Any] {
        return [
            "kind": kind,
            "role": role,
            "subrole": subrole,
            "title": title,
            "message": message,
            "buttons": buttons.map { $0.toDict() }
        ]
    }
}

let axSafeDismissRe: NSRegularExpression = {
    // C15/G5: Never auto-discard unsaved work (no "Don't Save" / "Spara inte"); accept straight or curly apostrophe.
    let pattern = #"^(cancel|close|dismiss|not\s+now|later|skip|no\s+thanks|decline|reject|don['’]t\s+allow|never|ignore|got\s+it|ok|done|avbryt|stäng|inte\s+nu|senare|hoppa\s+över|nej\s+tack|neka|avvisa|tillåt\s+inte)$"#
    return try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
}()

func axIsSafeDismissTitle(_ raw: String) -> Bool {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty || axIsDestructiveLabel(trimmed) { return false }
    let r = NSRange(trimmed.startIndex..., in: trimmed)
    return axSafeDismissRe.firstMatch(in: trimmed, options: [], range: r) != nil
}

func collectObstacleInfo(root: AXUIElement, kind: String) -> NativeObstacle {
    let role = stringValue(of: fetchSingleAttribute(root, kAXRoleAttribute))
    let subrole = stringValue(of: fetchSingleAttribute(root, kAXSubroleAttribute))
    let title = stringValue(of: fetchSingleAttribute(root, kAXTitleAttribute))
    let defaultBtnRef = fetchSingleAttribute(root, kAXDefaultButtonAttribute)
    let cancelBtnRef = fetchSingleAttribute(root, kAXCancelButtonAttribute)

    var texts: [String] = []
    var buttons: [NativeObstacleButton] = []
    var queue: [(AXUIElement, Int)] = [(root, 0)]
    var visited = 0
    while !queue.isEmpty && visited < 250 {
        let (el, depth) = queue.removeFirst()
        visited += 1
        let r = stringValue(of: fetchSingleAttribute(el, kAXRoleAttribute))
        if r == "AXStaticText" {
            let v = stringValue(of: fetchSingleAttribute(el, kAXValueAttribute))
            let t = v.isEmpty ? stringValue(of: fetchSingleAttribute(el, kAXTitleAttribute)) : v
            let trimmed = t.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && texts.count < 8 && !texts.contains(trimmed) {
                texts.append(trimmed)
            }
        } else if r == "AXButton" {
            let enabled = boolValue(of: fetchSingleAttribute(el, kAXEnabledAttribute)) ?? true
            if enabled {
                let bt = stringValue(of: fetchSingleAttribute(el, kAXTitleAttribute))
                let bd = stringValue(of: fetchSingleAttribute(el, kAXDescriptionAttribute))
                let bid = stringValue(of: fetchSingleAttribute(el, kAXIdentifierAttribute))
                let label = !bt.isEmpty ? bt : (!bd.isEmpty ? bd : bid)
                let isDef = (defaultBtnRef != nil && CFEqual(el, defaultBtnRef as CFTypeRef))
                let isCan = (cancelBtnRef != nil && CFEqual(el, cancelBtnRef as CFTypeRef))
                let isDest = axIsDestructiveLabel(label) || axIsDestructiveLabel(bt) || axIsDestructiveLabel(bd)
                let safe = !isDest && (isCan || axIsSafeDismissTitle(label))
                buttons.append(NativeObstacleButton(
                    element: el, title: label, identifier: bid,
                    isDefault: isDef, isCancel: isCan, isDestructive: isDest, safeDismiss: safe
                ))
            }
        }
        if depth < 8, let kids = fetchSingleAttribute(el, kAXChildrenAttribute) as? [AXUIElement] {
            for k in kids { queue.append((k, depth + 1)) }
        }
    }
    return NativeObstacle(
        element: root, kind: kind, role: role, subrole: subrole,
        title: title, message: texts.joined(separator: " | "), buttons: buttons
    )
}

func detectNativeObstacles(appElement: AXUIElement, windowFilter: String?) -> [NativeObstacle] {
    var obstacles: [NativeObstacle] = []
    var seenRoots: [AXUIElement] = []
    func appendUnique(_ root: AXUIElement, kind: String) {
        if seenRoots.contains(where: { CFEqual($0, root) }) { return }
        seenRoots.append(root)
        obstacles.append(collectObstacleInfo(root: root, kind: kind))
    }
    guard let rawWindows = fetchSingleAttribute(appElement, kAXWindowsAttribute) as? [AXUIElement] else {
        return obstacles
    }
    let filterLower = windowFilter?.lowercased() ?? ""
    for win in rawWindows {
        let winTitle = stringValue(of: fetchSingleAttribute(win, kAXTitleAttribute))
        let role = stringValue(of: fetchSingleAttribute(win, kAXRoleAttribute))
        let subrole = stringValue(of: fetchSingleAttribute(win, kAXSubroleAttribute))
        let isModal = boolValue(of: fetchSingleAttribute(win, "AXModal")) ?? false

        let matchesWindow = filterLower.isEmpty || winTitle.lowercased().contains(filterLower)

        // 1. Attached sheets on this window (AXSheets or direct AXSheet child)
        if matchesWindow {
            var foundSheets: [AXUIElement] = []
            if let sheets = fetchSingleAttribute(win, "AXSheets") as? [AXUIElement] {
                foundSheets.append(contentsOf: sheets)
            }
            if let kids = fetchSingleAttribute(win, kAXChildrenAttribute) as? [AXUIElement] {
                for k in kids {
                    if stringValue(of: fetchSingleAttribute(k, kAXRoleAttribute)) == "AXSheet" {
                        if !foundSheets.contains(where: { CFEqual($0, k) }) {
                            foundSheets.append(k)
                        }
                    }
                }
            }
            for sh in foundSheets {
                appendUnique(sh, kind: "sheet")
            }
        }
        // 2. Standalone dialog / alert / modal window (C11/G7: also honor --window filter)
        if matchesWindow {
            let isDialogSubrole = (subrole == "AXDialog" || subrole == "AXSystemDialog" || subrole == "AXStandardDialog" || subrole == "AXFloatingWindow")
            if role == "AXSheet" || isModal || subrole == "AXDialog" || subrole == "AXSystemDialog" {
                let kind = (role == "AXSheet") ? "sheet" : (isModal ? "modal-dialog" : "dialog")
                appendUnique(win, kind: kind)
            } else if isDialogSubrole && (fetchSingleAttribute(win, kAXDefaultButtonAttribute) != nil || fetchSingleAttribute(win, kAXCancelButtonAttribute) != nil) {
                appendUnique(win, kind: "alert")
            }
        }
    }
    return obstacles
}

func jsonStrictBool(_ v: Any?) -> Bool? {
    guard let n = v as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
    return n.boolValue
}

func jsonStrictNumber(_ v: Any?) -> Double? {
    guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
    let d = n.doubleValue
    return d.isFinite ? d : nil
}

struct AxDoneWhenSpec {
    let raw: [String: Any]
    let idFilter: String?
    let titleFilter: String?
    let roleFilter: String?
    let valueFilter: String?
    let field: String
    let textFilter: String?
    let absentFilter: String?
    let timeoutSec: Double
    let ctrlMatcher: ((ControlInfo) -> Bool)?
}

func verifyPrivateDirReadOnly(_ dir: String) throws {
    var st = stat()
    if lstat(dir, &st) != 0 {
        try fail("CHECKPOINT_DIR_MISSING: \(dir)", code: 2)
    }
    let dfd = Darwin.open(dir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    if dfd < 0 { try fail("Refusing non-directory or symlink checkpoint dir '\(dir)'", code: 1) }
    defer { Darwin.close(dfd) }
    var fst = stat()
    if fstat(dfd, &fst) != 0 || (fst.st_mode & S_IFMT) != S_IFDIR || fst.st_uid != getuid() {
        try fail("Refusing foreign-owned checkpoint dir '\(dir)'", code: 1)
    }
    if (fst.st_mode & 0o77) != 0 {
        try fail("Refusing insecure checkpoint dir permissions (expected 0700) '\(dir)'", code: 1)
    }
}

func validateAxCheckpointId(_ id: String) throws {
    if id.isEmpty || id.count > 64 || id == "." || id == ".." {
        try fail("Invalid checkpoint id '\(id)' (use 1-64 chars from [A-Za-z0-9._-])", code: 1)
    }
    for scalar in id.unicodeScalars {
        let v = scalar.value
        let ok = (v >= 48 && v <= 57) || (v >= 65 && v <= 90) || (v >= 97 && v <= 122) || v == 46 || v == 95 || v == 45
        if !ok {
            try fail("Invalid checkpoint id '\(id)' (use 1-64 chars from [A-Za-z0-9._-])", code: 1)
        }
    }
}

func resolveAxCheckpointPath(_ id: String, createDir: Bool, stateDirOverride: String? = nil) throws -> String {
    try validateAxCheckpointId(id)
    let env = ProcessInfo.processInfo.environment
    let baseDir: String
    if let sd = stateDirOverride, !sd.isEmpty {
        baseDir = sd
        // C18/G13: Warm-daemon clients forward default $HOME/.cache/mac-use via --state-dir; ensure ~/.cache exists when creating.
        if createDir {
            let parent = (baseDir as NSString).deletingLastPathComponent
            if parent.hasSuffix("/.cache") { _ = mkdir(parent, 0o700) }
        }
    } else if let sd = env["MAC_USE_STATE_DIR"], !sd.isEmpty {
        baseDir = sd
    } else {
        guard let home = env["HOME"], !home.isEmpty else {
            try fail("HOME not set for checkpoint storage", code: 2)
        }
        let cacheDir = "\(home)/.cache"
        if createDir { _ = mkdir(cacheDir, 0o700) }
        baseDir = "\(home)/.cache/mac-use"
    }
    if createDir {
        let dfd = verifyPrivateDir(baseDir)
        if dfd < 0 { try fail("Cannot verify private checkpoint state dir '\(baseDir)'", code: 2) }
        Darwin.close(dfd)
    } else {
        try verifyPrivateDirReadOnly(baseDir)
    }
    let cpDir = "\(baseDir)/checkpoints"
    if createDir {
        let dfd = verifyPrivateDir(cpDir)
        if dfd < 0 { try fail("Cannot verify private checkpoints dir '\(cpDir)'", code: 2) }
        Darwin.close(dfd)
    } else {
        try verifyPrivateDirReadOnly(cpDir)
    }
    return "\(cpDir)/ax-\(id).json"
}

func parseAxDoneWhenSpec(_ rawJSON: String) throws -> AxDoneWhenSpec {
    guard let data = rawJSON.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        try fail("--done-when must be a JSON object", code: 1)
    }
    let allowedKeys = Set(["id", "title", "role", "value", "field", "text", "absent", "timeout"])
    let allowedFields = Set(["auto", "AXValue", "AXTitle", "AXDescription", "AXEnabled", "AXRole", "AXSubrole", "AXIdentifier"])
    for k in obj.keys {
        if !allowedKeys.contains(k) {
            try fail("--done-when has unsupported key '\(k)'", code: 1)
        }
    }
    func optNonEmptyStr(_ key: String) throws -> String? {
        guard let v = obj[key] else { return nil }
        guard let s = v as? String, !s.isEmpty else {
            try fail("--done-when '\(key)' must be a non-empty string", code: 1)
        }
        return s
    }
    let idf = try optNonEmptyStr("id")
    let tf = try optNonEmptyStr("title")
    let rf = try optNonEmptyStr("role")
    var vf: String? = nil
    if let rv = obj["value"] {
        guard let s = rv as? String else { try fail("--done-when 'value' must be a string", code: 1) }
        vf = s
    }
    let fld: String
    if let rfld = obj["field"] {
        guard let s = rfld as? String, allowedFields.contains(s) else {
            try fail("--done-when unsupported field '\(rfld)'", code: 1)
        }
        fld = s
    } else {
        fld = "auto"
    }
    let txt = try optNonEmptyStr("text")
    let abs = try optNonEmptyStr("absent")
    var timeoutSec = 5.0
    if let rt = obj["timeout"] {
        guard let d = jsonStrictNumber(rt), d.isFinite, d >= 0.0, d <= 60.0 else {
            try fail("--done-when 'timeout' must be a number between 0 and 60", code: 1)
        }
        timeoutSec = d
    }
    if idf == nil && tf == nil && vf == nil && txt == nil && abs == nil {
        try fail("--done-when requires at least one of 'id', 'title', 'value', 'text', or 'absent'", code: 1)
    }
    // C2/G2/G3: Compile title regex upfront matching ONLY ControlInfo.title (not AXIdentifier/AXDescription),
    // alongside exact idFilter and roleFilter checks.
    let needControl = (idf != nil || tf != nil || rf != nil || vf != nil)
    var titleRegex: NSRegularExpression? = nil
    if let tpat = tf {
        do {
            titleRegex = try NSRegularExpression(pattern: tpat, options: [.caseInsensitive])
        } catch {
            try fail("Invalid regex '\(tpat)' in --done-when 'title': \(error.localizedDescription)", code: 1)
        }
    }
    let matcher: ((ControlInfo) -> Bool)? = needControl ? { c in
        if let idNeed = idf, c.id != idNeed { return false }
        if let roleNeed = rf, c.role != roleNeed { return false }
        if let re = titleRegex {
            let rng = NSRange(c.title.startIndex..<c.title.endIndex, in: c.title)
            if re.firstMatch(in: c.title, options: [], range: rng) == nil { return false }
        }
        return true
    } : nil
    return AxDoneWhenSpec(raw: obj, idFilter: idf, titleFilter: tf, roleFilter: rf, valueFilter: vf, field: fld, textFilter: txt, absentFilter: abs, timeoutSec: timeoutSec, ctrlMatcher: matcher)
}

func loadAxCheckpoint(_ id: String, stateDirOverride: String? = nil) throws -> [String: Any] {
    let path: String
    do {
        path = try resolveAxCheckpointPath(id, createDir: false, stateDirOverride: stateDirOverride)
    } catch let e as AxReturn {
        if e.code == 2 && e.stderr.contains("CHECKPOINT_DIR_MISSING") {
            try fail("CHECKPOINT_NOT_FOUND: \(id)", code: 2)
        }
        throw e
    }
    let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW)
    if fd < 0 {
        if errno == ENOENT { try fail("CHECKPOINT_NOT_FOUND: \(id)", code: 2) }
        try fail("Cannot open checkpoint '\(id)'", code: 1)
    }
    defer { Darwin.close(fd) }
    var st = stat()
    if fstat(fd, &st) != 0 || (st.st_mode & S_IFMT) != S_IFREG || st.st_uid != getuid() {
        try fail("Refusing non-regular or foreign-owned checkpoint '\(id)'", code: 1)
    }
    if (st.st_mode & 0o77) != 0 {
        try fail("Refusing insecure checkpoint file permissions (expected 0600) '\(id)'", code: 1)
    }
    if st.st_size <= 0 || st.st_size > 4 * 1024 * 1024 {
        try fail("Invalid checkpoint file size for '\(id)'", code: 1)
    }
    let fh = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
    let data = fh.readDataToEndOfFile()
    guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        try fail("Corrupt checkpoint JSON for '\(id)'", code: 1)
    }
    return obj
}

// G20: Non-blocking per-checkpoint advisory lock covering load + running transition.
// Returns fd >= 0 on success, throws AxReturn(3) if already locked by another run.
func lockAxCheckpoint(_ id: String, stateDirOverride: String? = nil) throws -> Int32 {
    let path = try resolveAxCheckpointPath(id, createDir: true, stateDirOverride: stateDirOverride)
    let lockPath = path + ".lock"
    let fd = Darwin.open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
    if fd < 0 {
        try fail("Cannot open checkpoint lock for '\(id)': \(String(cString: strerror(errno)))", code: 2)
    }
    _ = fchmod(fd, 0o600)
    if flock(fd, LOCK_EX | LOCK_NB) != 0 {
        let e = errno
        Darwin.close(fd)
        if e == EWOULDBLOCK || e == EAGAIN {
            let locked: [String: Any] = ["ok": false, "checkpointId": id, "error": "CHECKPOINT_LOCKED"]
            let data = (try? JSONSerialization.data(withJSONObject: locked, options: [.sortedKeys])) ?? Data()
            let s = (String(data: data, encoding: .utf8) ?? "{\"ok\":false,\"error\":\"CHECKPOINT_LOCKED\"}") + "\n"
            throw AxReturn(code: 3, stdout: s, stderr: "")
        }
        try fail("Cannot lock checkpoint '\(id)': \(String(cString: strerror(e)))", code: 2)
    }
    return fd
}

func unlockAxCheckpoint(_ fd: Int32) {
    if fd >= 0 {
        _ = flock(fd, LOCK_UN)
        Darwin.close(fd)
    }
}

@discardableResult
func saveAxCheckpoint(
    id: String,
    stateDirOverride: String?,
    appSpec: String,
    windowFilter: String?,
    allPanes: Bool,
    noActivate: Bool,
    totalSteps: Int,
    completedSteps: Int,
    completedReceipt: [[String: Any]],
    remainingSteps: [[String: Any]],
    out: [String: Any]?,
    doneWhenRaw: [String: Any]?,
    isRunning: Bool = false
) -> Bool {
    guard let path = try? resolveAxCheckpointPath(id, createDir: true, stateDirOverride: stateDirOverride) else { return false }
    let ok = !isRunning && ((out?["ok"] as? Bool) == true)
    let indet = !isRunning && ((out?["indeterminate"] as? Bool) == true)
    let errStr = (!isRunning ? (out?["error"] as? String) : nil) ?? ""
    let status = isRunning ? "running" : (indet ? "indeterminate" : (ok ? "completed" : (errStr == "DONE_WHEN_FAILED" ? "done_when_failed" : "failed")))
    let nextAct = (isRunning || indet) ? "inspect" : (ok ? "completed" : ((completedSteps >= totalSteps && doneWhenRaw != nil) ? "verify-done" : "resume"))

    var safeRec: [[String: Any]] = []
    for r in completedReceipt.prefix(completedSteps) {
        var entry: [String: Any] = [:]
        if let s = r["step"] { entry["step"] = s }
        if let o = r["op"] { entry["op"] = o }
        if let okv = r["ok"] { entry["ok"] = okv }
        if let m = r["matched"] { entry["matched"] = m }
        if let rl = r["role"] { entry["role"] = rl }
        if let f = r["field"] { entry["field"] = f }
        safeRec.append(entry)
    }

    var cp: [String: Any] = [
        "version": 1,
        "tool": "mac-ax-ctl",
        "checkpointId": id,
        "status": status,
        "app": appSpec,
        "allPanes": allPanes,
        "noActivate": noActivate,
        "totalSteps": totalSteps,
        "completedSteps": completedSteps,
        "nextAction": nextAct,
        "completedReceipt": safeRec,
        "remainingSteps": ok ? [] : remainingSteps
    ]
    if let wf = windowFilter, !wf.isEmpty { cp["windowFilter"] = wf }
    if !ok && !isRunning, let o = out {
        if let fs = o["failedStep"] { cp["failedStep"] = fs }
        if !errStr.isEmpty { cp["error"] = errStr }
    }
    // G4: Clear raw doneWhen once completed so no sensitive values linger on disk.
    if !ok, let dw = doneWhenRaw { cp["doneWhen"] = dw }
    if !isRunning, let dwr = out?["doneWhen"] { cp["doneWhenResult"] = dwr }

    guard let data = try? JSONSerialization.data(withJSONObject: cp, options: [.sortedKeys]) else { return false }
    var outData = data
    outData.append(0x0A)
    var tmpl = Array("\(path).tmp.XXXXXX".utf8CString)
    let fd = mkstemp(&tmpl)
    if fd < 0 { return false }
    let tmpPath = String(cString: tmpl)
    _ = fchmod(fd, 0o600)
    let wroteAll = outData.withUnsafeBytes { rawBuf -> Bool in
        guard let base = rawBuf.baseAddress else { return false }
        var off = 0
        while off < outData.count {
            let w = Darwin.write(fd, base.advanced(by: off), outData.count - off)
            if w > 0 { off += w }
            else if w < 0 && errno == EINTR { continue }
            else { return false }
        }
        return true
    }
    let closed = Darwin.close(fd) == 0
    if !wroteAll || !closed {
        Darwin.unlink(tmpPath)
        return false
    }
    if Darwin.rename(tmpPath, path) != 0 {
        Darwin.unlink(tmpPath)
        return false
    }
    return true
}

func evaluateAxDoneWhen(
    axApp: AXUIElement,
    appName: String,
    windowFilter: String?,
    maxNodes: Int,
    spec: AxDoneWhenSpec,
    cancelCheck: () -> String?
) -> [String: Any] {
    let tStart = nowMs()
    let deadline = tStart + spec.timeoutSec * 1000.0
    var polls = 0
    var lastFailed: [String] = []
    var passed = false
    let needControl = (spec.ctrlMatcher != nil)

    while true {
        if cancelCheck() != nil {
            lastFailed = ["cancelled"]
            break
        }
        // G7: Enforce deadline before starting additional polls (always allow 1 poll for timeout:0).
        if polls > 0 && (spec.timeoutSec == 0.0 || nowMs() >= deadline) {
            break
        }
        polls += 1
        var failed: [String] = []
        // C2: Always re-resolve the live window via pickWindow so closed dialogs or newly opened windows are followed.
        let win = try? pickWindow(appElement: axApp, appName: appName, windowFilter: windowFilter).0
        if let w = win {
            // C1/G3/G6: Always scan all panes (allPanes: true) up to maxNodes so split-view sidebars are never missed
            // by either positive checks or absent checks even without --all-panes on the CLI.
            let res = scanWindow(window: w, allPanes: true, maxNodes: maxNodes, limit: maxNodes, allRoles: true, pruneAbove: nil, filter: nil)
            if needControl, let m = spec.ctrlMatcher {
                var matchedCtrl: ControlInfo? = nil
                for c in res.controls {
                    if !m(c) { continue }
                    if let expectedVal = spec.valueFilter {
                        let got = readAxFieldChecked(c.element, field: spec.field)
                        if got.error == .success {
                            let valOk = expectedVal.isEmpty ? got.value.isEmpty : got.value.contains(expectedVal)
                            if valOk { matchedCtrl = c; break }
                        }
                    } else {
                        matchedCtrl = c
                        break
                    }
                }
                if matchedCtrl == nil {
                    failed.append(spec.valueFilter != nil ? "value" : "control")
                }
            }
            if let needle = spec.textFilter {
                var found = false
                for c in res.controls {
                    if c.haystack.contains(needle) || c.title.contains(needle) || c.desc.contains(needle) {
                        found = true; break
                    }
                    let got = readAxFieldChecked(c.element, field: "auto")
                    if got.error == .success && got.value.contains(needle) {
                        found = true; break
                    }
                }
                if !found { failed.append("text") }
            }
            if let absNeedle = spec.absentFilter {
                let textBearingRoles: Set<String> = [
                    "AXStaticText", "AXTextField", "AXTextArea", "AXComboBox",
                    "AXSearchField", "AXWebArea", "AXCell", "AXRow", "AXLink", "AXHeading"
                ]
                var found = false
                var valueReadErrors = 0
                for c in res.controls {
                    if c.haystack.contains(absNeedle) || c.title.contains(absNeedle) || c.desc.contains(absNeedle) {
                        found = true; break
                    }
                    // G3/C6: Read AXValue explicitly; ignore benign .attributeUnsupported/.noValue/.illegalArgument
                    // and SwiftUI non-text-bearing .failure (-25200), while treating .cannotComplete and text-bearing .failure as hard errors.
                    let (valRaw, valErr) = fetchSingleAttributeChecked(c.element, kAXValueAttribute)
                    if valErr == .success {
                        if stringValue(of: valRaw).contains(absNeedle) { found = true; break }
                    } else if valErr != .attributeUnsupported && valErr != .noValue && valErr != .illegalArgument {
                        if valErr != .failure || textBearingRoles.contains(c.role) {
                            valueReadErrors += 1
                        }
                    }
                }
                if found || res.truncated || res.hitLimit || res.readErrors > 0 || valueReadErrors > 0 {
                    failed.append("absent")
                }
            }
        } else {
            failed.append("window")
        }
        lastFailed = failed
        if failed.isEmpty {
            // G7: Reject late passes after a non-zero timeout has already expired.
            if spec.timeoutSec > 0.0 && nowMs() > deadline {
                lastFailed = ["timeout"]
                break
            }
            passed = true
            break
        }
        if spec.timeoutSec == 0.0 || nowMs() >= deadline { break }
        let remMs = deadline - nowMs()
        if remMs <= 0 { break }
        usleep(useconds_t(min(50.0, remMs) * 1000.0))
    }
    return [
        "passed": passed,
        "waitedMs": Int((nowMs() - tStart).rounded()),
        "polls": polls,
        "failedChecks": lastFailed
    ]
}

func executeAxBatch(
    appSpec: String,
    parsed: [[String: Any]],
    stepOffset: Int,
    totalSteps: Int,
    prevCompletedReceipt: [[String: Any]],
    windowFilter: String?,
    allPanes: Bool,
    noActivate: Bool,
    allowSubmit: Bool,
    inspectAfter: Bool,
    inspectAllRoles: Bool,
    inspectQuery: String?,
    compactInspect: Bool,
    diffInspect: Bool,
    maxNodes: Int,
    doneWhen: AxDoneWhenSpec?,
    checkpointId: String?,
    stateDirOverride: String?,
    isResume: Bool,
    isDaemon: Bool,
    clientFd: Int32
) throws -> AxReturn {
    guard parsed.count <= 64 else {
        try fail("batch supports at most 64 steps per call (got \(parsed.count))", code: 1)
    }
    let allowedGetFields = Set(["auto", "AXValue", "AXTitle", "AXDescription", "AXEnabled", "AXRole", "AXSubrole", "AXIdentifier"])
    struct CompiledBatchStep {
        let op: String
        let allPanes: Bool
        let visible: Bool
        let strict: Bool
        let optional: Bool
        let allowSubmit: Bool
        let verify: Bool
        let idFilter: String?
        let roleFilter: String?
        let value: String
        let replaceStr: String?
        let withStr: String?
        let appendStr: String?
        let field: String
        let sleepMs: Double
        let matcher: ((ControlInfo) -> Bool)?
    }
    func parseOptBool(_ st: [String: Any], _ key: String, defaultVal: Bool, idx: Int) throws -> Bool {
        guard let raw = st[key] else { return defaultVal }
        guard let b = jsonStrictBool(raw) else {
            try fail("batch step \(idx) '\(key)' must be a JSON boolean", code: 1)
        }
        return b
    }
    var hasMutatingStep = false
    var compiledSteps: [CompiledBatchStep] = []
    compiledSteps.reserveCapacity(parsed.count)
    for (localIdx, st) in parsed.enumerated() {
        let idx = stepOffset + localIdx
        guard let op = st["op"] as? String, !op.isEmpty else {
            try fail("batch step \(idx) missing string 'op'", code: 1)
        }
        let stepAllPanes = try parseOptBool(st, "allPanes", defaultVal: allPanes, idx: idx)
        let stepVisible = try parseOptBool(st, "visible", defaultVal: false, idx: idx)
        let stepStrict = try parseOptBool(st, "strict", defaultVal: false, idx: idx)
        let stepOptional = try parseOptBool(st, "optional", defaultVal: false, idx: idx)
        let stepAllowSubmit = try parseOptBool(st, "allowSubmit", defaultVal: false, idx: idx)
        let stepVerify = try parseOptBool(st, "verify", defaultVal: true, idx: idx)
        switch op {
        case "click":
            hasMutatingStep = true
            let pat = st["pattern"] as? String ?? st["query"] as? String
            let idf = st["id"] as? String
            let rf = st["role"] as? String
            if (pat == nil || pat!.isEmpty) && (idf == nil || idf!.isEmpty) {
                try fail("batch step \(idx) (click) requires 'pattern'/'query' or 'id'", code: 1)
            }
            let m = try makeMatcher(pattern: pat, idFilter: idf, roleFilter: rf)
            compiledSteps.append(CompiledBatchStep(op: op, allPanes: stepAllPanes, visible: stepVisible, strict: stepStrict, optional: stepOptional, allowSubmit: stepAllowSubmit, verify: stepVerify, idFilter: idf, roleFilter: rf, value: "", replaceStr: nil, withStr: nil, appendStr: nil, field: "AXValue", sleepMs: 0, matcher: m))
        case "set":
            hasMutatingStep = true
            guard let valStr = st["value"] as? String else {
                try fail("batch step \(idx) (set) requires string 'value'", code: 1)
            }
            let pat = st["pattern"] as? String ?? st["query"] as? String
            let idf = st["id"] as? String
            let rf = st["role"] as? String
            if (pat == nil || pat!.isEmpty) && (idf == nil || idf!.isEmpty) && (rf == nil || rf!.isEmpty) {
                try fail("batch step \(idx) (set) requires 'pattern'/'query', 'id', or 'role'", code: 1)
            }
            let m = try makeMatcher(pattern: pat, idFilter: idf, roleFilter: rf)
            compiledSteps.append(CompiledBatchStep(op: op, allPanes: stepAllPanes, visible: stepVisible, strict: stepStrict, optional: false, allowSubmit: stepAllowSubmit, verify: stepVerify, idFilter: idf, roleFilter: rf, value: valStr, replaceStr: nil, withStr: nil, appendStr: nil, field: "AXValue", sleepMs: 0, matcher: m))
        case "edit":
            hasMutatingStep = true
            var repS: String? = nil
            var withS: String? = nil
            var appS: String? = nil
            if let rawRep = st["replace"] {
                guard let s = rawRep as? String, !s.isEmpty else {
                    try fail("batch step \(idx) (edit) 'replace' must be a non-empty string", code: 1)
                }
                repS = s
            }
            if let rawWith = st["with"] {
                guard let s = rawWith as? String else {
                    try fail("batch step \(idx) (edit) 'with' must be a string", code: 1)
                }
                withS = s
            }
            if let rawApp = st["append"] {
                guard let s = rawApp as? String else {
                    try fail("batch step \(idx) (edit) 'append' must be a string", code: 1)
                }
                appS = s
            }
            if (repS != nil) != (withS != nil) {
                try fail("batch step \(idx) (edit) requires both 'replace' and 'with' together", code: 1)
            }
            if repS == nil && appS == nil {
                try fail("batch step \(idx) (edit) requires 'replace'+'with' and/or 'append'", code: 1)
            }
            let pat = st["pattern"] as? String ?? st["query"] as? String
            let idf = st["id"] as? String
            let rf = st["role"] as? String
            if (pat == nil || pat!.isEmpty) && (idf == nil || idf!.isEmpty) && (rf == nil || rf!.isEmpty) {
                try fail("batch step \(idx) (edit) requires 'pattern'/'query', 'id', or 'role'", code: 1)
            }
            let m = try makeMatcher(pattern: pat, idFilter: idf, roleFilter: rf)
            compiledSteps.append(CompiledBatchStep(op: op, allPanes: stepAllPanes, visible: stepVisible, strict: stepStrict, optional: false, allowSubmit: stepAllowSubmit, verify: stepVerify, idFilter: idf, roleFilter: rf, value: "", replaceStr: repS, withStr: withS, appendStr: appS, field: "AXValue", sleepMs: 0, matcher: m))
        case "get":
            let pat = st["pattern"] as? String ?? st["query"] as? String
            let idf = st["id"] as? String
            let rf = st["role"] as? String
            if (pat == nil || pat!.isEmpty) && (idf == nil || idf!.isEmpty) && (rf == nil || rf!.isEmpty) {
                try fail("batch step \(idx) (get) requires 'pattern'/'query', 'id', or 'role'", code: 1)
            }
            let fld: String
            if let rawF = st["field"] {
                guard let fs = rawF as? String, allowedGetFields.contains(fs) else {
                    try fail("batch step \(idx) (get) unsupported field '\(rawF)'. Allowed: \(allowedGetFields.sorted().joined(separator: ", "))", code: 1)
                }
                fld = fs
            } else {
                fld = "AXValue"
            }
            let m = try makeMatcher(pattern: pat, idFilter: idf, roleFilter: rf)
            compiledSteps.append(CompiledBatchStep(op: op, allPanes: stepAllPanes, visible: stepVisible, strict: stepStrict, optional: false, allowSubmit: stepAllowSubmit, verify: stepVerify, idFilter: idf, roleFilter: rf, value: "", replaceStr: nil, withStr: nil, appendStr: nil, field: fld, sleepMs: 0, matcher: m))
        case "sleep":
            guard let ms = jsonStrictNumber(st["ms"]), ms >= 0, ms <= 5000 else {
                try fail("batch step \(idx) (sleep) requires numeric 'ms' in 0..5000", code: 1)
            }
            compiledSteps.append(CompiledBatchStep(op: op, allPanes: stepAllPanes, visible: stepVisible, strict: stepStrict, optional: false, allowSubmit: false, verify: false, idFilter: nil, roleFilter: nil, value: "", replaceStr: nil, withStr: nil, appendStr: nil, field: "AXValue", sleepMs: ms, matcher: nil))
        default:
            try fail("batch step \(idx) has unsupported op '\(op)' (supported: click, set, edit, get, sleep)", code: 1)
        }
    }
    try requireTrust()
    let cancelCheck = makeCancelCheck(isDaemon: isDaemon, clientFd: clientFd)
    let t0 = nowMs()
    // C8/G7: Resolve target app BEFORE pre-writing 'running' so a closed app on resume never locks the checkpoint.
    let resolved = try resolveApp(appSpec)
    let axApp = AXUIElementCreateApplication(resolved.pid)
    AXUIElementSetMessagingTimeout(axApp, 1.0)
    let appName = resolved.name
    let isBackgroundTarget = noActivate && (resolved.pid != currentFocusedPid())

    var ownLockFd: Int32 = -1
    if let cpId = checkpointId, !isResume {
        ownLockFd = try lockAxCheckpoint(cpId, stateDirOverride: stateDirOverride)
    }
    defer { unlockAxCheckpoint(ownLockFd) }

    if let cpId = checkpointId {
        // C8/G7: Pre-write running state before any mutation to verify writability and block blind replay on kill/timeout.
        if !saveAxCheckpoint(
            id: cpId, stateDirOverride: stateDirOverride, appSpec: appSpec, windowFilter: windowFilter,
            allPanes: allPanes, noActivate: noActivate, totalSteps: totalSteps, completedSteps: stepOffset,
            completedReceipt: prevCompletedReceipt, remainingSteps: parsed, out: nil, doneWhenRaw: doneWhen?.raw, isRunning: true
        ) {
            try fail("Failed to save running checkpoint '\(cpId)' before execution", code: 2)
        }
    }

    var lastStepWindow: AXUIElement? = nil
    var stepResults: [[String: Any]] = []
    var failedStep: Int? = nil
    var failErr: String? = nil
    var failCode = 3
    var didActivate = false
    var indeterminate = false

    let runBatchBody: () throws -> Void = {
        for (localIdx, step) in compiledSteps.enumerated() {
            let idx = stepOffset + localIdx
            // G14: Abort immediately if the client/MCP disconnected so delayed mutations never fire after timeout.
            if let reason = cancelCheck() {
                failedStep = idx; failErr = "Cancelled (\(reason)) before step \(idx)"; failCode = 2
                stepResults.append(["step": idx, "op": step.op, "ok": false, "error": failErr!])
                break
            }
            if step.op == "sleep" {
                let sEnd = nowMs() + step.sleepMs
                var cancelledSleep: String? = nil
                while nowMs() < sEnd {
                    if let reason = cancelCheck() { cancelledSleep = reason; break }
                    let remMs = sEnd - nowMs()
                    let sliceUs = useconds_t(min(25.0, max(1.0, remMs)) * 1000.0)
                    usleep(sliceUs)
                }
                if let reason = cancelledSleep {
                    failedStep = idx; failErr = "Cancelled (\(reason)) during sleep in step \(idx)"; failCode = 2
                    stepResults.append(["step": idx, "op": "sleep", "ok": false, "error": failErr!])
                    break
                }
                stepResults.append(["step": idx, "op": "sleep", "ok": true, "ms": Int(step.sleepMs.rounded())])
                continue
            }
            let win: AXUIElement
            do {
                (win, _) = try pickWindow(appElement: axApp, appName: appName, windowFilter: windowFilter)
            } catch let e as AxReturn {
                let payload = try? JSONSerialization.jsonObject(with: Data(e.stderr.utf8)) as? [String: Any]
                let msg = payload?["error"] as? String ?? (e.stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "No window available in step \(idx)" : e.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
                failedStep = idx; failErr = msg; failCode = Int(e.code)
                stepResults.append(["step": idx, "op": step.op, "ok": false, "error": msg])
                break
            }
            lastStepWindow = win
            let matcher = step.matcher!
            let checkAmbig = step.strict || step.idFilter != nil
            if step.op == "click" {
                let res = scanWindow(window: win, allPanes: step.allPanes, maxNodes: maxNodes, limit: checkAmbig ? 2 : 1, allRoles: (step.idFilter != nil || step.roleFilter != nil), pruneAbove: step.visible ? 0 : nil, filter: matcher)
                if res.controls.isEmpty {
                    if step.optional && !res.truncated && res.readErrors == 0 {
                        stepResults.append(["step": idx, "op": "click", "ok": true, "skipped": true])
                        continue
                    }
                    if step.optional {
                        failedStep = idx; failErr = "Scan incomplete (truncated=\(res.truncated), readErrors=\(res.readErrors)); refusing optional skip in step \(idx)"; failCode = 4
                    } else {
                        failedStep = idx; failErr = "No control matched in step \(idx)"; failCode = 3
                    }
                    stepResults.append(["step": idx, "op": "click", "ok": false, "error": failErr!])
                    break
                }
                if checkAmbig && (res.controls.count > 1 || res.truncated || res.readErrors > 0) {
                    failedStep = idx; failErr = "Ambiguous or incomplete scan in step \(idx)"; failCode = 4
                    stepResults.append(["step": idx, "op": "click", "ok": false, "error": failErr!])
                    break
                }
                let target = res.controls[0]
                let stepAllow = allowSubmit && step.allowSubmit
                var isDestructive = axIsDestructiveLabel(target.haystack)
                if !isDestructive && !target.id.isEmpty {
                    isDestructive = axIsDestructiveLabel(target.id) || axIsDestructiveLabel(normalizeAxIdentifierForGuard(target.id))
                }
                if !isDestructive {
                    let (helpRaw, helpErr) = fetchSingleAttributeChecked(target.element, kAXHelpAttribute)
                    if helpErr == .success {
                        let helpStr = stringValue(of: helpRaw)
                        if !helpStr.isEmpty && axIsDestructiveLabel(helpStr) {
                            isDestructive = true
                        }
                    }
                }
                if !stepAllow && isDestructive {
                    let guardLbl = target.haystack.isEmpty ? target.id : target.haystack
                    failedStep = idx; failErr = "SUBMIT_GUARD: destructive control '\(guardLbl)' blocked without --allow-submit and step allowSubmit:true"; failCode = 4
                    stepResults.append(["step": idx, "op": "click", "ok": false, "blocked": true, "reason": "SUBMIT_GUARD", "label": guardLbl])
                    break
                }
                // G14: Re-check cancellation right before activating or pressing after potentially slow scanWindow/attribute reads.
                if let reason = cancelCheck() {
                    failedStep = idx; failErr = "Cancelled (\(reason)) before click in step \(idx)"; failCode = 2
                    stepResults.append(["step": idx, "op": "click", "ok": false, "error": failErr!])
                    break
                }
                if !noActivate && !didActivate {
                    _ = AXUIElementSetAttributeValue(axApp, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
                    _ = resolved.runningApp?.activate(options: [])
                    didActivate = true
                    // G14: Re-check cancellation right after activation before AXPress in case activation blocked past MCP timeout.
                    if let reason = cancelCheck() {
                        failedStep = idx; failErr = "Cancelled (\(reason)) after activate before click in step \(idx)"; failCode = 2
                        stepResults.append(["step": idx, "op": "click", "ok": false, "error": failErr!])
                        break
                    }
                }
                let pressErr = AXUIElementPerformAction(target.element, kAXPressAction as CFString)
                _ = gStateStore.bumpEpoch(for: resolved.pid)
                if pressErr != .success {
                    // C16: .cannotComplete can occur after AXPress triggered a modal/timeout; refuse blind replay on resume.
                    if pressErr == .cannotComplete { indeterminate = true }
                    failedStep = idx; failErr = "AXPress failed with AXError \(pressErr.rawValue) on '\(target.haystack)'"; failCode = 3
                    stepResults.append(["step": idx, "op": "click", "ok": false, "error": failErr!])
                    break
                }
                stepResults.append(["step": idx, "op": "click", "ok": true, "matched": target.haystack, "role": target.role, "id": target.id])
            } else if step.op == "set" {
                let newVal = step.value
                let res = scanWindow(window: win, allPanes: step.allPanes, maxNodes: maxNodes, limit: checkAmbig ? 2 : 1, allRoles: true, pruneAbove: step.visible ? 0 : nil, filter: matcher)
                if res.controls.isEmpty {
                    failedStep = idx; failErr = "No element matched for set in step \(idx)"; failCode = 3
                    stepResults.append(["step": idx, "op": "set", "ok": false, "error": failErr!])
                    break
                }
                if checkAmbig && (res.controls.count > 1 || res.truncated || res.readErrors > 0) {
                    failedStep = idx; failErr = "Ambiguous or incomplete scan for set in step \(idx)"; failCode = 4
                    stepResults.append(["step": idx, "op": "set", "ok": false, "error": failErr!])
                    break
                }
                let target = res.controls[0]
                if let reason = cancelCheck() {
                    failedStep = idx; failErr = "Cancelled (\(reason)) before set in step \(idx)"; failCode = 2
                    stepResults.append(["step": idx, "op": "set", "ok": false, "error": failErr!])
                    break
                }
                let setErr = AXUIElementSetAttributeValue(target.element, kAXValueAttribute as CFString, newVal as CFTypeRef)
                _ = gStateStore.bumpEpoch(for: resolved.pid)
                if setErr != .success {
                    // G22: Match edit's indeterminate handling when AXSetValue outcome is unknown (.cannotComplete).
                    if setErr == .cannotComplete { indeterminate = true }
                    failedStep = idx; failErr = "AXSetValue failed with AXError \(setErr.rawValue)"; failCode = 3
                    stepResults.append(["step": idx, "op": "set", "ok": false, "error": failErr!])
                    break
                }
                var verified = false
                var readBack = newVal
                if step.verify {
                    let waitStart = nowMs()
                    while nowMs() - waitStart < 300.0 {
                        let (raw, rErr) = fetchSingleAttributeChecked(target.element, kAXValueAttribute)
                        if rErr == .success {
                            readBack = stringValue(of: raw)
                            if readBack == newVal { verified = true; break }
                        }
                        usleep(25_000)
                    }
                }
                let stepOk = !step.verify || verified
                var entry: [String: Any] = ["step": idx, "op": "set", "ok": stepOk, "matched": target.haystack, "role": target.role, "verified": verified]
                if !stepOk {
                    // G22: AXSetValue already wrote to the field; refuse blind replay on resume.
                    indeterminate = true
                    entry["readBack"] = readBack
                    failedStep = idx; failErr = "set verification mismatch in step \(idx)"; failCode = 3
                }
                stepResults.append(entry)
                if !stepOk { break }
            } else if step.op == "edit" {
                let res = scanWindow(window: win, allPanes: step.allPanes, maxNodes: maxNodes, limit: checkAmbig ? 2 : 1, allRoles: true, pruneAbove: step.visible ? 0 : nil, filter: matcher)
                if res.controls.isEmpty {
                    failedStep = idx; failErr = "No element matched for edit in step \(idx)"; failCode = 3
                    stepResults.append(["step": idx, "op": "edit", "ok": false, "error": failErr!])
                    break
                }
                if checkAmbig && (res.controls.count > 1 || res.truncated || res.readErrors > 0) {
                    failedStep = idx; failErr = "Ambiguous or incomplete scan for edit in step \(idx)"; failCode = 4
                    stepResults.append(["step": idx, "op": "edit", "ok": false, "error": failErr!])
                    break
                }
                let target = res.controls[0]
                let (curRaw, curErr) = fetchSingleAttributeChecked(target.element, kAXValueAttribute)
                if curErr != .success && curErr != .noValue {
                    failedStep = idx; failErr = "Failed to read AXValue before edit in step \(idx) (AXError \(curErr.rawValue))"; failCode = 3
                    stepResults.append(["step": idx, "op": "edit", "ok": false, "error": failErr!])
                    break
                }
                var nextVal = stringValue(of: curRaw)
                if let rep = step.replaceStr, let withS = step.withStr {
                    if !rep.isEmpty && !nextVal.contains(rep) {
                        // C12/G4: Never embed raw replace payload into error strings that may land in checkpoints.
                        failedStep = idx; failErr = "edit replace target not found in step \(idx)"; failCode = 3
                        stepResults.append(["step": idx, "op": "edit", "ok": false, "error": failErr!])
                        break
                    }
                    if !rep.isEmpty { nextVal = nextVal.replacingOccurrences(of: rep, with: withS) }
                }
                if let appS = step.appendStr { nextVal += appS }
                if let reason = cancelCheck() {
                    failedStep = idx; failErr = "Cancelled (\(reason)) before edit in step \(idx)"; failCode = 2
                    stepResults.append(["step": idx, "op": "edit", "ok": false, "error": failErr!])
                    break
                }
                let setErr = AXUIElementSetAttributeValue(target.element, kAXValueAttribute as CFString, nextVal as CFTypeRef)
                _ = gStateStore.bumpEpoch(for: resolved.pid)
                if setErr != .success {
                    if setErr == .cannotComplete { indeterminate = true }
                    failedStep = idx; failErr = "AXSetValue failed in edit step \(idx) with AXError \(setErr.rawValue)"; failCode = 3
                    stepResults.append(["step": idx, "op": "edit", "ok": false, "error": failErr!])
                    break
                }
                var verified = false
                var readBack = nextVal
                if step.verify {
                    let waitStart = nowMs()
                    while nowMs() - waitStart < 300.0 {
                        let (raw, rErr) = fetchSingleAttributeChecked(target.element, kAXValueAttribute)
                        if rErr == .success {
                            readBack = stringValue(of: raw)
                            if readBack == nextVal { verified = true; break }
                        }
                        usleep(25_000)
                    }
                }
                let stepOk = !step.verify || verified
                var entry: [String: Any] = ["step": idx, "op": "edit", "ok": stepOk, "matched": target.haystack, "role": target.role, "value": readBack, "verified": verified]
                if !stepOk {
                    // C16: AXSetValue already wrote to the field (e.g. app normalized an append); refuse blind replay on resume.
                    indeterminate = true
                    entry["readBack"] = readBack
                    failedStep = idx; failErr = "edit verification mismatch in step \(idx)"; failCode = 3
                }
                stepResults.append(entry)
                if !stepOk { break }
            } else if step.op == "get" {
                let res = scanWindow(window: win, allPanes: step.allPanes, maxNodes: maxNodes, limit: checkAmbig ? 2 : 1, allRoles: true, pruneAbove: step.visible ? 0 : nil, filter: matcher)
                if res.controls.isEmpty {
                    failedStep = idx; failErr = "No element matched for get in step \(idx)"; failCode = 3
                    stepResults.append(["step": idx, "op": "get", "ok": false, "error": failErr!])
                    break
                }
                if checkAmbig && (res.controls.count > 1 || res.truncated || res.readErrors > 0) {
                    failedStep = idx; failErr = "Ambiguous or incomplete scan for get in step \(idx)"; failCode = 4
                    stepResults.append(["step": idx, "op": "get", "ok": false, "error": failErr!])
                    break
                }
                let target = res.controls[0]
                let got = readAxFieldChecked(target.element, field: step.field)
                if got.error != .success {
                    failedStep = idx; failErr = "Failed to read \(step.field) in step \(idx) (AXError \(got.error.rawValue))"; failCode = 3
                    stepResults.append(["step": idx, "op": "get", "ok": false, "error": failErr!])
                    break
                }
                stepResults.append(["step": idx, "op": "get", "ok": true, "matched": target.haystack, "role": target.role, "field": got.field, "value": got.value])
            }
        }
    }

    do {
        if hasMutatingStep && !noActivate {
            try withOsInputLock {
                try gStateStore.withPidMutationLock(resolved.pid) {
                    try runBatchBody()
                }
            }
        } else {
            try gStateStore.withPidMutationLock(resolved.pid) {
                try runBatchBody()
            }
        }
    } catch {
        // C8/G7: If acquiring a lock threw before any step ran, restore non-running resumable state.
        if let cpId = checkpointId, stepResults.isEmpty {
            let restoreOut: [String: Any] = [
                "ok": false,
                "error": (parsed.isEmpty && doneWhen != nil) ? "DONE_WHEN_FAILED" : "Interrupted before step execution"
            ]
            _ = saveAxCheckpoint(
                id: cpId, stateDirOverride: stateDirOverride, appSpec: appSpec, windowFilter: windowFilter,
                allPanes: allPanes, noActivate: noActivate, totalSteps: totalSteps, completedSteps: stepOffset,
                completedReceipt: prevCompletedReceipt, remainingSteps: parsed, out: restoreOut, doneWhenRaw: doneWhen?.raw, isRunning: false
            )
        }
        throw error
    }

    var doneWhenResult: [String: Any]? = nil
    var doneWhenFailed = false
    if failedStep == nil, let dw = doneWhen {
        let dwRes = evaluateAxDoneWhen(
            axApp: axApp, appName: appName,
            windowFilter: windowFilter, maxNodes: maxNodes, spec: dw, cancelCheck: cancelCheck
        )
        doneWhenResult = dwRes
        if (dwRes["passed"] as? Bool) != true {
            doneWhenFailed = true
            failErr = "DONE_WHEN_FAILED"
            failCode = 3
        }
    }

    let overallOk = (failedStep == nil && !doneWhenFailed)
    var out: [String: Any] = [
        "ok": overallOk,
        "app": appName,
        "pid": Int(resolved.pid),
        "steps": stepResults,
        "totalMs": Int((nowMs() - t0).rounded())
    ]
    if indeterminate { out["indeterminate"] = true }
    if let dwr = doneWhenResult { out["doneWhen"] = dwr }
    if let fs = failedStep {
        out["failedStep"] = fs
        out["error"] = failErr ?? "Batch step failed"
    } else if doneWhenFailed {
        out["error"] = "DONE_WHEN_FAILED"
    }

    if inspectAfter && (failedStep == nil || doneWhenFailed) {
        var options = InspectOptions()
        options.allPanes = allPanes
        options.allRoles = inspectAllRoles
        options.query = inspectQuery
        options.compact = compactInspect
        options.diff = diffInspect
        options.maxNodes = maxNodes
        do {
            let obsWin: AXUIElement? = isBackgroundTarget ? lastStepWindow : nil
            let obs = try observeWindow(resolved: resolved, window: obsWin, windowFilter: obsWin == nil ? windowFilter : nil, options: options, isDaemon: isDaemon, settleMs: 300)
            out["observation"] = obs.compactText ?? obs.dict
        } catch let e as AxReturn {
            out["observation"] = NSNull()
            let payload = try? JSONSerialization.jsonObject(with: Data(e.stderr.utf8)) as? [String: Any]
            out["observationError"] = payload?["error"] as? String ?? e.stderr
        }
    }

    if let cpId = checkpointId {
        var newOk = 0
        for sr in stepResults {
            if let fs = failedStep, let si = sr["step"] as? Int, si >= fs { break }
            if (sr["ok"] as? Bool) == true { newOk += 1 } else { break }
        }
        let newCompleted = stepOffset + newOk
        let remSteps = newOk < parsed.count ? Array(parsed[newOk...]) : []
        // G16: Append only the succeeded prefix of stepResults so failed retries do not accumulate in completedReceipt.
        var mergedRec = Array(prevCompletedReceipt.prefix(stepOffset))
        mergedRec.append(contentsOf: stepResults.prefix(newOk))
        let saved = saveAxCheckpoint(
            id: cpId, stateDirOverride: stateDirOverride, appSpec: appSpec, windowFilter: windowFilter, allPanes: allPanes, noActivate: noActivate,
            totalSteps: totalSteps, completedSteps: newCompleted, completedReceipt: mergedRec,
            remainingSteps: remSteps, out: out, doneWhenRaw: doneWhen?.raw, isRunning: false
        )
        if saved {
            out["checkpointId"] = cpId
            if isResume {
                out["resumedFromStep"] = stepOffset
                out["completedSteps"] = newCompleted
                out["totalSteps"] = totalSteps
            }
        } else {
            // G7: Never hide checkpoint save failure behind compact ok; report exact completedSteps and fail with exit 2.
            out["ok"] = false
            out["checkpointError"] = "failed to save checkpoint"
            out["completedSteps"] = newCompleted
            out["totalSteps"] = totalSteps
            let data = try JSONSerialization.data(withJSONObject: out, options: [.sortedKeys])
            let s = (String(data: data, encoding: .utf8) ?? "{\"ok\":false}") + "\n"
            return AxReturn(code: 2, stdout: s, stderr: "")
        }
    }

    if !overallOk {
        let data = try JSONSerialization.data(withJSONObject: out, options: [.sortedKeys])
        let s = (String(data: data, encoding: .utf8) ?? "{\"ok\":false}") + "\n"
        return AxReturn(code: Int32(failCode), stdout: s, stderr: "")
    }
    if compactInspect && !inspectAfter {
        let lead = isResume ? "resume ok" : "ok"
        let dwTag = doneWhenResult != nil ? " [done-when ok]" : ""
        var summary = "\(lead) app=\(escapeCompactField(appName)) steps=\(stepResults.count) ms=\(Int((nowMs() - t0).rounded()))\(dwTag)"
        var extraLines: [String] = []
        for sr in stepResults {
            if let sop = sr["op"] as? String, let idx = sr["step"] as? Int {
                if sop == "get" {
                    let fld = sr["field"] as? String ?? "AXValue"
                    let val = escapeCompactField(sr["value"] as? String ?? "")
                    extraLines.append("[\(idx)] get \(fld)=\"\(val)\"")
                } else if sop == "edit" {
                    let val = escapeCompactField(sr["value"] as? String ?? "")
                    extraLines.append("[\(idx)] edit value=\"\(val)\"")
                }
            }
        }
        if !extraLines.isEmpty { summary += "\n" + extraLines.joined(separator: "\n") }
        return AxReturn(code: 0, stdout: summary + "\n", stderr: "")
    }
    let data = try JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys])
    let s = (String(data: data, encoding: .utf8) ?? "{}") + "\n"
    return AxReturn(code: 0, stdout: s, stderr: "")
}

func dispatchAx(_ rawArgs: [String], isDaemon: Bool, clientFd: Int32 = -1, clientCwd: String? = nil, clientStdin: String? = nil) -> AxReturn {
    var args = rawArgs
    var stateDirOverride: String? = nil
    if args.count >= 3 && (args[0] == "batch" || args[0] == "inspect-resume" || args[0] == "resume") && args[1] == "--state-dir" {
        stateDirOverride = args[2]
        args.removeSubrange(1...2)
    }
    guard let cmd = args.first, cmd != "help" else {
        return AxReturn(code: 0, stdout: usage() + "\n", stderr: "")
    }
    for a in args {
        if a == "--" { break }
        if a == "-h" || a == "--help" {
            return AxReturn(code: 0, stdout: usage() + "\n", stderr: "")
        }
    }
    if cmd == "--version" || cmd == "-v" || cmd == "version" {
        if args.count > 1 {
            return AxReturn(code: 1, stdout: "", stderr: jsonString(["ok": false, "error": "Unknown argument: \(args[1])"], pretty: false) + "\n")
        }
        return AxReturn(code: 0, stdout: jsonString(["ok": true, "tool": "mac-ax-ctl", "version": MAC_USE_VERSION, "backend": "swift-ax"], pretty: true) + "\n", stderr: "")
    }
    if cmd == "daemon" {
        if args.count > 2 {
            return AxReturn(code: 1, stdout: "", stderr: jsonString(["ok": false, "error": "Unknown flag or extra argument for daemon: \(args[2])"], pretty: false) + "\n")
        }
        let action = args.count >= 2 ? args[1] : "status"
        if action == "status" {
            gState.lock.lock()
            let reqs = gState.requests
            let now = ProcessInfo.processInfo.systemUptime
            let idle = now - gState.lastActivity
            let up = now - gState.startedAt
            let ver = gState.versionStamp
            let sock = gState.socketPath
            let cleanups = gState.inputCleanupCount
            let lastCleanup = gState.lastCleanupSummary
            gState.lock.unlock()
            var obj: [String: Any] = [
                "ok": true,
                "running": isDaemon,
                "pid": Int(getpid()),
                "backend": "swift-ax-daemon",
                "requests": reqs,
                "uptimeSec": Int(up.rounded()),
                "idleSec": Int(idle.rounded()),
                "version": ver,
                "socket": sock,
                "states": gStateStore.count(),
                "rssKb": processRssKb(),
                "openFds": processOpenFdCount(),
                "inputCleanups": cleanups
            ]
            if let lc = lastCleanup {
                obj["lastCleanup"] = lc
            }
            return AxReturn(code: 0, stdout: jsonString(obj, pretty: true) + "\n", stderr: "")
        }
        if action == "stop" {
            gState.signalStop()
            return AxReturn(code: 0, stdout: jsonString(["ok": true, "stopped": true], pretty: true) + "\n", stderr: "")
        }
        return AxReturn(code: 1, stdout: "", stderr: jsonString(["ok": false, "error": "Usage: mac-ax-ctl daemon <status|stop|restart>"], pretty: false) + "\n")
    }
    do {
        switch cmd {
        case "doctor":
            if args.count > 1 {
                try fail("Unknown flag '\(args[1])' for doctor", code: 1)
            }
            try printJSON([
                "ok": true,
                "trusted": AXIsProcessTrusted(),
                "backend": "swift-ax"
            ])

        case "apps":
            var appFilter: String? = nil
            var compact = false
            var stopFlags = false
            var ai = 1
            while ai < args.count {
                let arg = args[ai]
                if !stopFlags && arg == "--" { stopFlags = true; ai += 1; continue }
                if !stopFlags && arg == "--compact" { compact = true; ai += 1; continue }
                if !stopFlags && arg.hasPrefix("-") {
                    try fail("Unknown flag '\(arg)' for apps", code: 1)
                }
                if appFilter == nil { appFilter = arg }
                else { try fail("Unexpected extra argument '\(arg)' for apps", code: 1) }
                ai += 1
            }
            try requireTrust()
            let frontPid = currentFocusedPid()
            var apps = liveRunningApplications().filter { $0.activationPolicy == .regular }
            if let flt = appFilter?.trimmingCharacters(in: .whitespacesAndNewlines), !flt.isEmpty {
                let low = flt.lowercased()
                let exact = apps.filter { ($0.localizedName ?? "").lowercased() == low || ($0.bundleIdentifier ?? "").lowercased() == low }
                apps = exact.isEmpty ? apps.filter { ($0.localizedName ?? "").lowercased().contains(low) || ($0.bundleIdentifier ?? "").lowercased().contains(low) } : exact
            }
            final class AppResultsBox: @unchecked Sendable {
                let lock = NSLock()
                var items: [[String: Any]?]
                init(count: Int) { self.items = Array(repeating: nil, count: count) }
                func set(_ idx: Int, _ val: [String: Any]) {
                    lock.lock(); items[idx] = val; lock.unlock()
                }
            }
            let box = AppResultsBox(count: apps.count)
            DispatchQueue.concurrentPerform(iterations: apps.count) { idx in
                let app = apps[idx]
                let name = app.localizedName ?? app.bundleIdentifier ?? "Unknown"
                let pid = app.processIdentifier
                let axApp = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(axApp, 0.4)
                var titles: [String] = []
                if let wins = fetchSingleAttribute(axApp, kAXWindowsAttribute) as? [AXUIElement] {
                    for win in wins {
                        guard let attrs = fetchAttributesCF(win, winTitleSubroleCFArray, count: 2) else { continue }
                        let title = stringValue(of: attrs[0])
                        let subrole = stringValue(of: attrs[1])
                        if subrole == "AXDesktop" || (title.isEmpty && subrole != "AXStandardWindow") { continue }
                        titles.append(title)
                    }
                }
                let entry: [String: Any] = [
                    "name": name,
                    "pid": Int(pid),
                    "frontmost": pid == frontPid,
                    "windows": titles
                ]
                box.set(idx, entry)
            }
            let list = box.items.compactMap { $0 }
            if compact {
                var lines: [String] = []
                for entry in list {
                    let nm = escapeCompactField(entry["name"] as? String ?? "")
                    let pid = entry["pid"] as? Int ?? 0
                    let fm = (entry["frontmost"] as? Bool ?? false) ? "*" : ""
                    let wins = (entry["windows"] as? [String] ?? []).map { "\"\(escapeCompactField($0))\"" }
                    let wStr = wins.isEmpty ? "" : " " + wins.joined(separator: " | ")
                    lines.append("\(nm) pid=\(pid)\(fm)\(wStr)")
                }
                throw AxReturn(code: 0, stdout: lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n"), stderr: "")
            }
            try printJSON(list)

        case "launch":
            var targetSpec: String? = nil
            var activateApp = false
            var hideApp = false
            var stopFlags = false
            var i = 1
            while i < args.count {
                let a = args[i]
                if !stopFlags && a == "--" { stopFlags = true; i += 1; continue }
                if !stopFlags {
                    switch a {
                    case "--activate": activateApp = true; i += 1; continue
                    case "--hide": hideApp = true; i += 1; continue
                    default:
                        if a.hasPrefix("-") { try fail("Unknown flag '\(a)' for launch", code: 1) }
                    }
                }
                if targetSpec == nil {
                    targetSpec = a
                } else {
                    try fail("Unexpected extra argument '\(a)' for launch", code: 1)
                }
                i += 1
            }
            guard let rawTarget = targetSpec?.trimmingCharacters(in: .whitespacesAndNewlines), !rawTarget.isEmpty else {
                try fail("Usage: mac-ax-ctl launch <AppName|BundleId|Path.app> [--activate] [--hide]", code: 1)
            }
            let t0 = nowMs()
            let lower = rawTarget.lowercased()
            var targetStdPathLower: String? = nil
            var targetAppURL: URL? = nil
            if rawTarget.contains("/") || rawTarget.hasPrefix("~") {
                let p = try resolveClientPath(rawTarget, cwd: clientCwd)
                let stdURL = URL(fileURLWithPath: p).resolvingSymlinksInPath().standardizedFileURL
                let stdPath = stdURL.path
                targetStdPathLower = stdPath.lowercased()
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: stdPath, isDirectory: &isDir), isDir.boolValue, stdPath.lowercased().hasSuffix(".app") {
                    targetAppURL = stdURL
                }
            }
            let bareLower = lower.hasSuffix(".app") ? String(lower.dropLast(4)) : lower

            // Check if already running first so we never steal foreground focus when !activateApp.
            // Prioritize .regular apps ahead of .accessory/.prohibited helpers.
            let allRunning = liveRunningApplications().filter { !$0.isTerminated }
            let orderedRunning = allRunning.filter { $0.activationPolicy == .regular } + allRunning.filter { $0.activationPolicy != .regular }
            let running = orderedRunning.first { app in
                if let wantPath = targetStdPathLower {
                    if let bp = app.bundleURL?.resolvingSymlinksInPath().standardizedFileURL.path.lowercased(), bp == wantPath { return true }
                    return false
                }
                if let bid = app.bundleIdentifier?.lowercased(), bid == lower { return true }
                if let nm = app.localizedName?.lowercased(), nm == bareLower { return true }
                if let u = app.bundleURL {
                    let bn = u.deletingPathExtension().lastPathComponent.lowercased()
                    if bn == bareLower { return true }
                }
                return false
            }
            if let existing = running {
                var didAct = false
                var didHide = false
                if activateApp {
                    didAct = existing.activate(options: [])
                    if !didAct {
                        try fail("macOS rejected activation for '\(existing.localizedName ?? rawTarget)'", code: 2)
                    }
                } else if hideApp {
                    didHide = existing.hide()
                    if !didHide {
                        try fail("macOS rejected hiding '\(existing.localizedName ?? rawTarget)'", code: 2)
                    }
                }
                try printJSON([
                    "ok": true,
                    "app": existing.localizedName ?? rawTarget,
                    "pid": Int(existing.processIdentifier),
                    "bundleId": existing.bundleIdentifier ?? "",
                    "alreadyRunning": true,
                    "activated": didAct,
                    "hidden": didHide,
                    "ms": Int((nowMs() - t0).rounded())
                ])
                break
            }

            // Resolve application bundle URL
            var appURL: URL? = targetAppURL
            if appURL == nil && targetStdPathLower == nil {
                appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: rawTarget)
            }
            if appURL == nil && targetStdPathLower == nil {
                let wantName = lower.hasSuffix(".app") ? rawTarget : "\(rawTarget).app"
                let wantLower = wantName.lowercased()
                let searchDirs = [
                    "/System/Applications",
                    "/System/Applications/Utilities",
                    "/System/Library/CoreServices",
                    "/Applications",
                    NSHomeDirectory() + "/Applications",
                ]
                for dir in searchDirs {
                    let direct = (dir as NSString).appendingPathComponent(wantName)
                    var isDir: ObjCBool = false
                    if FileManager.default.fileExists(atPath: direct, isDirectory: &isDir), isDir.boolValue {
                        appURL = URL(fileURLWithPath: direct)
                        break
                    }
                    if let entries = try? FileManager.default.contentsOfDirectory(atPath: dir) {
                        if let hit = entries.first(where: { $0.lowercased() == wantLower }) {
                            let full = (dir as NSString).appendingPathComponent(hit)
                            if FileManager.default.fileExists(atPath: full, isDirectory: &isDir), isDir.boolValue {
                                appURL = URL(fileURLWithPath: full)
                                break
                            }
                        }
                    }
                }
            }
            guard let resolvedURL = appURL else {
                try fail("Application '\(rawTarget)' not found", code: 3)
            }

            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = activateApp
            cfg.hides = hideApp && !activateApp
            cfg.addsToRecentItems = false

            final class LaunchBox: @unchecked Sendable {
                var app: NSRunningApplication? = nil
                var err: Error? = nil
            }
            let lbox = LaunchBox()
            let sem = DispatchSemaphore(value: 0)
            NSWorkspace.shared.openApplication(at: resolvedURL, configuration: cfg) { launchedApp, openErr in
                lbox.app = launchedApp
                lbox.err = openErr
                sem.signal()
            }
            if sem.wait(timeout: .now() + 8.0) == .timedOut {
                try fail("Timed out launching '\(rawTarget)'", code: 2)
            }
            if let e = lbox.err {
                try fail("Failed to launch '\(rawTarget)': \(e.localizedDescription)", code: 2)
            }
            let launched = lbox.app
            try printJSON([
                "ok": true,
                "app": launched?.localizedName ?? resolvedURL.deletingPathExtension().lastPathComponent,
                "pid": Int(launched?.processIdentifier ?? 0),
                "bundleId": launched?.bundleIdentifier ?? "",
                "path": resolvedURL.path,
                "alreadyRunning": false,
                "activated": activateApp,
                "hidden": hideApp && !activateApp,
                "ms": Int((nowMs() - t0).rounded())
            ])

        case "inspect":
            guard args.count >= 2 else {
                try fail("Usage: mac-ax-ctl inspect <AppName|pid:N> [--all-panes] [--limit 80] [--max-nodes 4000] [--window <substr>] [--query <regex>] [--all-roles] [--all-rows] [--enable-ax] [--compact] [--diff] [--state-ttl 60]")
            }
            let appSpec = args[1]
            if appSpec.hasPrefix("-") {
                try fail("Unknown flag '\(appSpec)' for inspect", code: 1)
            }
            var options = InspectOptions()
            var windowFilter: String? = nil
            var i = 2
            while i < args.count {
                switch args[i] {
                case "--all-panes": options.allPanes = true
                case "--all-roles": options.allRoles = true
                case "--all-rows": options.allRows = true
                case "--enable-ax": options.enableAx = true
                case "--compact": options.compact = true
                case "--diff": options.diff = true
                case "--limit":
                    i += 1
                    guard i < args.count, let v = Int(args[i]), v > 0 else {
                        try fail("Invalid value for --limit", code: 1)
                    }
                    options.limit = v
                case "--max-nodes":
                    i += 1
                    guard i < args.count, let v = Int(args[i]), v > 0 else {
                        try fail("Invalid value for --max-nodes", code: 1)
                    }
                    options.maxNodes = v
                case "--window":
                    i += 1
                    guard i < args.count else {
                        try fail("Missing value for --window", code: 1)
                    }
                    windowFilter = args[i]
                case "--query":
                    i += 1
                    guard i < args.count, !args[i].isEmpty else {
                        try fail("Missing value for --query", code: 1)
                    }
                    options.query = args[i]
                case "--state-ttl":
                    i += 1
                    guard i < args.count else {
                        try fail("Missing value for --state-ttl", code: 1)
                    }
                    options.stateTtlSec = try parseStateTtlSec(args[i])
                default:
                    try fail("Unknown flag '\(args[i])' for inspect", code: 1)
                }
                i += 1
            }
            try requireTrust()
            let obs = try observeWindow(resolved: try resolveApp(appSpec), windowFilter: windowFilter, options: options, isDaemon: isDaemon)
            if let text = obs.compactText {
                throw AxReturn(code: 0, stdout: text, stderr: "")
            }
            try printJSON(obs.dict)

        case "click":
            guard args.count >= 2 else {
                try fail("Usage: mac-ax-ctl click <AppName|pid:N> [<regex>] [--id <axId>] [--role <role>] [--all-panes] [--window <substr>] [--strict] [--visible] [--no-activate] [--inspect] [--state-id <id>]")
            }
            let appSpec = args[1]
            if appSpec.hasPrefix("-") {
                try fail("Unknown flag '\(appSpec)' for click", code: 1)
            }
            var pattern: String? = nil
            var idFilter: String? = nil
            var roleFilter: String? = nil
            var windowFilter: String? = nil
            var stateId: String? = nil
            var allPanes = false
            var strict = false
            var visibleOnly = false
            var noActivate = false
            var inspectAfter = false
            var inspectAllRoles = false
            var inspectQuery: String? = nil
            var compactInspect = false
            var diffInspect = false
            var maxNodes = 4000
            var stopFlags = false
            var i = 2
            while i < args.count {
                if !stopFlags && args[i] == "--" { stopFlags = true; i += 1; continue }
                if !stopFlags {
                    switch args[i] {
                    case "--all-panes": allPanes = true; i += 1; continue
                    case "--all-roles": inspectAllRoles = true; i += 1; continue
                    case "--strict": strict = true; i += 1; continue
                    case "--visible": visibleOnly = true; i += 1; continue
                    case "--no-activate": noActivate = true; i += 1; continue
                    case "--inspect": inspectAfter = true; i += 1; continue
                    case "--compact": compactInspect = true; i += 1; continue
                    case "--diff": diffInspect = true; i += 1; continue
                    case "--query":
                        i += 1
                        guard i < args.count, !args[i].isEmpty else { try fail("Missing value for --query", code: 1) }
                        inspectQuery = args[i]; i += 1; continue
                    case "--id":
                        i += 1
                        guard i < args.count else { try fail("Missing value for --id", code: 1) }
                        idFilter = args[i]; i += 1; continue
                    case "--role":
                        i += 1
                        guard i < args.count else { try fail("Missing value for --role", code: 1) }
                        roleFilter = args[i]; i += 1; continue
                    case "--window":
                        i += 1
                        guard i < args.count else { try fail("Missing value for --window", code: 1) }
                        windowFilter = args[i]; i += 1; continue
                    case "--state-id":
                        i += 1
                        guard i < args.count, !args[i].isEmpty else {
                            try fail("Missing value for --state-id", code: 1)
                        }
                        stateId = args[i]; i += 1; continue
                    case "--max-nodes":
                        i += 1
                        guard i < args.count, let v = Int(args[i]), v > 0 else { try fail("Invalid value for --max-nodes", code: 1) }
                        maxNodes = v; i += 1; continue
                    default:
                        if args[i].hasPrefix("-") {
                            try fail("Unknown flag '\(args[i])' for click", code: 1)
                        }
                    }
                }
                if pattern == nil {
                    pattern = args[i]
                } else {
                    try fail("Unexpected extra argument '\(args[i])' for click", code: 1)
                }
                i += 1
            }
            if compactInspect && !inspectAfter {
                try fail("--compact requires --inspect on click", code: 1)
            }
            if diffInspect && !inspectAfter {
                try fail("--diff requires --inspect on click", code: 1)
            }
            if inspectQuery != nil && !inspectAfter {
                try fail("--query requires --inspect on click", code: 1)
            }
            if pattern == nil && idFilter == nil {
                try fail("Usage: mac-ax-ctl click <AppName|pid:N> <regex> (or pass --id <axId>)")
            }
            try requireTrust()

            let t0 = nowMs()
            let resolved = try resolveApp(appSpec)
            let axApp = AXUIElementCreateApplication(resolved.pid)
            AXUIElementSetMessagingTimeout(axApp, 1.0)
            let appName = resolved.name
            let checkAmbiguity = strict || idFilter != nil
            let matcher = try makeMatcher(pattern: pattern, idFilter: idFilter, roleFilter: roleFilter)
            let allRoles = (idFilter != nil || roleFilter != nil)

            // Set when the clicked window is not the app's front one. A click in the front window may open a dialog,
            // which is then the new front window and what the caller needs to see.
            var backgroundWindow: AXUIElement? = nil
            func performClick(validated: AxStateRecord?, activateBeforePress: Bool) throws -> (ControlInfo, Bool, Int, UInt64, String?, Any?) {
                let win: AXUIElement
                if let rec = validated {
                    win = rec.window
                } else {
                    (win, _) = try pickWindow(appElement: axApp, appName: appName, windowFilter: windowFilter)
                }
                if inspectAfter && (validated != nil || windowFilter != nil) {
                    let (front, _) = try pickWindow(appElement: axApp, appName: appName, windowFilter: nil)
                    if !CFEqual(front, win) { backgroundWindow = win }
                }
                let res = scanWindow(
                    window: win,
                    allPanes: allPanes,
                    maxNodes: maxNodes,
                    limit: checkAmbiguity ? 2 : 1,
                    allRoles: allRoles,
                    pruneAbove: visibleOnly ? 0 : nil,
                    filter: matcher
                )
                if res.controls.isEmpty {
                    let targetDesc = idFilter.map { "id=\($0)" } ?? "/\(pattern ?? "")/"
                    try fail("No interactive Accessibility control matched \(targetDesc) in \(appName)", code: 3)
                }
                if checkAmbiguity && res.controls.count > 1 {
                    try fail("Ambiguous target: multiple controls matched in \(appName)", code: 4)
                }
                if checkAmbiguity && (res.truncated || res.readErrors > 0) {
                    try fail("Scan incomplete (truncated=\(res.truncated), readErrors=\(res.readErrors)); cannot guarantee unique match", code: 4)
                }
                let target = res.controls[0]
                // Only activate the target app AFTER scanWindow + ambiguity checks pass, so failed lookups never steal focus or invalidate stateId.
                if activateBeforePress {
                    _ = AXUIElementSetAttributeValue(axApp, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
                    _ = resolved.runningApp?.activate(options: [])
                }
                let tClick = nowMs()
                let pressErr = AXUIElementPerformAction(target.element, kAXPressAction as CFString)
                let clickMs = Int((nowMs() - tClick).rounded())
                // Bump epoch on every AXPress dispatch even if AX returns an error (app may still have acted).
                let mutatedEpoch = gStateStore.bumpEpoch(for: resolved.pid)
                if pressErr != .success {
                    try fail("AXPress failed with AXError \(pressErr.rawValue) on \(target.role) '\(target.haystack)'", code: 3)
                }
                let before = target.val
                let statefulValueRoles: Set<String> = [
                    "AXCheckBox", "AXRadioButton", "AXSwitch", "AXToggle",
                    "AXDisclosureTriangle", "AXPopUpButton", "AXSlider", "AXIncrementor", "AXTab"
                ]
                var afterVal: String? = nil
                if statefulValueRoles.contains(target.role) {
                    let waitStart = nowMs()
                    while nowMs() - waitStart < 80.0 {
                        if let raw = fetchSingleAttribute(target.element, kAXValueAttribute) {
                            let v = stringValue(of: raw)
                            afterVal = v.count > 120 ? String(v.prefix(120)) : v
                            if afterVal != before { break }
                        } else {
                            afterVal = nil
                            break
                        }
                        usleep(5_000)
                    }
                } else if let raw = fetchSingleAttribute(target.element, kAXValueAttribute) {
                    let v = stringValue(of: raw)
                    afterVal = v.count > 120 ? String(v.prefix(120)) : v
                }
                var successorId: Any? = nil
                if let rec = validated {
                    let expectFocus: pid_t? = (activateBeforePress && resolved.runningApp?.activationPolicy == .regular) ? resolved.pid : nil
                    successorId = captureSuccessorStateId(from: rec, expectedEpoch: mutatedEpoch, expectFocusedPid: expectFocus, waitForSettle: activateBeforePress)
                }
                return (target, res.truncated, clickMs, mutatedEpoch, afterVal, successorId)
            }

            let target: ControlInfo
            let scanTruncated: Bool
            let clickMs: Int
            let afterVal: String?
            let successorStateId: Any?
            if !noActivate {
                (target, scanTruncated, clickMs, _, afterVal, successorStateId) = try withOsInputLock {
                    return try gStateStore.withPidMutationLock(resolved.pid) {
                        let rec = try stateId.map {
                            try validateStateBound($0, target: .semantic(expectedPid: resolved.pid, windowFilter: windowFilter), isDaemon: isDaemon)
                        }
                        return try performClick(validated: rec, activateBeforePress: true)
                    }
                }
            } else {
                (target, scanTruncated, clickMs, _, afterVal, successorStateId) = try gStateStore.withPidMutationLock(resolved.pid) {
                    let rec = try stateId.map {
                        try validateStateBound($0, target: .semantic(expectedPid: resolved.pid, windowFilter: windowFilter), isDaemon: isDaemon)
                    }
                    return try performClick(validated: rec, activateBeforePress: false)
                }
            }
            let before = target.val

            var out: [String: Any] = [
                "ok": true,
                "app": appName,
                "pid": Int(resolved.pid),
                "matched": target.haystack,
                "role": target.role,
                "id": target.id,
                "before": before,
                "after": afterVal as Any,
                "truncated": scanTruncated,
                "clickMs": clickMs
            ]
            if let nextId = successorStateId {
                out["stateId"] = nextId
            }
            if inspectAfter {
                // The press already happened, so a failed observation (e.g. the window closed) must not fail the click.
                var options = InspectOptions()
                options.allPanes = allPanes
                options.allRoles = inspectAllRoles
                options.query = inspectQuery
                options.compact = compactInspect
                options.diff = diffInspect
                options.maxNodes = maxNodes
                do {
                    let obs = try observeWindow(resolved: resolved, window: backgroundWindow, windowFilter: nil, options: options, isDaemon: isDaemon, settleMs: 600)
                    out["observation"] = obs.compactText ?? obs.dict
                } catch let e as AxReturn {
                    out["observation"] = NSNull()
                    let payload = try? JSONSerialization.jsonObject(with: Data(e.stderr.utf8)) as? [String: Any]
                    out["observationError"] = payload?["error"] as? String ?? e.stderr
                }
            }
            out["totalMs"] = Int((nowMs() - t0).rounded())
            try printJSON(out)

        case "batch":
            guard args.count >= 3 else {
                try fail("Usage: mac-ax-ctl batch <AppName|pid:N> <json|-> [--window <substr>] [--all-panes] [--no-activate] [--allow-submit] [--done-when <json>] [--checkpoint <id>] [--compact] [--inspect [--compact] [--diff]] [--max-nodes 4000]")
            }
            let appSpec = args[1]
            if appSpec.hasPrefix("-") {
                try fail("Unknown flag '\(appSpec)' for batch", code: 1)
            }
            var payloadArg: String? = nil
            var windowFilter: String? = nil
            var allPanes = false
            var inspectAllRoles = false
            var inspectQuery: String? = nil
            var noActivate = false
            var allowSubmit = false
            var inspectAfter = false
            var compactInspect = false
            var diffInspect = false
            var maxNodes = 4000
            var doneWhenStr: String? = nil
            var checkpointId: String? = nil
            var stopFlags = false
            var i = 2
            while i < args.count {
                if !stopFlags && args[i] == "--" { stopFlags = true; i += 1; continue }
                if !stopFlags {
                    switch args[i] {
                    case "--all-panes": allPanes = true; i += 1; continue
                    case "--all-roles": inspectAllRoles = true; i += 1; continue
                    case "--no-activate": noActivate = true; i += 1; continue
                    case "--allow-submit": allowSubmit = true; i += 1; continue
                    case "--inspect": inspectAfter = true; i += 1; continue
                    case "--compact": compactInspect = true; i += 1; continue
                    case "--diff": diffInspect = true; i += 1; continue
                    case "--query":
                        i += 1
                        guard i < args.count, !args[i].isEmpty else { try fail("Missing value for --query", code: 1) }
                        inspectQuery = args[i]; i += 1; continue
                    case "--window":
                        i += 1
                        guard i < args.count else { try fail("Missing value for --window", code: 1) }
                        windowFilter = args[i]; i += 1; continue
                    case "--max-nodes":
                        i += 1
                        guard i < args.count, let v = Int(args[i]), v > 0 else { try fail("Invalid value for --max-nodes", code: 1) }
                        maxNodes = v; i += 1; continue
                    case "--done-when":
                        i += 1
                        guard i < args.count, !args[i].isEmpty else { try fail("Missing value for --done-when", code: 1) }
                        doneWhenStr = args[i]; i += 1; continue
                    case "--checkpoint":
                        i += 1
                        guard i < args.count, !args[i].isEmpty else { try fail("Missing value for --checkpoint", code: 1) }
                        checkpointId = args[i]; i += 1; continue
                    default:
                        if args[i].hasPrefix("-") && args[i] != "-" {
                            try fail("Unknown flag '\(args[i])' for batch", code: 1)
                        }
                    }
                }
                if payloadArg == nil { payloadArg = args[i] }
                else { try fail("Unexpected extra argument '\(args[i])' for batch", code: 1) }
                i += 1
            }
            if diffInspect && !inspectAfter {
                try fail("--diff requires --inspect on batch", code: 1)
            }
            if inspectQuery != nil && !inspectAfter {
                try fail("--query requires --inspect on batch", code: 1)
            }
            if let cp = checkpointId { try validateAxCheckpointId(cp) }
            let doneWhenSpec: AxDoneWhenSpec? = try doneWhenStr.map { try parseAxDoneWhenSpec($0) }
            guard let rawArg = payloadArg else {
                try fail("Missing JSON array payload for batch", code: 1)
            }
            let rawJSON: String
            if rawArg == "-" {
                if isDaemon {
                    rawJSON = clientStdin ?? ""
                } else {
                    let d = FileHandle.standardInput.readDataToEndOfFile()
                    guard let s = String(data: d, encoding: .utf8) else { try fail("Invalid UTF-8 on stdin for batch", code: 1) }
                    rawJSON = s
                }
            } else if rawArg.hasPrefix("@") {
                let fp = try resolveClientPath(String(rawArg.dropFirst()), cwd: clientCwd)
                guard let s = try? String(contentsOfFile: fp, encoding: .utf8) else {
                    try fail("Could not read batch file '\(fp)'", code: 1)
                }
                rawJSON = s
            } else {
                rawJSON = rawArg
            }
            guard let jsonData = rawJSON.data(using: .utf8),
                  let parsed = try? JSONSerialization.jsonObject(with: jsonData) as? [[String: Any]] else {
                try fail("batch payload must be a JSON array of step objects", code: 1)
            }
            let res = try executeAxBatch(
                appSpec: appSpec, parsed: parsed, stepOffset: 0, totalSteps: parsed.count,
                prevCompletedReceipt: [], windowFilter: windowFilter, allPanes: allPanes,
                noActivate: noActivate, allowSubmit: allowSubmit, inspectAfter: inspectAfter,
                inspectAllRoles: inspectAllRoles, inspectQuery: inspectQuery, compactInspect: compactInspect,
                diffInspect: diffInspect, maxNodes: maxNodes, doneWhen: doneWhenSpec,
                checkpointId: checkpointId, stateDirOverride: stateDirOverride, isResume: false, isDaemon: isDaemon, clientFd: clientFd
            )
            throw res

        case "inspect-resume":
            guard args.count >= 2 else {
                try fail("Usage: mac-ax-ctl inspect-resume <checkpoint-id> [--compact]", code: 1)
            }
            var cpId: String? = nil
            var compact = false
            var i = 1
            while i < args.count {
                if args[i] == "--compact" { compact = true; i += 1; continue }
                if args[i].hasPrefix("-") { try fail("Unknown flag '\(args[i])' for inspect-resume", code: 1) }
                if cpId == nil { cpId = args[i] } else { try fail("Unexpected extra argument '\(args[i])'", code: 1) }
                i += 1
            }
            guard let id = cpId else { try fail("Usage: mac-ax-ctl inspect-resume <checkpoint-id> [--compact]", code: 1) }
            let doc = try loadAxCheckpoint(id, stateDirOverride: stateDirOverride)
            let status = doc["status"] as? String ?? "unknown"
            let nextAct = doc["nextAction"] as? String ?? "resume"
            let appSpec = doc["app"] as? String ?? ""
            let totalSteps = doc["totalSteps"] as? Int ?? 0
            let doneSteps = doc["completedSteps"] as? Int ?? 0
            let errStr = doc["error"] as? String ?? ""
            var remOps: [[String: Any]] = []
            if let rem = doc["remainingSteps"] as? [[String: Any]] {
                for (ri, st) in rem.enumerated() {
                    remOps.append(["step": doneSteps + ri, "op": st["op"] as? String ?? ""])
                }
            }
            if compact {
                var line = "checkpoint \(id) status=\(status) completed=\(doneSteps)/\(totalSteps) next=\(nextAct) app=\(escapeCompactField(appSpec))"
                if !errStr.isEmpty { line += " error=\(escapeCompactField(errStr))" }
                throw AxReturn(code: 0, stdout: line + "\n", stderr: "")
            }
            var view: [String: Any] = [
                "ok": true,
                "checkpointId": id,
                "status": status,
                "app": appSpec,
                "totalSteps": totalSteps,
                "completedSteps": doneSteps,
                "nextAction": nextAct,
                "remainingStepOps": remOps
            ]
            if let fs = doc["failedStep"] { view["failedStep"] = fs }
            if !errStr.isEmpty { view["error"] = errStr }
            // C12/G4: Expose only condition key names, never raw doneWhen values.
            if let dw = doc["doneWhen"] as? [String: Any] { view["doneWhenKeys"] = Array(dw.keys).sorted() }
            if let dwr = doc["doneWhenResult"] { view["doneWhenResult"] = dwr }
            if let cr = doc["completedReceipt"] { view["completedReceipt"] = cr }
            try printJSON(view)

        case "resume":
            guard args.count >= 2 else {
                try fail("Usage: mac-ax-ctl resume <checkpoint-id> [--allow-submit] [--done-when <json>] [--no-activate] [--all-panes] [--compact] [--inspect [--all-roles] [--query <regex>] [--compact] [--diff]]", code: 1)
            }
            var cpId: String? = nil
            var allowSubmit = false
            var overrideNoActivate: Bool? = nil
            var overrideAllPanes: Bool? = nil
            var inspectAfter = false
            var inspectAllRoles = false
            var inspectQuery: String? = nil
            var compactInspect = false
            var diffInspect = false
            var maxNodes = 4000
            var doneWhenStr: String? = nil
            var i = 1
            while i < args.count {
                switch args[i] {
                case "--allow-submit": allowSubmit = true; i += 1; continue
                case "--no-activate": overrideNoActivate = true; i += 1; continue
                case "--all-panes": overrideAllPanes = true; i += 1; continue
                case "--all-roles": inspectAllRoles = true; i += 1; continue
                case "--inspect": inspectAfter = true; i += 1; continue
                case "--compact": compactInspect = true; i += 1; continue
                case "--diff": diffInspect = true; i += 1; continue
                case "--query":
                    i += 1
                    guard i < args.count, !args[i].isEmpty else { try fail("Missing value for --query", code: 1) }
                    inspectQuery = args[i]; i += 1; continue
                case "--max-nodes":
                    i += 1
                    guard i < args.count, let v = Int(args[i]), v > 0 else { try fail("Invalid value for --max-nodes", code: 1) }
                    maxNodes = v; i += 1; continue
                case "--done-when":
                    i += 1
                    guard i < args.count, !args[i].isEmpty else { try fail("Missing value for --done-when", code: 1) }
                    doneWhenStr = args[i]; i += 1; continue
                default:
                    if args[i].hasPrefix("-") { try fail("Unknown flag '\(args[i])' for resume", code: 1) }
                    if cpId == nil { cpId = args[i] } else { try fail("Unexpected extra argument '\(args[i])'", code: 1) }
                    i += 1
                }
            }
            if diffInspect && !inspectAfter { try fail("--diff requires --inspect on resume", code: 1) }
            if inspectQuery != nil && !inspectAfter { try fail("--query requires --inspect on resume", code: 1) }
            guard let id = cpId else { try fail("Usage: mac-ax-ctl resume <checkpoint-id> ...", code: 1) }
            let overrideDw: AxDoneWhenSpec? = try doneWhenStr.map { try parseAxDoneWhenSpec($0) }
            // G20: Lock per checkpoint ID across load and status transition so concurrent resumes cannot replay steps.
            let cpLockFd = try lockAxCheckpoint(id, stateDirOverride: stateDirOverride)
            defer { unlockAxCheckpoint(cpLockFd) }
            let doc = try loadAxCheckpoint(id, stateDirOverride: stateDirOverride)
            let status = doc["status"] as? String ?? ""
            let appSpec = doc["app"] as? String ?? ""
            let totalSteps = doc["totalSteps"] as? Int ?? 0
            let prevDone = doc["completedSteps"] as? Int ?? 0
            if status == "running" || status == "indeterminate" {
                let errCode = (status == "running") ? "CHECKPOINT_INTERRUPTED" : "CHECKPOINT_INDETERMINATE"
                let intr: [String: Any] = [
                    "ok": false,
                    "checkpointId": id,
                    "error": errCode,
                    "status": status,
                    "completedSteps": prevDone,
                    "totalSteps": totalSteps,
                    "hint": "Previous mutating step outcome is unknown; inspect live state before retrying"
                ]
                let data = try JSONSerialization.data(withJSONObject: intr, options: [.sortedKeys])
                let s = (String(data: data, encoding: .utf8) ?? "{\"ok\":false}") + "\n"
                throw AxReturn(code: 3, stdout: s, stderr: "")
            }
            if status == "completed" && overrideDw == nil {
                if compactInspect {
                    throw AxReturn(code: 0, stdout: "resume ok (\(id) already completed \(prevDone)/\(totalSteps))\n", stderr: "")
                }
                try printJSON([
                    "ok": true,
                    "checkpointId": id,
                    "alreadyCompleted": true,
                    "completedSteps": prevDone,
                    "totalSteps": totalSteps,
                    "app": appSpec
                ])
            }
            guard !appSpec.isEmpty else { try fail("Corrupt checkpoint '\(id)': missing app", code: 1) }
            let remSteps = doc["remainingSteps"] as? [[String: Any]] ?? []
            let prevRec = doc["completedReceipt"] as? [[String: Any]] ?? []
            let savedDw: AxDoneWhenSpec?
            if let odw = overrideDw {
                savedDw = odw
            } else if let rawDw = doc["doneWhen"] as? [String: Any],
                      let dwData = try? JSONSerialization.data(withJSONObject: rawDw),
                      let dwStr = String(data: dwData, encoding: .utf8) {
                savedDw = try parseAxDoneWhenSpec(dwStr)
            } else {
                savedDw = nil
            }
            let res = try executeAxBatch(
                appSpec: appSpec, parsed: remSteps, stepOffset: prevDone, totalSteps: totalSteps,
                prevCompletedReceipt: prevRec, windowFilter: doc["windowFilter"] as? String,
                allPanes: overrideAllPanes ?? (doc["allPanes"] as? Bool ?? false),
                noActivate: overrideNoActivate ?? (doc["noActivate"] as? Bool ?? false),
                allowSubmit: allowSubmit, inspectAfter: inspectAfter, inspectAllRoles: inspectAllRoles,
                inspectQuery: inspectQuery, compactInspect: compactInspect, diffInspect: diffInspect,
                maxNodes: maxNodes, doneWhen: savedDw, checkpointId: id, stateDirOverride: stateDirOverride,
                isResume: true, isDaemon: isDaemon, clientFd: clientFd
            )
            throw res

        case "get":
            guard args.count >= 2 else {
                try fail("Usage: mac-ax-ctl get <AppName|pid:N> [<regex>] [--id <axId>] [--role <role>] [--field AXValue|AXTitle|AXDescription|AXEnabled] [--all-panes] [--window <substr>] [--strict] [--visible]")
            }
            let appSpec = args[1]
            if appSpec.hasPrefix("-") {
                try fail("Unknown flag '\(appSpec)' for get", code: 1)
            }
            var pattern: String? = nil
            var idFilter: String? = nil
            var roleFilter: String? = nil
            var windowFilter: String? = nil
            var field = "AXValue"
            var allPanes = false
            var strict = false
            var visibleOnly = false
            var compact = false
            var maxNodes = 4000
            var stopFlags = false
            var i = 2
            while i < args.count {
                if !stopFlags && args[i] == "--" { stopFlags = true; i += 1; continue }
                if !stopFlags {
                    switch args[i] {
                    case "--all-panes": allPanes = true; i += 1; continue
                    case "--strict": strict = true; i += 1; continue
                    case "--visible": visibleOnly = true; i += 1; continue
                    case "--compact": compact = true; i += 1; continue
                    case "--id":
                        i += 1
                        guard i < args.count else { try fail("Missing value for --id", code: 1) }
                        idFilter = args[i]; i += 1; continue
                    case "--role":
                        i += 1
                        guard i < args.count else { try fail("Missing value for --role", code: 1) }
                        roleFilter = args[i]; i += 1; continue
                    case "--field":
                        i += 1
                        guard i < args.count else { try fail("Missing value for --field", code: 1) }
                        field = args[i]; i += 1; continue
                    case "--window":
                        i += 1
                        guard i < args.count else { try fail("Missing value for --window", code: 1) }
                        windowFilter = args[i]; i += 1; continue
                    case "--max-nodes":
                        i += 1
                        guard i < args.count, let v = Int(args[i]), v > 0 else { try fail("Invalid value for --max-nodes", code: 1) }
                        maxNodes = v; i += 1; continue
                    default:
                        if args[i].hasPrefix("-") {
                            try fail("Unknown flag '\(args[i])' for get", code: 1)
                        }
                    }
                }
                if pattern == nil {
                    pattern = args[i]
                } else {
                    try fail("Unexpected extra argument '\(args[i])' for get", code: 1)
                }
                i += 1
            }
            if pattern == nil && idFilter == nil && roleFilter == nil {
                try fail("Usage: mac-ax-ctl get <AppName|pid:N> [<regex>] [--id <axId>] [--role <role>]")
            }
            let allowedFields = Set(["auto", "AXValue", "AXTitle", "AXDescription", "AXEnabled", "AXRole", "AXSubrole", "AXIdentifier"])
            guard allowedFields.contains(field) else {
                try fail("Unsupported --field '\(field)'. Allowed: \(allowedFields.sorted().joined(separator: ", "))")
            }
            try requireTrust()

            let t0 = nowMs()
            let resolved = try resolveApp(appSpec)
            let axApp = AXUIElementCreateApplication(resolved.pid)
            AXUIElementSetMessagingTimeout(axApp, 1.0)
            let appName = resolved.name
            let (win, _) = try pickWindow(appElement: axApp, appName: appName, windowFilter: windowFilter)

            let checkAmbiguity = strict || idFilter != nil
            let matcher = try makeMatcher(pattern: pattern, idFilter: idFilter, roleFilter: roleFilter)
            let res = scanWindow(
                window: win,
                allPanes: allPanes,
                maxNodes: maxNodes,
                limit: checkAmbiguity ? 2 : 1,
                allRoles: true,
                pruneAbove: visibleOnly ? 0 : nil,
                filter: matcher
            )
            if res.controls.isEmpty {
                try fail("No Accessibility element matched in \(appName)", code: 3)
            }
            if checkAmbiguity && res.controls.count > 1 {
                try fail("Ambiguous target: multiple elements matched in \(appName)", code: 4)
            }
            if checkAmbiguity && (res.truncated || res.readErrors > 0) {
                try fail("Scan incomplete (truncated=\(res.truncated), readErrors=\(res.readErrors)); cannot guarantee unique match", code: 4)
            }
            let target = res.controls[0]
            let got = readAxFieldChecked(target.element, field: field)
            if got.error != .success {
                try fail("Failed to read \(field) (AXError \(got.error.rawValue))", code: 3)
            }
            if compact {
                throw AxReturn(code: 0, stdout: got.value + "\n", stderr: "")
            }
            try printJSON([
                "ok": true,
                "app": appName,
                "pid": Int(resolved.pid),
                "field": got.field,
                "value": got.value,
                "role": target.role,
                "id": target.id,
                "matched": target.haystack,
                "truncated": res.truncated,
                "ms": Int((nowMs() - t0).rounded())
            ])

        case "set":
            guard args.count >= 3 else {
                try fail("Usage: mac-ax-ctl set <AppName|pid:N> [<regex>] [<value>] [--id <axId>] [--role <role>] [--replace <old> --with <new>] [--append <text>] [--all-panes] [--window <substr>] [--visible] [--no-verify] [--compact] [--state-id <id>]")
            }
            let appSpec = args[1]
            if appSpec.hasPrefix("-") {
                try fail("Unknown flag '\(appSpec)' for set", code: 1)
            }
            var positionals: [String] = []
            var idFilter: String? = nil
            var roleFilter: String? = nil
            var windowFilter: String? = nil
            var stateId: String? = nil
            var replaceStr: String? = nil
            var withStr: String? = nil
            var appendStr: String? = nil
            var allPanes = false
            var verify = true
            var visibleOnly = false
            var compact = false
            var maxNodes = 4000
            var stopFlags = false
            var i = 2
            while i < args.count {
                if !stopFlags && args[i] == "--" { stopFlags = true; i += 1; continue }
                if !stopFlags {
                    switch args[i] {
                    case "--all-panes": allPanes = true; i += 1; continue
                    case "--no-verify": verify = false; i += 1; continue
                    case "--visible": visibleOnly = true; i += 1; continue
                    case "--compact": compact = true; i += 1; continue
                    case "--replace":
                        i += 1
                        guard i < args.count else { try fail("Missing value for --replace", code: 1) }
                        replaceStr = args[i]; i += 1; continue
                    case "--with":
                        i += 1
                        guard i < args.count else { try fail("Missing value for --with", code: 1) }
                        withStr = args[i]; i += 1; continue
                    case "--append":
                        i += 1
                        guard i < args.count else { try fail("Missing value for --append", code: 1) }
                        appendStr = args[i]; i += 1; continue
                    case "--id":
                        i += 1
                        guard i < args.count else { try fail("Missing value for --id", code: 1) }
                        idFilter = args[i]; i += 1; continue
                    case "--role":
                        i += 1
                        guard i < args.count else { try fail("Missing value for --role", code: 1) }
                        roleFilter = args[i]; i += 1; continue
                    case "--window":
                        i += 1
                        guard i < args.count else { try fail("Missing value for --window", code: 1) }
                        windowFilter = args[i]; i += 1; continue
                    case "--state-id":
                        i += 1
                        guard i < args.count, !args[i].isEmpty else {
                            try fail("Missing value for --state-id", code: 1)
                        }
                        stateId = args[i]; i += 1; continue
                    case "--max-nodes":
                        i += 1
                        guard i < args.count, let v = Int(args[i]), v > 0 else { try fail("Invalid value for --max-nodes", code: 1) }
                        maxNodes = v; i += 1; continue
                    default:
                        if args[i].hasPrefix("-") && args[i] != "-" && Double(args[i]) == nil {
                            try fail("Unknown flag '\(args[i])' for set", code: 1)
                        }
                    }
                }
                positionals.append(args[i])
                i += 1
            }
            if (replaceStr != nil) != (withStr != nil) {
                try fail("--replace and --with must be provided together on set", code: 1)
            }
            if let rep = replaceStr, rep.isEmpty {
                try fail("--replace cannot be empty on set", code: 1)
            }
            let isEditMode = (replaceStr != nil || appendStr != nil)
            var pattern: String? = nil
            var newValue: String = ""
            if isEditMode {
                if idFilter != nil || roleFilter != nil {
                    if positionals.count == 1 { pattern = positionals[0] }
                    else if positionals.count > 1 { try fail("Unexpected extra arguments with --replace/--append on set", code: 1) }
                } else {
                    guard positionals.count == 1 else {
                        try fail("Usage: mac-ax-ctl set <AppName|pid:N> <regex> --replace <old> --with <new> [--append <text>] (or pass --id/--role)", code: 1)
                    }
                    pattern = positionals[0]
                }
            } else if idFilter != nil || roleFilter != nil {
                if positionals.count == 1 {
                    newValue = positionals[0]
                } else if positionals.count == 2 {
                    pattern = positionals[0]
                    newValue = positionals[1]
                } else {
                    try fail("Usage: mac-ax-ctl set <AppName|pid:N> [<regex>] <value> --id <axId> (use -- before values starting with --)")
                }
            } else {
                guard positionals.count == 2 else {
                    try fail("Usage: mac-ax-ctl set <AppName|pid:N> <regex> <value> (or pass --id <axId> <value>)")
                }
                pattern = positionals[0]
                newValue = positionals[1]
            }
            try requireTrust()

            let t0 = nowMs()
            let resolved = try resolveApp(appSpec)
            let axApp = AXUIElementCreateApplication(resolved.pid)
            AXUIElementSetMessagingTimeout(axApp, 1.0)
            let appName = resolved.name
            let matcher = try makeMatcher(pattern: pattern, idFilter: idFilter, roleFilter: roleFilter)

            let (target, verified, readBack, successorStateId) = try gStateStore.withPidMutationLock(resolved.pid) { () throws -> (ControlInfo, Bool, String, Any?) in
                let rec = try stateId.map {
                    try validateStateBound($0, target: .semantic(expectedPid: resolved.pid, windowFilter: windowFilter), isDaemon: isDaemon)
                }
                let win: AXUIElement
                if let r = rec {
                    win = r.window
                } else {
                    (win, _) = try pickWindow(appElement: axApp, appName: appName, windowFilter: windowFilter)
                }

                let res = scanWindow(window: win, allPanes: allPanes, maxNodes: maxNodes, limit: 2, allRoles: true, pruneAbove: visibleOnly ? 0 : nil, filter: matcher)
                if res.controls.isEmpty {
                    try fail("No Accessibility element matched in \(appName)", code: 3)
                }
                if (idFilter != nil) && res.controls.count > 1 {
                    try fail("Ambiguous target: multiple elements matched in \(appName)", code: 4)
                }
                if (idFilter != nil) && (res.truncated || res.readErrors > 0) {
                    try fail("Scan incomplete (truncated=\(res.truncated), readErrors=\(res.readErrors)); cannot guarantee unique --id match", code: 4)
                }
                let target = res.controls[0]
                var finalVal = newValue
                if isEditMode {
                    let (curRaw, curErr) = fetchSingleAttributeChecked(target.element, kAXValueAttribute)
                    if curErr != .success && curErr != .noValue {
                        try fail("Failed to read AXValue before edit (AXError \(curErr.rawValue))", code: 3)
                    }
                    finalVal = stringValue(of: curRaw)
                    if let rep = replaceStr, let w = withStr {
                        if !rep.isEmpty && !finalVal.contains(rep) {
                            try fail("--replace target '\(rep)' not found in current AXValue", code: 3)
                        }
                        if !rep.isEmpty { finalVal = finalVal.replacingOccurrences(of: rep, with: w) }
                    }
                    if let appText = appendStr {
                        finalVal += appText
                    }
                }
                let setErr = AXUIElementSetAttributeValue(target.element, kAXValueAttribute as CFString, finalVal as CFString)
                // Bump epoch on every AXSet dispatch even if AX returns an error.
                let mutatedEpoch = gStateStore.bumpEpoch(for: resolved.pid)
                if setErr != .success {
                    try fail("AXSet AXValue failed with AXError \(setErr.rawValue)", code: 3)
                }

                var verified = false
                var readBack = finalVal
                if verify {
                    let waitStart = nowMs()
                    while nowMs() - waitStart < 300.0 {
                        let (raw, rErr) = fetchSingleAttributeChecked(target.element, kAXValueAttribute)
                        if rErr == .success {
                            readBack = stringValue(of: raw)
                            if readBack == finalVal {
                                verified = true
                                break
                            }
                        }
                        usleep(25_000)
                    }
                    if !verified {
                        try fail("AXSet verification mismatch: expected '\(finalVal)', read '\(readBack)'", code: 3)
                    }
                }
                let nextId: Any? = rec.map { captureSuccessorStateId(from: $0, expectedEpoch: mutatedEpoch) }
                return (target, verified, readBack, nextId)
            }

            if compact {
                let hdr = "ok app=\(escapeCompactField(appName)) verified=\(verified)"
                throw AxReturn(code: 0, stdout: hdr + "\n" + readBack + "\n", stderr: "")
            }
            var out: [String: Any] = [
                "ok": true,
                "app": appName,
                "pid": Int(resolved.pid),
                "role": target.role,
                "id": target.id,
                "matched": target.haystack,
                "value": readBack,
                "verified": verified,
                "ms": Int((nowMs() - t0).rounded())
            ]
            if let nextId = successorStateId {
                out["stateId"] = nextId
            }
            try printJSON(out)

        case "screenshot":
            var positionals: [String] = []
            var windowFilter: String? = nil
            var drawGrid = false
            var step = 100
            var i = 1
            while i < args.count {
                switch args[i] {
                case "--grid": drawGrid = true
                case "--window":
                    i += 1
                    guard i < args.count else { try fail("Missing value for --window", code: 1) }
                    windowFilter = args[i]
                case "--step":
                    i += 1
                    guard i < args.count, let v = Int(args[i]), v >= 20, v <= 500 else {
                        try fail("Invalid --step (expected integer 20..500)", code: 1)
                    }
                    step = v
                default:
                    if args[i].hasPrefix("--") { try fail("Unknown flag '\(args[i])' for screenshot", code: 1) }
                    positionals.append(args[i])
                }
                i += 1
            }
            guard positionals.count == 2 else {
                try fail("Usage: mac-ax-ctl screenshot <AppName|pid:N> <out.png> [--window <substr>] [--grid] [--step <px>]")
            }
            let outPath = try resolveClientPath(positionals[1], cwd: clientCwd)
            try requireTrust()
            let resolved = try resolveApp(positionals[0])
            let axApp = AXUIElementCreateApplication(resolved.pid)
            AXUIElementSetMessagingTimeout(axApp, 1.5)
            let (win, winTitle) = try pickWindow(appElement: axApp, appName: resolved.name, windowFilter: windowFilter)
            let snap = readWindowSnapshot(win)
            let (rawImg, frame, targetWid) = try captureWindowForOCR(pid: resolved.pid, expectedBounds: snap?.bounds, titleHint: winTitle, isMinimized: snap?.minimized ?? false)
            let scale = frame.size.width > 0 ? ((Double(rawImg.width) / Double(frame.size.width)) * 100.0).rounded() / 100.0 : 1.0
            let finalImg = drawGrid
                ? try renderCoordinateGrid(on: rawImg, logicalWidth: Double(frame.size.width), logicalHeight: Double(frame.size.height), step: step)
                : rawImg
            let bytes = try writeCGImagePNGAtomic(finalImg, to: outPath)
            try printJSON([
                "ok": true,
                "path": outPath,
                "bytes": bytes,
                "app": resolved.name,
                "pid": Int(resolved.pid),
                "window": winTitle,
                "wid": Int(targetWid),
                "x": Double(frame.origin.x),
                "y": Double(frame.origin.y),
                "w": Double(frame.size.width),
                "h": Double(frame.size.height),
                "pixelWidth": finalImg.width,
                "pixelHeight": finalImg.height,
                "scale": scale,
                "grid": drawGrid,
                "step": step
            ])

        case "grid":
            var positionals: [String] = []
            var scale = 1.0
            var step = 100
            var i = 1
            while i < args.count {
                switch args[i] {
                case "--scale":
                    i += 1
                    guard i < args.count, let v = Double(args[i]), v.isFinite, v >= 0.05, v <= 8.0 else {
                        try fail("Invalid --scale (expected 0.05..8)", code: 1)
                    }
                    scale = v
                case "--step":
                    i += 1
                    guard i < args.count, let v = Int(args[i]), v >= 20, v <= 500 else {
                        try fail("Invalid --step (expected integer 20..500)", code: 1)
                    }
                    step = v
                default:
                    if args[i].hasPrefix("--") { try fail("Unknown flag '\(args[i])' for grid", code: 1) }
                    positionals.append(args[i])
                }
                i += 1
            }
            guard positionals.count == 2 else {
                try fail("Usage: mac-ax-ctl grid <in.png> <out.png> [--scale <dpr>] [--step <px>]")
            }
            let inImg = try loadCGImageFromPath(positionals[0], cwd: clientCwd)
            let outPath = try resolveClientPath(positionals[1], cwd: clientCwd)
            let logicalW = Double(inImg.width) / scale
            let logicalH = Double(inImg.height) / scale
            let gridded = try renderCoordinateGrid(on: inImg, logicalWidth: logicalW, logicalHeight: logicalH, step: step)
            let bytes = try writeCGImagePNGAtomic(gridded, to: outPath)
            try printJSON([
                "ok": true,
                "path": outPath,
                "bytes": bytes,
                "width": gridded.width,
                "height": gridded.height,
                "logicalWidth": (logicalW * 10.0).rounded() / 10.0,
                "logicalHeight": (logicalH * 10.0).rounded() / 10.0,
                "scale": scale,
                "step": step
            ])

        case "ocr":
            var positionals: [String] = []
            var windowFilter: String? = nil
            var imagePath: String? = nil
            var query: String? = nil
            var scale = 1.0
            var minConf = 0.25
            var fast = false
            var exactOnly = false
            var compact = false
            var i = 1
            while i < args.count {
                switch args[i] {
                case "--fast": fast = true
                case "--exact": exactOnly = true
                case "--compact": compact = true
                case "--window":
                    i += 1
                    guard i < args.count else { try fail("Missing value for --window", code: 1) }
                    windowFilter = args[i]
                case "--image":
                    i += 1
                    guard i < args.count else { try fail("Missing value for --image", code: 1) }
                    imagePath = args[i]
                case "--query":
                    i += 1
                    guard i < args.count else { try fail("Missing value for --query", code: 1) }
                    query = args[i]
                case "--scale":
                    i += 1
                    guard i < args.count, let v = Double(args[i]), v.isFinite, v >= 0.05, v <= 8.0 else {
                        try fail("Invalid --scale (expected 0.05 <= scale <= 8)", code: 1)
                    }
                    scale = v
                case "--min-confidence":
                    i += 1
                    guard i < args.count, let v = Double(args[i]), v.isFinite, v >= 0, v <= 1 else {
                        try fail("Invalid --min-confidence (expected 0..1)", code: 1)
                    }
                    minConf = v
                default:
                    if args[i].hasPrefix("--") { try fail("Unknown flag '\(args[i])' for ocr", code: 1) }
                    positionals.append(args[i])
                }
                i += 1
            }
            let t0 = nowMs()
            let cgImg: CGImage
            let frame: CGRect
            var sourceMeta: [String: Any] = [:]
            if let imgPath = imagePath {
                if !positionals.isEmpty { try fail("Do not pass <app> together with --image", code: 1) }
                cgImg = try loadCGImageFromPath(imgPath, cwd: clientCwd)
                let fw = Double(cgImg.width) / scale
                let fh = Double(cgImg.height) / scale
                guard fw.isFinite && fh.isFinite && fw <= 1_000_000.0 && fh <= 1_000_000.0 else {
                    try fail("Scaled image dimensions out of range for --scale \(scale)", code: 1)
                }
                frame = CGRect(x: 0, y: 0, width: fw, height: fh)
                sourceMeta["mode"] = "image"
                sourceMeta["image"] = imgPath
                sourceMeta["scale"] = scale
            } else {
                guard positionals.count == 1 else {
                    try fail("Usage: mac-ax-ctl ocr [<AppName|pid:N>] [--window <substr>] [--image <path>] [--scale <dpr>] [--query <text>] [--exact] [--fast] [--compact] [--min-confidence <0..1>]")
                }
                try requireTrust()
                let resolved = try resolveApp(positionals[0])
                let axApp = AXUIElementCreateApplication(resolved.pid)
                AXUIElementSetMessagingTimeout(axApp, 1.5)
                let (win, winTitle) = try pickWindow(appElement: axApp, appName: resolved.name, windowFilter: windowFilter)
                let snap = readWindowSnapshot(win)
                let (captured, capFrame, _) = try captureWindowForOCR(pid: resolved.pid, expectedBounds: snap?.bounds, titleHint: winTitle, isMinimized: snap?.minimized ?? false)
                cgImg = captured
                frame = capFrame
                sourceMeta["mode"] = "window"
                sourceMeta["app"] = resolved.name
                sourceMeta["pid"] = Int(resolved.pid)
                sourceMeta["window"] = winTitle
            }
            let allHits = try runVisionOCR(image: cgImg, frame: frame, fast: fast, minConfidence: minConf)
            let filtered: [(hit: OcrHit, exact: Bool)]
            let unresolvedCount: Int
            if let q = query {
                let fr = filterOcrHits(allHits, query: q, exactOnly: exactOnly)
                filtered = fr.matches
                unresolvedCount = fr.unresolved
            } else {
                filtered = allHits.map { (hit: $0, exact: false) }
                unresolvedCount = 0
            }
            let elapsed = ((nowMs() - t0) * 10.0).rounded() / 10.0
            if compact {
                var lines: [String] = []
                if let appNm = sourceMeta["app"] as? String {
                    let pidVal = sourceMeta["pid"] as? Int ?? 0
                    let wt = escapeCompactField(sourceMeta["window"] as? String ?? "")
                    lines.append("# \(escapeCompactField(appNm)) pid:\(pidVal) \"\(wt)\" regions:\(filtered.count)")
                }
                for (h, _) in filtered {
                    let qText = h.text.replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "\n", with: " ")
                    let confTag = h.confidence < 0.40 ? " low-conf=\(String(format: "%.2f", h.confidence))" : ""
                    lines.append("\"\(qText)\" \(Int(h.cx.rounded())),\(Int(h.cy.rounded())) \(Int(h.w.rounded()))x\(Int(h.h.rounded()))\(confTag)")
                }
                throw AxReturn(code: 0, stdout: lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n"), stderr: "")
            }
            var out = sourceMeta
            out["ok"] = true
            out["windowFrame"] = ["x": frame.origin.x, "y": frame.origin.y, "w": frame.size.width, "h": frame.size.height]
            out["totalRegions"] = allHits.count
            out["count"] = filtered.count
            if unresolvedCount > 0 { out["unresolved"] = unresolvedCount }
            out["matches"] = filtered.map { $0.hit.toDict(exact: query != nil ? $0.exact : nil) }
            out["ms"] = elapsed
            try printJSON(out)

        case "click-ocr":
            var positionals: [String] = []
            var windowFilter: String? = nil
            var allowSubmit = false
            var isDouble = false
            var isRight = false
            var fast = false
            var exactOnly = false
            var dryRun = false
            var noActivate = false
            var timeoutSec = 30.0
            var minConf = 0.35
            var i = 1
            while i < args.count {
                switch args[i] {
                case "--allow-submit": allowSubmit = true
                case "--double": isDouble = true
                case "--right": isRight = true
                case "--fast": fast = true
                case "--exact": exactOnly = true
                case "--dry-run": dryRun = true
                case "--no-activate": noActivate = true
                case "--window":
                    i += 1
                    guard i < args.count else { try fail("Missing value for --window", code: 1) }
                    windowFilter = args[i]
                case "--timeout":
                    i += 1
                    guard i < args.count else { try fail("Missing value for --timeout", code: 1) }
                    timeoutSec = try parseTimeoutSec(args[i])
                case "--min-confidence":
                    i += 1
                    guard i < args.count, let v = Double(args[i]), v.isFinite, v >= 0, v <= 1 else {
                        try fail("Invalid --min-confidence (expected 0..1)", code: 1)
                    }
                    minConf = v
                default:
                    if args[i].hasPrefix("--") { try fail("Unknown flag '\(args[i])' for click-ocr", code: 1) }
                    positionals.append(args[i])
                }
                i += 1
            }
            guard positionals.count == 2 else {
                try fail("Usage: mac-ax-ctl click-ocr <AppName|pid:N> <query> [--window <substr>] [--allow-submit] [--double] [--right] [--fast] [--exact] [--no-activate] [--dry-run] [--timeout <sec>]")
            }
            let query = positionals[1]
            if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                try fail("OCR query cannot be empty", code: 1)
            }
            try requireTrust()
            let resolved = try resolveApp(positionals[0])
            let axApp = AXUIElementCreateApplication(resolved.pid)
            AXUIElementSetMessagingTimeout(axApp, 1.5)
            let (win, winTitle) = try pickWindow(appElement: axApp, appName: resolved.name, windowFilter: windowFilter)
            let snap = readWindowSnapshot(win)
            let (cgImg, frame, targetWid) = try captureWindowForOCR(pid: resolved.pid, expectedBounds: snap?.bounds, titleHint: winTitle, isMinimized: snap?.minimized ?? false)
            let allHits = try runVisionOCR(image: cgImg, frame: frame, fast: fast && allowSubmit, minConfidence: minConf, allowFastFallback: allowSubmit)
            let matchRes = filterOcrHits(allHits, query: query, exactOnly: exactOnly)
            let matched = matchRes.matches
            let unresolved = matchRes.unresolved
            if matched.isEmpty && unresolved > 0 {
                try fail("OCR text '\(query)' found (\(unresolved) match(es)), but substring bounding box could not be resolved.", code: 3, errorCode: "OCR_POSITION_UNRESOLVED", extra: [
                    "app": resolved.name, "window": winTitle, "query": query, "unresolved": unresolved, "totalRegions": allHits.count
                ])
            }
            if matched.isEmpty {
                try fail("OCR text not found: \(query)", code: 3, errorCode: "NOT_FOUND", extra: [
                    "app": resolved.name, "window": winTitle, "query": query, "totalRegions": allHits.count
                ])
            }
            if matched.count + unresolved > 1 {
                try fail("Ambiguous OCR match for '\(query)' (\(matched.count + unresolved) hits)", code: 4, errorCode: "AMBIGUOUS", extra: [
                    "ambiguous": true, "query": query, "count": matched.count + unresolved, "unresolved": unresolved,
                    "matches": matched.prefix(10).map { $0.hit.toDict(exact: $0.exact) }
                ])
            }
            let targetHit = matched[0].hit
            if !allowSubmit && (axIsDestructiveLabel(targetHit.lineText) || axIsDestructiveLabel(targetHit.text) || axIsDestructiveLabel(query)) {
                try fail("Blocked destructive OCR target '\(targetHit.lineText)' (pass --allow-submit to confirm).", code: 4, errorCode: "SUBMIT_GUARD", extra: [
                    "blocked": true, "reason": "SUBMIT_GUARD", "label": targetHit.lineText
                ])
            }
            let pt = CGPoint(x: targetHit.cx, y: targetHit.cy)
            let cancelCheck = makeCancelCheck(isDaemon: isDaemon, clientFd: clientFd)
            let res = try runPhysicalInput(
                dryRun: dryRun,
                timeoutSec: timeoutSec,
                stateId: nil,
                target: .pointer(points: [pt]),
                expectFocusOnSuccess: true,
                isDaemon: isDaemon,
                cancelCheck: cancelCheck
            ) { session in
                let prevCursor = !dryRun ? CGEvent(source: nil)?.location : nil
                let prevFrontPid = !dryRun ? currentFocusedPid() : 0
                defer {
                    if !dryRun {
                        if let pc = prevCursor { CGWarpMouseCursorPosition(pc) }
                        if !isRight && prevFrontPid > 0 && prevFrontPid != resolved.pid && currentFocusedPid() == resolved.pid {
                            let prevAx = AXUIElementCreateApplication(prevFrontPid)
                            AXUIElementSetMessagingTimeout(prevAx, 0.5)
                            _ = AXUIElementSetAttributeValue(prevAx, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
                            _ = NSRunningApplication(processIdentifier: prevFrontPid)?.activate(options: [])
                        }
                    }
                }
                if !dryRun {
                    let occluded = !isWindowHitUnoccluded(at: pt, expectedWindow: win, expectedPid: resolved.pid, expectedWindowId: targetWid)
                    let inactive = (currentFocusedPid() != resolved.pid)
                    let isMainWin = boolValue(of: fetchSingleAttribute(win, kAXMainAttribute)) ?? false
                    if occluded && noActivate {
                        try fail("OCR target window '\(winTitle)' is occluded at (\(Int(pt.x.rounded())),\(Int(pt.y.rounded()))) (remove --no-activate to raise).", code: 3, errorCode: "OCCLUDED")
                    }
                    if !noActivate && (occluded || inactive || !isMainWin) {
                        _ = AXUIElementSetAttributeValue(win, kAXMainAttribute as CFString, kCFBooleanTrue)
                        _ = AXUIElementPerformAction(win, kAXRaiseAction as CFString)
                        _ = AXUIElementSetAttributeValue(axApp, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
                        _ = resolved.runningApp?.activate(options: [])
                        let dl = nowMs() + 280.0
                        while nowMs() < dl {
                            let okHit = isWindowHitUnoccluded(at: pt, expectedWindow: win, expectedPid: resolved.pid, expectedWindowId: targetWid)
                            let okFocus = (currentFocusedPid() == resolved.pid)
                            let okMain = boolValue(of: fetchSingleAttribute(win, kAXMainAttribute)) ?? true
                            if okHit && okFocus && okMain { break }
                            try session.sleepInterruptible(microseconds: 15_000)
                        }
                        if !isWindowHitUnoccluded(at: pt, expectedWindow: win, expectedPid: resolved.pid, expectedWindowId: targetWid) {
                            try fail("OCR target window '\(winTitle)' remained occluded after raising.", code: 3, errorCode: "OCCLUDED")
                        }
                        try session.sleepInterruptible(microseconds: 40_000)
                    }
                    guard let liveSnap = readWindowSnapshot(win), boundsMatch(liveSnap.bounds, frame, tolerance: 2.0) else {
                        try fail("OCR target window '\(winTitle)' moved or resized before click.", code: 3, errorCode: "WINDOW_MOVED")
                    }
                }
                let btn: MouseButtonKind = isRight ? .right : .left
                try session.mouseMove(to: pt)
                try session.sleepInterruptible(microseconds: 12_000)
                let clicks = isDouble ? 2 : 1
                for c in 1...clicks {
                    try session.mouseDown(btn, at: pt, clickState: Int64(c))
                    try session.sleepInterruptible(microseconds: 15_000)
                    session.mouseUp(btn, at: pt, clickState: Int64(c))
                    if c < clicks { try session.sleepInterruptible(microseconds: 25_000) }
                }
                if !dryRun {
                    try session.sleepInterruptible(microseconds: 20_000)
                }
            }
            var out: [String: Any] = [
                "ok": true,
                "action": "click-ocr",
                "app": resolved.name,
                "window": winTitle,
                "query": query,
                "matched": targetHit.toDict(exact: matched[0].exact),
                "double": isDouble,
                "right": isRight,
                "dryRun": dryRun,
                "cleanup": res.cleanup.toDict()
            ]
            if dryRun { out["events"] = res.events }
            try printJSON(out)

        case "obstacles":
            var positionals: [String] = []
            var windowFilter: String? = nil
            var i = 1
            while i < args.count {
                switch args[i] {
                case "--window":
                    i += 1
                    guard i < args.count else { try fail("Missing value for --window", code: 1) }
                    windowFilter = args[i]
                default:
                    if args[i].hasPrefix("--") { try fail("Unknown flag '\(args[i])' for obstacles", code: 1) }
                    positionals.append(args[i])
                }
                i += 1
            }
            guard positionals.count == 1 else {
                try fail("Usage: mac-ax-ctl obstacles <AppName|pid:N> [--window <substr>]")
            }
            try requireTrust()
            let resolved = try resolveApp(positionals[0])
            let axApp = AXUIElementCreateApplication(resolved.pid)
            AXUIElementSetMessagingTimeout(axApp, 1.5)
            let obs = detectNativeObstacles(appElement: axApp, windowFilter: windowFilter)
            try printJSON([
                "ok": true,
                "app": resolved.name,
                "pid": Int(resolved.pid),
                "count": obs.count,
                "obstacles": obs.map { $0.toDict() }
            ])

        case "dismiss":
            var positionals: [String] = []
            var windowFilter: String? = nil
            var prefer = "cancel"
            var allowSubmit = false
            var dryRun = false
            var i = 1
            while i < args.count {
                switch args[i] {
                case "--allow-submit": allowSubmit = true
                case "--dry-run": dryRun = true
                case "--window":
                    i += 1
                    guard i < args.count else { try fail("Missing value for --window", code: 1) }
                    windowFilter = args[i]
                case "--prefer":
                    i += 1
                    guard i < args.count else { try fail("Missing value for --prefer", code: 1) }
                    prefer = args[i].lowercased()
                    if !["cancel", "close", "dismiss", "ok"].contains(prefer) {
                        try fail("Invalid --prefer '\(prefer)' (expected cancel|close|dismiss|ok)", code: 1)
                    }
                default:
                    if args[i].hasPrefix("--") { try fail("Unknown flag '\(args[i])' for dismiss", code: 1) }
                    positionals.append(args[i])
                }
                i += 1
            }
            guard positionals.count == 1 else {
                try fail("Usage: mac-ax-ctl dismiss <AppName|pid:N> [--window <substr>] [--prefer cancel|close|dismiss|ok] [--allow-submit] [--dry-run]")
            }
            try requireTrust()
            let resolved = try resolveApp(positionals[0])
            let axApp = AXUIElementCreateApplication(resolved.pid)
            AXUIElementSetMessagingTimeout(axApp, 1.5)
            let obs = detectNativeObstacles(appElement: axApp, windowFilter: windowFilter)
            guard let top = obs.first else {
                try printJSON([
                    "ok": true,
                    "app": resolved.name,
                    "dismissed": false,
                    "reason": "NO_OBSTACLE",
                    "remainingObstacles": 0
                ])
            }
            func buttonScore(_ b: NativeObstacleButton) -> Int {
                let tl = b.title.lowercased()
                if b.isDestructive && !allowSubmit { return -1 }
                if prefer == "cancel" && (b.isCancel || tl == "cancel" || tl == "avbryt") { return 100 }
                if prefer == "close" && (tl == "close" || tl == "stäng") { return 100 }
                if prefer == "dismiss" && (tl == "dismiss" || tl == "not now" || tl == "skip" || tl == "later" || tl == "decline") { return 100 }
                if prefer == "ok" && (tl == "ok" || tl == "got it" || tl == "done") { return 100 }
                if b.isCancel { return 90 }
                if b.safeDismiss {
                    if tl == "cancel" || tl == "close" || tl == "dismiss" || tl == "not now" || tl == "avbryt" || tl == "stäng" { return 80 }
                    return 70
                }
                if allowSubmit { return b.isDefault ? 50 : 40 }
                return -1
            }
            let scored = top.buttons
                .map { ($0, buttonScore($0)) }
                .filter { $0.1 >= 0 }
                .sorted { $0.1 > $1.1 }
            // C26/G28: Refuse ambiguous tie among equal-priority non-default buttons (score 40), matching JS AMBIGUOUS_DISMISS.
            if let first = scored.first, first.1 == 40 {
                let tieCount = scored.prefix(while: { $0.1 == 40 }).count
                if tieCount > 1 {
                    try fail(
                        "Ambiguous dismiss: \(tieCount) equal-priority non-default buttons on obstacle.",
                        code: 4,
                        errorCode: "AMBIGUOUS_DISMISS",
                        extra: ["ambiguous": true, "count": tieCount, "obstacle": top.toDict()]
                    )
                }
            }
            let chosen = scored.first?.0
            guard let btn = chosen else {
                let hasDestructive = top.buttons.contains { $0.isDestructive }
                try fail(
                    hasDestructive ? "Blocked dismissing obstacle because only destructive/submit buttons are available (pass --allow-submit to confirm)." : "No safe dismiss button found on obstacle.",
                    code: hasDestructive ? 4 : 3,
                    errorCode: hasDestructive ? "SUBMIT_GUARD" : "NO_SAFE_DISMISS",
                    extra: ["blocked": hasDestructive, "obstacle": top.toDict()]
                )
            }
            if !dryRun {
                try gStateStore.withPidMutationLock(resolved.pid) {
                    let perr = AXUIElementPerformAction(btn.element, kAXPressAction as CFString)
                    gStateStore.bumpEpoch(for: resolved.pid)
                    if perr != .success {
                        try fail("AXPress failed on obstacle button '\(btn.title)' (AXError \(perr.rawValue))", code: 3)
                    }
                }
                let dl = nowMs() + 250.0
                while nowMs() < dl {
                    let rem = detectNativeObstacles(appElement: axApp, windowFilter: windowFilter)
                    if rem.count < obs.count { break }
                    usleep(15_000)
                }
            }
            let remaining = dryRun ? obs.count : detectNativeObstacles(appElement: axApp, windowFilter: windowFilter).count
            try printJSON([
                "ok": true,
                "app": resolved.name,
                "dismissed": !dryRun && remaining < obs.count,
                "dryRun": dryRun,
                "obstacleKind": top.kind,
                "obstacleTitle": top.title,
                "button": btn.title,
                "remainingObstacles": remaining
            ])

        case "tile":
            var positionals: [String] = []
            var activateApps = false
            var sawActivate = false
            var sawNoActivate = false
            var stopFlags = false
            for a in args.dropFirst() {
                if !stopFlags && a == "--" { stopFlags = true; continue }
                if !stopFlags {
                    if a == "--activate" { activateApps = true; sawActivate = true; continue }
                    if a == "--no-activate" { activateApps = false; sawNoActivate = true; continue }
                    if a.hasPrefix("-") {
                        try fail("Unknown flag '\(a)' for tile", code: 1)
                    }
                }
                positionals.append(a)
            }
            if sawActivate && sawNoActivate {
                try fail("Cannot combine --activate and --no-activate for tile", code: 1)
            }
            guard positionals.count >= 2 else {
                try fail("Usage: mac-ax-ctl tile <LeftApp> <RightApp> [--activate | --no-activate]", code: 1)
            }
            guard positionals.count == 2 else {
                try fail("Unexpected extra argument '\(positionals[2])' for tile", code: 1)
            }
            try requireTrust()
            let leftSpec = positionals[0]
            let rightSpec = positionals[1]
            let t0 = nowMs()
            let screenGeom: (visible: CGRect, primaryH: CGFloat)? = {
                let readGeom = { () -> (CGRect, CGFloat)? in
                    let screens = NSScreen.screens
                    guard let screen = NSScreen.main ?? screens.first else { return nil }
                    let primary = screens.first(where: { $0.frame.origin == .zero }) ?? screens.first ?? screen
                    return (screen.visibleFrame, primary.frame.size.height)
                }
                return Thread.isMainThread ? readGeom() : DispatchQueue.main.sync(execute: readGeom)
            }()
            guard let geom = screenGeom else {
                try fail("No main screen available", code: 2)
            }
            let visible = geom.visible
            // Quartz/AX global Y=0 is at the top of the primary display (origin == .zero), not screen.frame.
            let primaryH = geom.primaryH
            let x0 = Int(visible.origin.x.rounded())
            let y0 = Int((primaryH - (visible.origin.y + visible.size.height)).rounded())
            let w = Int(visible.size.width.rounded())
            let h = Int(visible.size.height.rounded())
            let half = w / 2

            // Resolve both apps AND pick both windows up front so a failing right target never leaves left half-tiled.
            let leftResolved = try resolveApp(leftSpec)
            let rightResolved = try resolveApp(rightSpec)
            let leftAxApp = AXUIElementCreateApplication(leftResolved.pid)
            AXUIElementSetMessagingTimeout(leftAxApp, 1.0)
            let (leftWin, leftTitle) = try pickWindow(appElement: leftAxApp, appName: leftResolved.name, windowFilter: nil)
            let rightAxApp = AXUIElementCreateApplication(rightResolved.pid)
            AXUIElementSetMessagingTimeout(rightAxApp, 1.0)
            let (rightWin, rightTitle) = try pickWindow(appElement: rightAxApp, appName: rightResolved.name, windowFilter: nil)

            func place(_ resolved: ResolvedApp, axApp: AXUIElement, win: AXUIElement, title: String, x: Int, y: Int, width: Int, height: Int) throws -> [String: Any] {
                let runBody: () throws -> [String: Any] = {
                    return try gStateStore.withPidMutationLock(resolved.pid) {
                        if activateApps {
                            _ = AXUIElementSetAttributeValue(axApp, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
                            _ = resolved.runningApp?.activate(options: [])
                        }
                        let appName = resolved.name
                        var pt = CGPoint(x: x, y: y)
                        var sz = CGSize(width: width, height: height)
                        guard let posVal = AXValueCreate(.cgPoint, &pt),
                              let sizeVal = AXValueCreate(.cgSize, &sz) else {
                            try fail("Failed to create AXValue for tile bounds in \(appName)", code: 3)
                        }
                        let posErr = AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, posVal)
                        gStateStore.bumpEpoch(for: resolved.pid)
                        if posErr != .success {
                            try fail("Failed to set AXPosition on \(appName) (AXError \(posErr.rawValue))", code: 3)
                        }
                        let sizeErr = AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, sizeVal)
                        if sizeErr != .success {
                            try fail("Failed to set AXSize on \(appName) (AXError \(sizeErr.rawValue))", code: 3)
                        }
                        // M7: Require verified read-back of both AXPosition and AXSize; if WindowServer clamped
                        // initial position before size shrank, re-apply position once and re-verify.
                        func readBounds() throws -> (CGPoint, CGSize) {
                            var actualPt = CGPoint.zero
                            var actualSz = CGSize.zero
                            let (rp, rpErr) = fetchSingleAttributeChecked(win, kAXPositionAttribute)
                            guard rpErr == .success, let rpVal = rp, CFGetTypeID(rpVal as AnyObject) == AXValueGetTypeID(),
                                  AXValueGetValue(rpVal as! AXValue, .cgPoint, &actualPt) else {
                                try fail("Failed to read back AXPosition after tile on \(appName) (AXError \(rpErr.rawValue))", code: 3)
                            }
                            let (rs, rsErr) = fetchSingleAttributeChecked(win, kAXSizeAttribute)
                            guard rsErr == .success, let rsVal = rs, CFGetTypeID(rsVal as AnyObject) == AXValueGetTypeID(),
                                  AXValueGetValue(rsVal as! AXValue, .cgSize, &actualSz) else {
                                try fail("Failed to read back AXSize after tile on \(appName) (AXError \(rsErr.rawValue))", code: 3)
                            }
                            return (actualPt, actualSz)
                        }
                        var (actualPt, actualSz) = try readBounds()
                        if abs(Int(actualPt.x.rounded()) - x) > 2 || abs(Int(actualPt.y.rounded()) - y) > 2 {
                            let retryPosErr = AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, posVal)
                            gStateStore.bumpEpoch(for: resolved.pid)
                            if retryPosErr != .success {
                                try fail("Failed to re-apply AXPosition on \(appName) (AXError \(retryPosErr.rawValue))", code: 3)
                            }
                            if abs(Int(actualSz.width.rounded()) - width) > 2 || abs(Int(actualSz.height.rounded()) - height) > 2 {
                                let retrySizeErr = AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, sizeVal)
                                if retrySizeErr != .success {
                                    try fail("Failed to re-apply AXSize on \(appName) (AXError \(retrySizeErr.rawValue))", code: 3)
                                }
                            }
                            (actualPt, actualSz) = try readBounds()
                        }
                        return [
                            "app": appName,
                            "window": title,
                            "activated": activateApps,
                            "requestedBounds": [x, y, width, height],
                            "bounds": [Int(actualPt.x.rounded()), Int(actualPt.y.rounded()), Int(actualSz.width.rounded()), Int(actualSz.height.rounded())]
                        ]
                    }
                }
                return activateApps ? try withOsInputLock(runBody) : try runBody()
            }

            let left = try place(leftResolved, axApp: leftAxApp, win: leftWin, title: leftTitle, x: x0, y: y0, width: half, height: h)
            let right = try place(rightResolved, axApp: rightAxApp, win: rightWin, title: rightTitle, x: x0 + half, y: y0, width: w - half, height: h)
            try printJSON([
                "ok": true,
                "activated": activateApps,
                "ms": Int((nowMs() - t0).rounded()),
                "left": left,
                "right": right
            ])

        case "move-xy":
            var positionals: [String] = []
            var modifiers: [ModifierKey] = []
            var timeoutSec = 30.0
            var stateId: String? = nil
            var dryRun = false
            var i = 1
            while i < args.count {
                switch args[i] {
                case "--modifiers":
                    i += 1
                    guard i < args.count else { try fail("Missing value for --modifiers", code: 1) }
                    modifiers = try parseModifiersList(args[i])
                case "--timeout":
                    i += 1
                    guard i < args.count else { try fail("Missing value for --timeout", code: 1) }
                    timeoutSec = try parseTimeoutSec(args[i])
                case "--state-id":
                    i += 1
                    guard i < args.count, !args[i].isEmpty else { try fail("Missing value for --state-id", code: 1) }
                    stateId = args[i]
                case "--dry-run":
                    dryRun = true
                default:
                    if args[i].hasPrefix("--") { try fail("Unknown flag '\(args[i])' for move-xy", code: 1) }
                    positionals.append(args[i])
                }
                i += 1
            }
            guard positionals.count == 2, let x = Double(positionals[0]), let y = Double(positionals[1]),
                  isValidCoord(x), isValidCoord(y) else {
                try fail("Usage: mac-ax-ctl move-xy <x> <y> [--modifiers <cmd,shift,alt,ctrl>] [--timeout <sec>] [--state-id <id>] [--dry-run]")
            }
            try requireTrust()
            let pt = CGPoint(x: x, y: y)
            let cancelCheck = makeCancelCheck(isDaemon: isDaemon, clientFd: clientFd)
            let res = try runPhysicalInput(
                dryRun: dryRun,
                timeoutSec: timeoutSec,
                stateId: stateId,
                target: .pointer(points: [pt]),
                isDaemon: isDaemon,
                cancelCheck: cancelCheck
            ) { session in
                for mod in modifiers { try session.modifierDown(mod) }
                try session.mouseMove(to: pt)
                for mod in modifiers.reversed() { session.modifierUp(mod) }
            }
            var out: [String: Any] = [
                "ok": true,
                "action": "move-xy",
                "x": x,
                "y": y,
                "trusted": true,
                "dryRun": dryRun,
                "cleanup": res.cleanup.toDict()
            ]
            if !modifiers.isEmpty { out["modifiers"] = modifiers.map { $0.rawValue } }
            if let nextId = res.successorStateId { out["stateId"] = nextId }
            if dryRun { out["events"] = res.events }
            try printJSON(out)

        case "click-xy":
            var positionals: [String] = []
            var appTarget: String? = nil
            var windowFilter: String? = nil
            var allowSubmit = false
            var noActivate = false
            var isDouble = false
            var isRight = false
            var modifiers: [ModifierKey] = []
            var timeoutSec = 30.0
            var stateId: String? = nil
            var dryRun = false
            var i = 1
            while i < args.count {
                switch args[i] {
                case "--app":
                    i += 1
                    guard i < args.count, !args[i].isEmpty else { try fail("Missing value for --app", code: 1) }
                    appTarget = args[i]
                case "--window":
                    i += 1
                    guard i < args.count else { try fail("Missing value for --window", code: 1) }
                    windowFilter = args[i]
                case "--allow-submit": allowSubmit = true
                case "--no-activate": noActivate = true
                case "--double": isDouble = true
                case "--right": isRight = true
                case "--dry-run": dryRun = true
                case "--modifiers":
                    i += 1
                    guard i < args.count else { try fail("Missing value for --modifiers", code: 1) }
                    modifiers = try parseModifiersList(args[i])
                case "--timeout":
                    i += 1
                    guard i < args.count else { try fail("Missing value for --timeout", code: 1) }
                    timeoutSec = try parseTimeoutSec(args[i])
                case "--state-id":
                    i += 1
                    guard i < args.count, !args[i].isEmpty else { try fail("Missing value for --state-id", code: 1) }
                    stateId = args[i]
                default:
                    if args[i].hasPrefix("--") { try fail("Unknown flag '\(args[i])' for click-xy", code: 1) }
                    positionals.append(args[i])
                }
                i += 1
            }
            guard positionals.count == 2, let x = Double(positionals[0]), let y = Double(positionals[1]),
                  isValidCoord(x), isValidCoord(y) else {
                try fail("Usage: mac-ax-ctl click-xy <x> <y> [--app <AppName|pid:N> [--window <substr>] [--allow-submit] [--no-activate]] [--double] [--right] [--modifiers <cmd,shift,alt,ctrl>] [--timeout <sec>] [--state-id <id>] [--dry-run]")
            }
            if appTarget == nil && (windowFilter != nil || noActivate || allowSubmit) {
                try fail("--window, --no-activate, and --allow-submit require --app on click-xy", code: 1)
            }
            try requireTrust()
            var targetPt = CGPoint(x: x, y: y)
            var appWinTarget: AppWindowTarget? = nil
            if let appArg = appTarget {
                let ra = try resolveApp(appArg)
                let axApp = AXUIElementCreateApplication(ra.pid)
                AXUIElementSetMessagingTimeout(axApp, 1.5)
                let (win, wt) = try pickWindow(appElement: axApp, appName: ra.name, windowFilter: windowFilter)
                let snap = readWindowSnapshot(win)
                let (frame, wid) = try resolveOnScreenWindowForApp(pid: ra.pid, expectedBounds: snap?.bounds, titleHint: wt, isMinimized: snap?.minimized ?? false)
                if x < 0 || y < 0 || x >= Double(frame.size.width) || y >= Double(frame.size.height) {
                    try fail("click-xy (\(x), \(y)) outside window '\(wt)' bounds (\(Int(frame.size.width))x\(Int(frame.size.height)))", code: 1)
                }
                appWinTarget = AppWindowTarget(app: ra, axApp: axApp, win: win, winTitle: wt, frame: frame, wid: wid)
                targetPt = CGPoint(x: Double(frame.origin.x) + x, y: Double(frame.origin.y) + y)
            }
            let pt = targetPt
            var savedFocus: SavedFocusAndCursor? = nil
            var didDeliverRightClick = false
            let boundTarget: StateBoundTarget = appWinTarget.map { .semantic(expectedPid: $0.app.pid, windowFilter: windowFilter, expectedWindow: $0.win) } ?? .pointer(points: [pt])
            let cancelCheck = makeCancelCheck(isDaemon: isDaemon, clientFd: clientFd)
            let res = try runPhysicalInput(
                dryRun: dryRun,
                timeoutSec: timeoutSec,
                stateId: stateId,
                target: boundTarget,
                expectFocusOnSuccess: appWinTarget == nil,
                isDaemon: isDaemon,
                cancelCheck: cancelCheck,
                beforeBody: {
                    if !dryRun && appWinTarget != nil {
                        savedFocus = SavedFocusAndCursor.capture()
                    }
                },
                afterCleanup: {
                    if let sf = savedFocus, let awt = appWinTarget {
                        sf.restore(targetPid: awt.app.pid, targetWin: awt.win, keepFocusForRightClick: isRight && didDeliverRightClick)
                    }
                }
            ) { session in
                if let awt = appWinTarget {
                    try prepareTargetWindowForInput(session: session, target: awt, points: [pt], noActivate: noActivate, dryRun: dryRun)
                    // C14/G19: Run pre-event SUBMIT_GUARD on live input before posting modifierDown/mouseMove so blocked clicks never bump epoch.
                    if !dryRun {
                        try guardNativePointForSubmit(at: pt, target: awt, dryRun: false, allowSubmit: allowSubmit)
                    }
                }
                let btn: MouseButtonKind = isRight ? .right : .left
                for mod in modifiers { try session.modifierDown(mod) }
                try session.mouseMove(to: pt)
                try session.sleepInterruptible(microseconds: 12_000)
                let clicks = isDouble ? 2 : 1
                for c in 1...clicks {
                    // G4/C20: Re-verify occlusion, bounds & AX guard before every press; skip slow OCR repeat on 2nd click of --double.
                    if let awt = appWinTarget {
                        try guardNativePointForSubmit(at: pt, target: awt, dryRun: dryRun, allowSubmit: allowSubmit, allowOcrFallback: c == 1)
                    }
                    try session.mouseDown(btn, at: pt, clickState: Int64(c))
                    if isRight { didDeliverRightClick = true }
                    try session.sleepInterruptible(microseconds: 15_000)
                    session.mouseUp(btn, at: pt, clickState: Int64(c))
                    if c < clicks { try session.sleepInterruptible(microseconds: 25_000) }
                }
                for mod in modifiers.reversed() { session.modifierUp(mod) }
                if !dryRun && appWinTarget != nil {
                    try session.sleepInterruptible(microseconds: 20_000)
                }
            }
            var out: [String: Any] = [
                "ok": true,
                "action": "click-xy",
                "x": x,
                "y": y,
                "screenX": Double(pt.x),
                "screenY": Double(pt.y),
                "double": isDouble,
                "right": isRight,
                "trusted": true,
                "dryRun": dryRun,
                "cleanup": res.cleanup.toDict()
            ]
            if let awt = appWinTarget {
                out["app"] = awt.app.name
                out["window"] = awt.winTitle
            }
            if !modifiers.isEmpty { out["modifiers"] = modifiers.map { $0.rawValue } }
            if let nextId = res.successorStateId { out["stateId"] = nextId }
            if dryRun { out["events"] = res.events }
            try printJSON(out)

        case "drag-xy":
            var positionals: [String] = []
            var appTarget: String? = nil
            var windowFilter: String? = nil
            var allowSubmit = false
            var noActivate = false
            var steps = 12
            var modifiers: [ModifierKey] = []
            var timeoutSec = 30.0
            var stateId: String? = nil
            var dryRun = false
            var i = 1
            while i < args.count {
                switch args[i] {
                case "--app":
                    i += 1
                    guard i < args.count, !args[i].isEmpty else { try fail("Missing value for --app", code: 1) }
                    appTarget = args[i]
                case "--window":
                    i += 1
                    guard i < args.count else { try fail("Missing value for --window", code: 1) }
                    windowFilter = args[i]
                case "--allow-submit": allowSubmit = true
                case "--no-activate": noActivate = true
                case "--steps":
                    i += 1
                    guard i < args.count, let s = Int(args[i]) else { try fail("Invalid --steps value", code: 1) }
                    steps = max(2, min(60, s))
                case "--modifiers":
                    i += 1
                    guard i < args.count else { try fail("Missing value for --modifiers", code: 1) }
                    modifiers = try parseModifiersList(args[i])
                case "--timeout":
                    i += 1
                    guard i < args.count else { try fail("Missing value for --timeout", code: 1) }
                    timeoutSec = try parseTimeoutSec(args[i])
                case "--state-id":
                    i += 1
                    guard i < args.count, !args[i].isEmpty else { try fail("Missing value for --state-id", code: 1) }
                    stateId = args[i]
                case "--dry-run":
                    dryRun = true
                default:
                    if args[i].hasPrefix("--") { try fail("Unknown flag '\(args[i])' for drag-xy", code: 1) }
                    positionals.append(args[i])
                }
                i += 1
            }
            guard positionals.count == 4,
                  let x1 = Double(positionals[0]), let y1 = Double(positionals[1]),
                  let x2 = Double(positionals[2]), let y2 = Double(positionals[3]),
                  isValidCoord(x1), isValidCoord(y1), isValidCoord(x2), isValidCoord(y2) else {
                try fail("Usage: mac-ax-ctl drag-xy <x1> <y1> <x2> <y2> [--app <AppName|pid:N> [--window <substr>] [--allow-submit] [--no-activate]] [--steps 12] [--modifiers <cmd,shift,alt,ctrl>] [--timeout <sec>] [--state-id <id>] [--dry-run]")
            }
            if appTarget == nil && (windowFilter != nil || noActivate || allowSubmit) {
                try fail("--window, --no-activate, and --allow-submit require --app on drag-xy", code: 1)
            }
            try requireTrust()
            var p1 = CGPoint(x: x1, y: y1)
            var p2 = CGPoint(x: x2, y: y2)
            var appWinTarget: AppWindowTarget? = nil
            if let appArg = appTarget {
                let ra = try resolveApp(appArg)
                let axApp = AXUIElementCreateApplication(ra.pid)
                AXUIElementSetMessagingTimeout(axApp, 1.5)
                let (win, wt) = try pickWindow(appElement: axApp, appName: ra.name, windowFilter: windowFilter)
                let snap = readWindowSnapshot(win)
                let (frame, wid) = try resolveOnScreenWindowForApp(pid: ra.pid, expectedBounds: snap?.bounds, titleHint: wt, isMinimized: snap?.minimized ?? false)
                if x1 < 0 || y1 < 0 || x1 >= Double(frame.size.width) || y1 >= Double(frame.size.height) ||
                   x2 < 0 || y2 < 0 || x2 >= Double(frame.size.width) || y2 >= Double(frame.size.height) {
                    try fail("drag-xy coordinates outside window '\(wt)' bounds (\(Int(frame.size.width))x\(Int(frame.size.height)))", code: 1)
                }
                appWinTarget = AppWindowTarget(app: ra, axApp: axApp, win: win, winTitle: wt, frame: frame, wid: wid)
                p1 = CGPoint(x: Double(frame.origin.x) + x1, y: Double(frame.origin.y) + y1)
                p2 = CGPoint(x: Double(frame.origin.x) + x2, y: Double(frame.origin.y) + y2)
            }
            var savedFocus: SavedFocusAndCursor? = nil
            let boundTarget: StateBoundTarget = appWinTarget.map { .semantic(expectedPid: $0.app.pid, windowFilter: windowFilter, expectedWindow: $0.win) } ?? .pointer(points: [p1, p2])
            let cancelCheck = makeCancelCheck(isDaemon: isDaemon, clientFd: clientFd)
            let res = try runPhysicalInput(
                dryRun: dryRun,
                timeoutSec: timeoutSec,
                stateId: stateId,
                target: boundTarget,
                expectFocusOnSuccess: appWinTarget == nil,
                isDaemon: isDaemon,
                cancelCheck: cancelCheck,
                beforeBody: {
                    if !dryRun && appWinTarget != nil {
                        savedFocus = SavedFocusAndCursor.capture()
                    }
                },
                afterCleanup: {
                    if let sf = savedFocus, let awt = appWinTarget {
                        sf.restore(targetPid: awt.app.pid, targetWin: awt.win, keepFocusForRightClick: false)
                    }
                }
            ) { session in
                if let awt = appWinTarget {
                    try prepareTargetWindowForInput(session: session, target: awt, points: [p1, p2], noActivate: noActivate, dryRun: dryRun)
                    // C14/G19: Run pre-event SUBMIT_GUARD on live input before posting modifierDown/mouseMove so blocked drags never bump epoch.
                    if !dryRun {
                        try guardNativePointForSubmit(at: p1, target: awt, dryRun: false, allowSubmit: allowSubmit)
                        try guardNativePointForSubmit(at: p2, target: awt, dryRun: false, allowSubmit: allowSubmit)
                    }
                }
                for mod in modifiers { try session.modifierDown(mod) }
                try session.mouseMove(to: p1)
                try session.sleepInterruptible(microseconds: 15_000)
                if let awt = appWinTarget {
                    try guardNativePointForSubmit(at: p1, target: awt, dryRun: dryRun, allowSubmit: allowSubmit)
                    try guardNativePointForSubmit(at: p2, target: awt, dryRun: dryRun, allowSubmit: allowSubmit)
                    // G4: Re-verify p1 occlusion & bounds right before mouseDown after p2's OCR pass completes.
                    if !dryRun {
                        try guardNativePointForSubmit(at: p1, target: awt, dryRun: false, allowSubmit: true, allowOcrFallback: false)
                    }
                }
                try session.mouseDown(.left, at: p1, clickState: 1)
                try session.sleepInterruptible(microseconds: 20_000)
                for s in 1...steps {
                    let frac = Double(s) / Double(steps)
                    let cur = CGPoint(x: Double(p1.x) + Double(p2.x - p1.x) * frac, y: Double(p1.y) + Double(p2.y - p1.y) * frac)
                    try session.mouseDrag(.left, to: cur)
                    try session.sleepInterruptible(microseconds: 12_000)
                }
                session.mouseUp(.left, at: p2, clickState: 1)
                for mod in modifiers.reversed() { session.modifierUp(mod) }
                if !dryRun && appWinTarget != nil {
                    try session.sleepInterruptible(microseconds: 20_000)
                }
            }
            var out: [String: Any] = [
                "ok": true,
                "action": "drag-xy",
                "from": [x1, y1],
                "to": [x2, y2],
                "screenFrom": [Double(p1.x), Double(p1.y)],
                "screenTo": [Double(p2.x), Double(p2.y)],
                "steps": steps,
                "trusted": true,
                "dryRun": dryRun,
                "cleanup": res.cleanup.toDict()
            ]
            if let awt = appWinTarget {
                out["app"] = awt.app.name
                out["window"] = awt.winTitle
            }
            if !modifiers.isEmpty { out["modifiers"] = modifiers.map { $0.rawValue } }
            if let nextId = res.successorStateId { out["stateId"] = nextId }
            if dryRun { out["events"] = res.events }
            try printJSON(out)

        case "type":
            var text: String? = nil
            var explicitTimeout: Double? = nil
            var stateId: String? = nil
            var dryRun = false
            var stopFlags = false
            var i = 1
            while i < args.count {
                if !stopFlags && args[i] == "--" {
                    stopFlags = true
                    i += 1
                    continue
                }
                if !stopFlags {
                    switch args[i] {
                    case "--timeout":
                        i += 1
                        guard i < args.count else { try fail("Missing value for --timeout", code: 1) }
                        explicitTimeout = try parseTimeoutSec(args[i])
                        i += 1; continue
                    case "--state-id":
                        i += 1
                        guard i < args.count, !args[i].isEmpty else { try fail("Missing value for --state-id", code: 1) }
                        stateId = args[i]
                        i += 1; continue
                    case "--dry-run":
                        dryRun = true
                        i += 1; continue
                    default:
                        if args[i].hasPrefix("--") {
                            try fail("Unknown flag '\(args[i])' for type", code: 1)
                        }
                    }
                }
                if text == nil {
                    text = args[i]
                } else {
                    try fail("Unexpected extra argument '\(args[i])' for type", code: 1)
                }
                i += 1
            }
            guard let textVal = text else {
                try fail("Usage: mac-ax-ctl type [--timeout <sec>] [--state-id <id>] [--dry-run] [--] <text>")
            }
            let timeoutSec = explicitTimeout ?? min(55.0, max(30.0, Double(textVal.utf16.count) * 0.015 + 10.0))
            try requireTrust()
            let cancelCheck = makeCancelCheck(isDaemon: isDaemon, clientFd: clientFd)
            let res = try runPhysicalInput(
                dryRun: dryRun,
                timeoutSec: timeoutSec,
                stateId: stateId,
                target: .keyboardFocus,
                isDaemon: isDaemon,
                cancelCheck: cancelCheck
            ) { session in
                let units = Array(textVal.utf16)
                var idx = 0
                while idx < units.count {
                    var chunk: [UniChar] = [units[idx]]
                    if units[idx] >= 0xD800 && units[idx] <= 0xDBFF && idx + 1 < units.count {
                        let low = units[idx + 1]
                        if low >= 0xDC00 && low <= 0xDFFF {
                            chunk.append(low)
                            idx += 1
                        }
                    }
                    try session.typeUnicode(chunk)
                    try session.sleepInterruptible(microseconds: 4_000)
                    idx += 1
                }
            }
            var out: [String: Any] = [
                "ok": true,
                "action": "type",
                "length": textVal.count,
                "trusted": true,
                "dryRun": dryRun,
                "cleanup": res.cleanup.toDict()
            ]
            if let nextId = res.successorStateId { out["stateId"] = nextId }
            if dryRun { out["events"] = res.events }
            try printJSON(out)

        case "hotkey":
            var combo: String? = nil
            var holdMs = 15
            var timeoutSec = 30.0
            var stateId: String? = nil
            var dryRun = false
            var i = 1
            while i < args.count {
                switch args[i] {
                case "--hold-ms":
                    i += 1
                    guard i < args.count, let v = Int(args[i]), v >= 0, v <= 10_000 else {
                        try fail("Invalid --hold-ms (expected 0..10000)", code: 1)
                    }
                    holdMs = v
                case "--timeout":
                    i += 1
                    guard i < args.count else { try fail("Missing value for --timeout", code: 1) }
                    timeoutSec = try parseTimeoutSec(args[i])
                case "--state-id":
                    i += 1
                    guard i < args.count, !args[i].isEmpty else { try fail("Missing value for --state-id", code: 1) }
                    stateId = args[i]
                case "--dry-run":
                    dryRun = true
                default:
                    if combo == nil && !args[i].hasPrefix("--") {
                        combo = args[i]
                    } else if args[i].hasPrefix("--") {
                        try fail("Unknown flag '\(args[i])' for hotkey", code: 1)
                    } else {
                        try fail("Unexpected extra argument '\(args[i])' for hotkey", code: 1)
                    }
                }
                i += 1
            }
            guard let comboVal = combo else {
                try fail("Usage: mac-ax-ctl hotkey <combo> [--hold-ms <ms>] [--timeout <sec>] [--state-id <id>] [--dry-run]")
            }
            let parsed = try parseHotkeySpec(comboVal)
            try requireTrust()
            let cancelCheck = makeCancelCheck(isDaemon: isDaemon, clientFd: clientFd)
            let res = try runPhysicalInput(
                dryRun: dryRun,
                timeoutSec: timeoutSec,
                stateId: stateId,
                target: .keyboardFocus,
                isDaemon: isDaemon,
                cancelCheck: cancelCheck
            ) { session in
                for mod in parsed.modifiers {
                    try session.modifierDown(mod)
                }
                if !parsed.modifiers.isEmpty {
                    try session.sleepInterruptible(microseconds: 5_000)
                }
                try session.keyDown(name: parsed.keyName, keyCode: parsed.keyCode)
                if holdMs > 0 {
                    try session.sleepInterruptible(microseconds: UInt32(holdMs) * 1_000)
                }
                session.keyUp(name: parsed.keyName, keyCode: parsed.keyCode)
                if !parsed.modifiers.isEmpty {
                    try session.sleepInterruptible(microseconds: 5_000)
                }
                for mod in parsed.modifiers.reversed() {
                    session.modifierUp(mod)
                }
            }
            var out: [String: Any] = [
                "ok": true,
                "action": "hotkey",
                "combo": comboVal,
                "key": parsed.keyName,
                "modifiers": parsed.modifiers.map { $0.rawValue },
                "trusted": true,
                "dryRun": dryRun,
                "cleanup": res.cleanup.toDict()
            ]
            if let nextId = res.successorStateId { out["stateId"] = nextId }
            if dryRun { out["events"] = res.events }
            try printJSON(out)

        default:
            try fail("Unknown command: \(cmd)\n\(usage())")
        }
    } catch let ret as AxReturn {
        return ret
    } catch {
        return AxReturn(code: 1, stdout: "", stderr: jsonString(["ok": false, "error": error.localizedDescription], pretty: false) + "\n")
    }
}

func writeAllFD(_ fd: Int32, _ data: Data) -> Bool {
    return data.withUnsafeBytes { raw -> Bool in
        guard let base = raw.baseAddress else { return true }
        var off = 0
        while off < data.count {
            let n = Darwin.write(fd, base.advanced(by: off), data.count - off)
            if n > 0 { off += n }
            else if n < 0 && errno == EINTR { continue }
            else { return false }
        }
        return true
    }
}

func readAllFD(_ fd: Int32, count: Int) -> Data? {
    var out = Data(count: count)
    let ok = out.withUnsafeMutableBytes { raw -> Bool in
        guard let base = raw.baseAddress else { return false }
        var off = 0
        while off < count {
            let n = Darwin.read(fd, base.advanced(by: off), count - off)
            if n > 0 { off += n }
            else if n < 0 && errno == EINTR { continue }
            else { return false }
        }
        return true
    }
    return ok ? out : nil
}

func readU32(_ d: Data, _ off: inout Int) -> UInt32? {
    guard off + 4 <= d.count else { return nil }
    var v: UInt32 = 0
    _ = withUnsafeMutableBytes(of: &v) { dst in
        d.copyBytes(to: dst, from: off..<(off + 4))
    }
    off += 4
    return UInt32(bigEndian: v)
}

func readStr(_ d: Data, _ off: inout Int) -> String? {
    guard let n = readU32(d, &off), off + Int(n) <= d.count else { return nil }
    if n == 0 { return "" }
    guard let s = String(data: d.subdata(in: off..<(off + Int(n))), encoding: .utf8) else { return nil }
    off += Int(n)
    return s
}

func sendReply(_ fd: Int32, status: UInt32, code: Int32, stdout: String, stderr: String) {
    let od = stdout.data(using: .utf8) ?? Data()
    let ed = stderr.data(using: .utf8) ?? Data()
    if od.count > kMaxFrameBytes || ed.count > kMaxFrameBytes {
        let errBytes = "{\"ok\":false,\"error\":\"Reply exceeds 32 MiB frame limit\"}\n".data(using: .utf8) ?? Data()
        var hdr = Data()
        for val in [UInt32(0), UInt32(bitPattern: Int32(2)), UInt32(0), UInt32(errBytes.count)] {
            var be = val.bigEndian
            withUnsafeBytes(of: &be) { hdr.append(contentsOf: $0) }
        }
        _ = writeAllFD(fd, hdr)
        _ = writeAllFD(fd, errBytes)
        return
    }
    var hdr = Data()
    for val in [status, UInt32(bitPattern: code), UInt32(od.count), UInt32(ed.count)] {
        var be = val.bigEndian
        withUnsafeBytes(of: &be) { hdr.append(contentsOf: $0) }
    }
    _ = writeAllFD(fd, hdr)
    if !od.isEmpty { _ = writeAllFD(fd, od) }
    if !ed.isEmpty { _ = writeAllFD(fd, ed) }
}

func exePath() -> String {
    var sz: UInt32 = 0
    _NSGetExecutablePath(nil, &sz)
    var buf = [CChar](repeating: 0, count: Int(sz) + 1)
    if _NSGetExecutablePath(&buf, &sz) == 0 {
        let raw = String(cString: buf)
        if let r = realpath(raw, nil) {
            let s = String(cString: r)
            free(r)
            return s
        }
        return raw
    }
    return CommandLine.arguments[0]
}

func computeVersionStamp() -> String {
    let exe = exePath()
    var st = stat()
    var m: Int64 = 0, s: Int64 = 0
    if stat(exe, &st) == 0 {
        m = Int64(st.st_mtimespec.tv_sec)
        s = Int64(st.st_size)
    }
    return "v3-\(m):\(s)-\(exe)"
}

func installTerminationSignals(isDaemon: Bool) -> [DispatchSourceSignal] {
    let q = DispatchQueue(label: "mac-ax-ctld.signals", qos: .userInteractive)
    var sources: [DispatchSourceSignal] = []
    for sig in [SIGTERM, SIGINT] {
        signal(sig, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: sig, queue: q)
        src.setEventHandler {
            if isDaemon {
                gState.signalStop()
            } else {
                let active = gState.markOneshotSignal("signal")
                if active == 0 {
                    _exit(128 + sig)
                }
            }
        }
        src.resume()
        sources.append(src)
    }
    return sources
}

func runDaemon() -> Never {
    signal(SIGPIPE, SIG_IGN)
    let signalSources = installTerminationSignals(isDaemon: true)
    _ = signalSources
    let uid = getuid()
    let rtDir = ProcessInfo.processInfo.environment["MAC_AX_CTL_SOCK_DIR"].flatMap { $0.isEmpty ? nil : $0 } ?? "/tmp/mac-ax-ctl-\(uid)"
    let dirFd = verifyPrivateDir(rtDir)
    if dirFd < 0 { exit(1) }

    let sockPath = "\(rtDir)/bridge.sock"
    let lockFd = openat(dirFd, "daemon.lock", O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
    if lockFd < 0 { Darwin.close(dirFd); exit(1) }
    var lst = stat()
    if fstat(lockFd, &lst) != 0 || lst.st_uid != uid {
        Darwin.close(lockFd); Darwin.close(dirFd); exit(1)
    }
    var gotLock = false
    for _ in 0..<250 { // up to 2.5s only while an exiting daemon is draining (exit immediately if a live daemon accepts on bridge.sock!)
        if flock(lockFd, LOCK_EX | LOCK_NB) == 0 { gotLock = true; break }
        if errno != EWOULDBLOCK && errno != EAGAIN { break }
        // M2: If bridge.sock already accepts connections, a live daemon owns it - exit immediately instead of waiting as a standby process!
        let probeFd = socket(AF_UNIX, SOCK_STREAM, 0)
        if probeFd >= 0 {
            var pAddr = sockaddr_un()
            pAddr.sun_family = sa_family_t(AF_UNIX)
            let pBytes = Array(sockPath.utf8)
            if pBytes.count < 104 {
                withUnsafeMutablePointer(to: &pAddr.sun_path) { ptr in
                    ptr.withMemoryRebound(to: CChar.self, capacity: 104) { cstr in
                        for i in 0..<pBytes.count { cstr[i] = CChar(bitPattern: pBytes[i]) }
                        cstr[pBytes.count] = 0
                    }
                }
                let cr = withUnsafePointer(to: &pAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        Darwin.connect(probeFd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
                    }
                }
                Darwin.close(probeFd)
                if cr == 0 {
                    Darwin.close(lockFd); Darwin.close(dirFd); exit(0)
                }
            } else {
                Darwin.close(probeFd)
            }
        }
        usleep(10_000)
    }
    if !gotLock {
        Darwin.close(lockFd); Darwin.close(dirFd); exit(0)
    }

    _ = unlinkat(dirFd, "bridge.sock", 0)
    let serverFd = socket(AF_UNIX, SOCK_STREAM, 0)
    if serverFd < 0 { exit(1) }
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = Array(sockPath.utf8)
    guard pathBytes.count < 104 else {
        Darwin.close(serverFd); exit(1)
    }
    withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
        ptr.withMemoryRebound(to: CChar.self, capacity: 104) { cstr in
            for i in 0..<pathBytes.count { cstr[i] = CChar(bitPattern: pathBytes[i]) }
            cstr[pathBytes.count] = 0
        }
    }
    let bindRes = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            Darwin.bind(serverFd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    if bindRes != 0 || listen(serverFd, 64) != 0 {
        _ = unlinkat(dirFd, "bridge.sock", 0); Darwin.close(serverFd); exit(1)
    }
    chmod(sockPath, 0o600)

    var stopPipe: [Int32] = [-1, -1]
    if pipe(&stopPipe) == 0 {
        _ = fcntl(stopPipe[0], F_SETFL, O_NONBLOCK)
        _ = fcntl(stopPipe[1], F_SETFL, O_NONBLOCK)
    }

    let now = ProcessInfo.processInfo.systemUptime
    gState.lock.lock()
    gState.socketPath = sockPath
    gState.versionStamp = computeVersionStamp()
    gState.startedAt = now
    gState.lastActivity = now
    gState.stopWriteFd = stopPipe[1]
    gState.lock.unlock()

    // Pre-warm NSWorkspace + AX trust check on main thread
    _ = AXIsProcessTrusted()
    _ = NSWorkspace.shared.runningApplications

    let watchdog = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
    watchdog.schedule(deadline: .now() + 30.0, repeating: 30.0)
    watchdog.setEventHandler {
        gState.lock.lock()
        let idle = ProcessInfo.processInfo.systemUptime - gState.lastActivity
        let active = gState.inFlight
        gState.lock.unlock()
        if active == 0 && idle >= 600.0 {
            gState.signalStop()
        }
    }
    watchdog.resume()

    let stopReadFd = stopPipe[0]
    let clientSem = DispatchSemaphore(value: 64)
    let acceptQueue = DispatchQueue(label: "mac-ax-ctld.accept", qos: .userInitiated)
    acceptQueue.async {
        while true {
            gState.lock.lock()
            let done = gState.shouldExit
            gState.lock.unlock()
            if done { break }

            var pfds: [pollfd] = [
                pollfd(fd: serverFd, events: Int16(POLLIN), revents: 0),
                pollfd(fd: stopReadFd, events: Int16(POLLIN), revents: 0)
            ]
            let nfd: nfds_t = stopReadFd >= 0 ? 2 : 1
            let pr = poll(&pfds, nfd, 500)
            if pr <= 0 { continue }
            if nfd == 2 && (pfds[1].revents & Int16(POLLIN)) != 0 { break }
            if (pfds[0].revents & Int16(POLLIN)) == 0 { continue }

            let cfd = accept(serverFd, nil, nil)
            if cfd < 0 { continue }

            // Verify peer UID before accepting work
            var euid: uid_t = uid_t.max
            var egid: gid_t = gid_t.max
            if getpeereid(cfd, &euid, &egid) != 0 || euid != uid {
                Darwin.close(cfd)
                continue
            }

            var tv = timeval(tv_sec: 15, tv_usec: 0)
            setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(cfd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

            var acquired = false
            while !acquired {
                gState.lock.lock()
                let exiting = gState.shouldExit
                gState.lock.unlock()
                if exiting {
                    Darwin.close(cfd)
                    break
                }
                if clientSem.wait(timeout: .now() + 0.2) == .success {
                    acquired = true
                }
            }
            if !acquired { break }
            gState.lock.lock()
            gState.lastActivity = ProcessInfo.processInfo.systemUptime
            gState.lock.unlock()

            DispatchQueue.global(qos: .userInitiated).async {
                defer {
                    Darwin.close(cfd)
                    clientSem.signal()
                }
                var firstFrame = true
                while true {
                    let idleLimit = firstFrame ? 15.0 : 60.0
                    let waitStart = ProcessInfo.processInfo.systemUptime
                    var ready = false
                    while ProcessInfo.processInfo.systemUptime - waitStart < idleLimit {
                        gState.lock.lock()
                        let exiting = gState.shouldExit
                        gState.lock.unlock()
                        if exiting { return }
                        var pfd = pollfd(fd: cfd, events: Int16(POLLIN), revents: 0)
                        let pr = poll(&pfd, 1, 200)
                        if pr > 0 {
                            if (pfd.revents & Int16(POLLERR | POLLNVAL)) != 0 { return }
                            if (pfd.revents & Int16(POLLIN | POLLHUP)) != 0 { ready = true; break }
                        } else if pr < 0 && errno != EINTR {
                            return
                        }
                    }
                    if !ready { return }
                    firstFrame = false

                    guard let lenData = readAllFD(cfd, count: 4) else { return }
                    var loff = 0
                    guard let flen = readU32(lenData, &loff), flen > 0, flen <= UInt32(kMaxFrameBytes),
                          let body = readAllFD(cfd, count: Int(flen)) else { return }
                    var off = 0
                    guard let version = readStr(body, &off),
                          let clientCwd = readStr(body, &off),
                          let clientStdin = readStr(body, &off),
                          let argc = readU32(body, &off), argc < 10000 else { return }
                    var args: [String] = []
                    args.reserveCapacity(Int(argc))
                    for _ in 0..<argc {
                        guard let a = readStr(body, &off) else { return }
                        args.append(a)
                    }
                    guard off == body.count else { return }

                    let isDaemonCtl = args.first == "daemon"
                    gState.lock.lock()
                    let stamp = gState.versionStamp
                    gState.lock.unlock()
                    if !isDaemonCtl && !version.isEmpty && version != stamp {
                        sendReply(cfd, status: 1, code: 0, stdout: "", stderr: "")
                        return
                    }
                    gState.lock.lock()
                    gState.inFlight += 1
                    gState.lastActivity = ProcessInfo.processInfo.systemUptime
                    gState.lock.unlock()

                    autoreleasepool {
                        let res = dispatchAx(args, isDaemon: true, clientFd: cfd, clientCwd: clientCwd, clientStdin: clientStdin)
                        sendReply(cfd, status: 0, code: res.code, stdout: res.stdout, stderr: res.stderr)
                    }

                    gState.lock.lock()
                    gState.requests += 1
                    gState.inFlight -= 1
                    gState.lastActivity = ProcessInfo.processInfo.systemUptime
                    gState.lock.unlock()
                    if isDaemonCtl && args.count >= 2 && (args[1] == "stop" || args[1] == "restart") {
                        return
                    }
                }
            }
        }

        // Single clean shutdown path: stop accepting, wait for in-flight replies, then unlink & release lock
        Darwin.close(serverFd)
        let drainStart = ProcessInfo.processInfo.systemUptime
        while ProcessInfo.processInfo.systemUptime - drainStart < 2.0 {
            gState.lock.lock()
            let left = gState.inFlight
            gState.lock.unlock()
            if left <= 0 { break }
            usleep(5_000)
        }
        _ = unlinkat(dirFd, "bridge.sock", 0)
        Darwin.close(lockFd)
        Darwin.close(dirFd)
        _exit(0)
    }

    // Keep RunLoop.main alive so NSWorkspace.shared.runningApplications stays up-to-date (AppKit requirement)
    let keepAlive = Timer(timeInterval: 300.0, repeats: true) { _ in }
    RunLoop.main.add(keepAlive, forMode: .common)
    RunLoop.main.run()
    _exit(0)
}

signal(SIGPIPE, SIG_IGN)
let rawArgs = Array(CommandLine.arguments.dropFirst())
if rawArgs.count == 1 && rawArgs[0] == "--daemon" {
    runDaemon()
}
let oneshotSignals = installTerminationSignals(isDaemon: false)
_ = oneshotSignals
let oneshotArgs = rawArgs.first == "--oneshot" ? Array(rawArgs.dropFirst()) : rawArgs
let out = dispatchAx(oneshotArgs, isDaemon: false)
if !out.stderr.isEmpty, let d = out.stderr.data(using: .utf8) { _ = writeAllFD(STDERR_FILENO, d) }
if !out.stdout.isEmpty, let d = out.stdout.data(using: .utf8) { _ = writeAllFD(STDOUT_FILENO, d) }
exit(out.code)
