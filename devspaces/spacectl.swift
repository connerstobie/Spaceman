// spacectl: facts about macOS Spaces and app windows, printed as JSON, and one switch.
//
//   spacectl spaces                    every display's Spaces in Mission Control order, and the active one
//   spacectl active                    the active Space's ManagedSpaceID on the main display
//   spacectl windows <bundle id>...    normal windows of those apps: id, title, Space ids, bounds
//   spacectl request-capture           ask macOS to list the calling app under Screen Recording
//   spacectl show <space id>           behind a locked screen only: make this Space the current one
//
// `show` exists because macOS ignores the switch gesture while the screen is locked, and a new
// window opens on the Space the window server calls current. The Dock is not told, so the caller
// puts the Space that was showing back before it ends; unlocked it is refused.
// The rest uses the same private, read-only CGS calls Spaceman uses. No SIP changes.
// Window titles need Screen Recording for the responsible process; without it "title" is null.
// Built and run by devspaces; compiled with: swiftc -O spacectl.swift -o spacectl

import AppKit
import CoreGraphics

typealias CGSConnectionID = Int32
@_silgen_name("_CGSDefaultConnection") func cgsDefaultConnection() -> CGSConnectionID
@_silgen_name("CGSGetActiveSpace") func cgsGetActiveSpace(_ cid: CGSConnectionID) -> Int
@_silgen_name("CGSCopyManagedDisplaySpaces")
func cgsCopyManagedDisplaySpaces(_ cid: CGSConnectionID) -> Unmanaged<CFArray>?
@_silgen_name("CGSCopySpacesForWindows")
func cgsCopySpacesForWindows(_ cid: CGSConnectionID, _ mask: Int32, _ wids: CFArray) -> Unmanaged<CFArray>?

@_silgen_name("CGSManagedDisplaySetCurrentSpace")
func cgsManagedDisplaySetCurrentSpace(_ cid: CGSConnectionID, _ display: CFString, _ space: UInt64)
@_silgen_name("CGSShowSpaces") func cgsShowSpaces(_ cid: CGSConnectionID, _ spaces: CFArray)
@_silgen_name("CGSHideSpaces") func cgsHideSpaces(_ cid: CGSConnectionID, _ spaces: CFArray)

let allSpacesMask: Int32 = 0x7

func emit(_ value: Any) {
    guard JSONSerialization.isValidJSONObject(value),
          let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) else {
        FileHandle.standardError.write("spacectl: could not encode output\n".data(using: .utf8)!)
        exit(2)
    }
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write("\n".data(using: .utf8)!)
}

func spaces(_ cid: CGSConnectionID) -> [[String: Any]] {
    guard let raw = cgsCopyManagedDisplaySpaces(cid)?.takeRetainedValue() as? [[String: Any]] else { return [] }
    return raw.map { display in
        let current = (display["Current Space"] as? [String: Any])?["ManagedSpaceID"] as? Int
        let list = (display["Spaces"] as? [[String: Any]] ?? []).compactMap { space -> [String: Any]? in
            guard let spaceID = space["ManagedSpaceID"] as? Int else { return nil }
            return [
                "id": spaceID,
                "uuid": space["uuid"] as? String ?? "",
                "fullscreen": space["TileLayoutManager"] is [String: Any],
            ]
        }
        return [
            "display": display["Display Identifier"] as? String ?? "",
            "current": current ?? NSNull(),
            "spaces": list,
        ]
    }
}

func windows(_ cid: CGSConnectionID, bundleIDs: Set<String>) -> [[String: Any]] {
    let options: CGWindowListOption = [.optionAll, .excludeDesktopElements]
    guard let info = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return [] }
    var bundleByPID: [pid_t: String] = [:]
    var result: [[String: Any]] = []
    for window in info {
        guard let pid = window[kCGWindowOwnerPID as String] as? pid_t,
              let windowID = window[kCGWindowNumber as String] as? Int,
              (window[kCGWindowLayer as String] as? Int) == 0 else { continue }
        if bundleByPID[pid] == nil {
            bundleByPID[pid] = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
        }
        guard let bundle = bundleByPID[pid], bundleIDs.contains(bundle) else { continue }
        let bounds = window[kCGWindowBounds as String] as? [String: Any] ?? [:]
        let width = bounds["Width"] as? Double ?? 0
        let height = bounds["Height"] as? Double ?? 0
        // Skip tooltips, popovers and other helper surfaces.
        guard width >= 100, height >= 100 else { continue }
        let spaceIDs = cgsCopySpacesForWindows(cid, allSpacesMask, [windowID] as CFArray)?
            .takeRetainedValue() as? [Int] ?? []
        result.append([
            "id": windowID,
            "pid": Int(pid),
            "bundle": bundle,
            "title": (window[kCGWindowName as String] as? String) ?? NSNull(),
            "spaces": spaceIDs,
            "onscreen": (window[kCGWindowIsOnscreen as String] as? Bool) ?? false,
            "x": bounds["X"] as? Double ?? 0,
            "y": bounds["Y"] as? Double ?? 0,
            "w": width,
            "h": height,
        ])
    }
    return result
}

func show(_ cid: CGSConnectionID, _ target: Int) -> Bool {
    let session = CGSessionCopyCurrentDictionary() as? [String: Any]
    guard session?["CGSSessionScreenIsLocked"] as? Bool == true else { return false }
    for display in spaces(cid) {
        guard let name = display["display"] as? String, let current = display["current"] as? Int,
              (display["spaces"] as? [[String: Any]] ?? []).contains(where: { $0["id"] as? Int == target })
        else { continue }
        if current != target {
            cgsShowSpaces(cid, [target] as CFArray)
            cgsHideSpaces(cid, [current] as CFArray)
            cgsManagedDisplaySetCurrentSpace(cid, name as CFString, UInt64(target))
        }
        // The window server takes a moment, and a second switch sent before that is lost.
        for _ in 0..<60 where cgsGetActiveSpace(cid) != target { usleep(50_000) }
        usleep(200_000)
        return cgsGetActiveSpace(cid) == target
    }
    return false
}

let args = Array(CommandLine.arguments.dropFirst())
let cid = cgsDefaultConnection()
switch args.first {
case "spaces":
    emit(["active": cgsGetActiveSpace(cid), "displays": spaces(cid)])
case "active":
    print(cgsGetActiveSpace(cid))
case "request-capture":
    // Adds the calling app to the Screen Recording list so the user can switch it on.
    print(CGRequestScreenCaptureAccess())
case "show" where args.count == 2:
    guard let target = Int(args[1]), show(cid, target) else {
        FileHandle.standardError.write("spacectl: no such Space, or the screen is not locked, or macOS did not switch\n".data(using: .utf8)!)
        exit(1)
    }
    print(cgsGetActiveSpace(cid))
case "windows" where args.count > 1:
    let listed = windows(cid, bundleIDs: Set(args.dropFirst()))
    emit(["titlesVisible": CGPreflightScreenCaptureAccess(), "windows": listed])
default:
    let usage = "usage: spacectl spaces | active | windows <bundle id>... | show <space id> | request-capture\n"
    FileHandle.standardError.write(usage.data(using: .utf8)!)
    exit(64)
}
