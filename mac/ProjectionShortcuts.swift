import AppKit
import SwiftUI

// Wire format shared with tools/scrcpy/paneo_shortcuts.h. Only overrides are sent;
// an empty preference leaves upstream's input path completely unchanged.
struct ProjectionKey: Codable, Equatable {
    let key: UInt32
    let modifiers: Int // Shift=1, Control=2, Option=4, Command=8 (either side)

    static let special: [UInt32: String] = [8: "⌫", 9: "⇥", 13: "↩", 27: "Esc", 32: "Space",
        127: "⌦", 0x4000004F: "→", 0x40000050: "←", 0x40000051: "↓", 0x40000052: "↑",
        0x4000004A: "Home", 0x4000004D: "End", 0x4000004B: "Page Up", 0x4000004E: "Page Down"]
    var valid: Bool {
        (modifiers & 10) != 0 && modifiers >= 0 && modifiers <= 15 &&
        ((32...126).contains(key) || Self.special[key] != nil || (0x4000003A...0x40000045).contains(key))
    }
    var label: String {
        let prefix = (modifiers & 2 != 0 ? "⌃" : "") + (modifiers & 4 != 0 ? "⌥" : "") +
            (modifiers & 1 != 0 ? "⇧" : "") + (modifiers & 8 != 0 ? "⌘" : "")
        let name = Self.special[key] ?? ((0x4000003A...0x40000045).contains(key)
            ? "F\(key - 0x4000003A + 1)" : UnicodeScalar(key).map { String($0).uppercased() } ?? "?")
        return prefix + name
    }
    init(key: UInt32, modifiers: Int) { self.key = key; self.modifiers = modifiers }
    init?(event: NSEvent) {
        let flags = event.modifierFlags
        let mods = (flags.contains(.shift) ? 1 : 0) | (flags.contains(.control) ? 2 : 0) |
            (flags.contains(.option) ? 4 : 0) | (flags.contains(.command) ? 8 : 0)
        let specialCodes: [UInt16: UInt32] = [51: 8, 48: 9, 36: 13, 53: 27, 117: 127,
            124: 0x4000004F, 123: 0x40000050, 125: 0x40000051, 126: 0x40000052,
            115: 0x4000004A, 119: 0x4000004D, 116: 0x4000004B, 121: 0x4000004E]
        let functionCodes: [UInt16] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]
        let value: UInt32?
        if let key = specialCodes[event.keyCode] { value = key }
        else if let index = functionCodes.firstIndex(of: event.keyCode) { value = 0x4000003A + UInt32(index) }
        else {
            let chars = event.characters(byApplyingModifiers: [])?.lowercased() ?? ""
            value = chars.unicodeScalars.count == 1 ? chars.unicodeScalars.first?.value : nil
        }
        guard let value else { return nil }
        self.init(key: value, modifiers: mods)
        guard valid else { return nil }
    }
}

struct ProjectionShortcut: Identifiable {
    let id: String
    let title: String
    let group: String
    let key: UInt32
    var shift = false
    var aliases: [UInt32] = []
    var defaultLabel: String {
        ([key] + aliases).map { "MOD + " + ProjectionKey(key: $0, modifiers: shift ? 1 : 0).label }.joined(separator: " / ") +
            (id == "fullscreen" ? " / F11" : "")
    }
    static let all: [Self] = [
        .init(id: "back", title: "Back", group: "Navigation", key: 98, aliases: [8]),
        .init(id: "home", title: "Home screen", group: "Navigation", key: 104),
        .init(id: "apps", title: "Recent apps", group: "Navigation", key: 115),
        .init(id: "menu", title: "Android menu", group: "Navigation", key: 109),
        .init(id: "notifications", title: "Expand notifications (press twice for settings)", group: "Navigation", key: 110),
        .init(id: "collapse", title: "Collapse panels", group: "Navigation", key: 110, shift: true),
        .init(id: "copy", title: "Copy", group: "Clipboard", key: 99),
        .init(id: "cut", title: "Cut", group: "Clipboard", key: 120),
        .init(id: "paste", title: "Paste computer clipboard", group: "Clipboard", key: 118),
        .init(id: "inject", title: "Type clipboard text", group: "Clipboard", key: 118, shift: true),
        .init(id: "fullscreen", title: "Toggle full screen", group: "Window and video", key: 102),
        .init(id: "fit", title: "Resize to remove borders", group: "Window and video", key: 119),
        .init(id: "pixels", title: "Resize to pixel-perfect", group: "Window and video", key: 103),
        .init(id: "left", title: "Rotate display left", group: "Window and video", key: 0x40000050),
        .init(id: "right", title: "Rotate display right", group: "Window and video", key: 0x4000004F),
        .init(id: "flipH", title: "Flip display horizontally", group: "Window and video", key: 0x40000050, shift: true, aliases: [0x4000004F]),
        .init(id: "flipV", title: "Flip display vertically", group: "Window and video", key: 0x40000052, shift: true, aliases: [0x40000051]),
        .init(id: "pause", title: "Pause display", group: "Window and video", key: 122),
        .init(id: "resume", title: "Resume display", group: "Window and video", key: 122, shift: true),
        .init(id: "reset", title: "Reset video capture", group: "Window and video", key: 114, shift: true),
        .init(id: "fps", title: "Toggle FPS logging", group: "Window and video", key: 105),
        .init(id: "quit", title: "Close projection", group: "Window and video", key: 113),
        .init(id: "volumeUp", title: "Volume up", group: "Device controls", key: 0x40000052),
        .init(id: "volumeDown", title: "Volume down", group: "Device controls", key: 0x40000051),
        .init(id: "power", title: "Power button", group: "Device controls", key: 112),
        .init(id: "screenOff", title: "Turn phone screen off", group: "Device controls", key: 111),
        .init(id: "screenOn", title: "Turn phone screen on", group: "Device controls", key: 111, shift: true),
        .init(id: "rotate", title: "Rotate device screen", group: "Device controls", key: 114),
        .init(id: "keyboard", title: "Open phone keyboard settings (HID)", group: "Device controls", key: 107),
    ]
    static let commonIDs = ["back", "home", "apps", "copy", "paste", "fullscreen", "volumeUp", "volumeDown"]
    static let moreIDs = ["cut", "notifications", "screenOff", "collapse", "menu", "inject",
                          "power", "screenOn", "rotate", "keyboard", "quit", "pause", "resume",
                          "left", "right", "fit", "flipH", "flipV", "pixels", "reset", "fps"]
    static func ordered(_ ids: [String]) -> [Self] {
        ids.compactMap { id in all.first { $0.id == id } }
    }

    func matchesDefault(_ binding: ProjectionKey) -> Bool {
        // Upstream accepts extra Control and either/both shortcut modifiers.
        let hasMOD = binding.modifiers & 12 != 0
        return hasMOD && (binding.modifiers & 1 != 0) == shift && ([key] + aliases).contains(binding.key)
    }
}

final class ProjectionShortcutStore: ObservableObject {
    static let defaultsKey = "paneo.projectionShortcuts.v1"
    static let environmentKey = "PANEO_SHORTCUTS_V1"
    @Published private(set) var overrides: [String: ProjectionKey]
    private let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let saved = defaults.data(forKey: Self.defaultsKey).flatMap { try? JSONDecoder().decode([String: ProjectionKey].self, from: $0) } ?? [:]
        // Validate disk data with the same conflict rules used by the editor.
        overrides = [:]
        for action in ProjectionShortcut.all {
            if let binding = saved[action.id], binding.valid,
               conflict(binding, excluding: action.id) == nil { overrides[action.id] = binding }
        }
    }
    func conflict(_ binding: ProjectionKey, excluding id: String) -> ProjectionShortcut? {
        ProjectionShortcut.all.first { action in
            guard action.id != id else { return false }
            // Reserve upstream defaults even if overridden so restoring one row is always safe.
            return action.matchesDefault(binding) || overrides[action.id] == binding
        }
    }
    @discardableResult func set(_ binding: ProjectionKey, for id: String) -> Bool {
        guard ProjectionShortcut.all.contains(where: { $0.id == id }), binding.valid,
              conflict(binding, excluding: id) == nil else { return false }
        overrides[id] = binding
        save()
        return true
    }
    func reset(_ id: String? = nil) {
        if let id { overrides.removeValue(forKey: id) } else { overrides.removeAll() }
        save()
    }
    private func save() { defaults.set(try? JSONEncoder().encode(overrides), forKey: Self.defaultsKey) }
    var wireValue: String? {
        let rows = ProjectionShortcut.all.compactMap { action -> String? in
            guard let binding = overrides[action.id] else { return nil }
            return "\(binding.key),\(binding.modifiers),\(action.key),\(action.shift ? 1 : 0)"
        }
        return rows.isEmpty ? nil : rows.joined(separator: ";")
    }
}

struct ProjectionShortcutsPage: View {
    @StateObject private var store = ProjectionShortcutStore()
    @State private var expanded = false
    @State private var recording: String?
    @State private var error: String?
    private var supportsMapping: Bool {
        ScreenMirror.findScrcpy().flatMap { ScreenMirror.scrcpyMetadata(for: $0)?.shortcutMapping } == true
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(L("Common Shortcuts")).font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Button(L("Restore All Defaults")) { store.reset(); recording = nil; error = nil }
                    .disabled(store.overrides.isEmpty)
            }
            Text(L("MOD means left Command (⌘) or left Option (⌥). Shortcuts work while a projection window is focused."))
                .foregroundStyle(.secondary)
            if !supportsMapping {
                Label(L("Custom shortcuts require Paneo’s bundled projection engine. The current engine uses official defaults."), systemImage: "info.circle")
                    .foregroundStyle(.orange)
            }
            if let error { Text(error).foregroundStyle(.red).accessibilityIdentifier("shortcut-error") }
            shortcutCard(ProjectionShortcut.ordered(ProjectionShortcut.commonIDs))
            DisclosureGroup(isExpanded: $expanded) {
                VStack(alignment: .leading, spacing: 14) {
                    shortcutCard(ProjectionShortcut.ordered(ProjectionShortcut.moreIDs))
                    Text(L("Custom shortcuts replace the action’s default keyboard shortcuts. Mouse shortcuts stay unchanged. Reopen projection windows to apply changes."))
                        .font(.callout).foregroundStyle(.secondary)
                    Text(L("Copy and paste require Android 7 or later and support from the active app. Home and recent apps may behave differently in app projection windows."))
                        .font(.callout).foregroundStyle(.secondary)
                    Text(L("Mouse: right-click to go back, middle-click for Home, button 4 for recent apps, button 5 for notifications. Control-drag pinches/rotates; Shift-drag tilts; Control-Shift-drag tilts horizontally. Double-click a black border to resize."))
                        .font(.callout).foregroundStyle(.secondary)
                }.padding(.top, 10)
            } label: {
                Text(L("More Shortcuts") + " · \(ProjectionShortcut.moreIDs.count)").font(.headline)
            }
            .accessibilityIdentifier("more-projection-shortcuts")
            Text(L("Click a shortcut to customize it. Reopen projection windows to apply changes."))
                .font(.caption).foregroundStyle(.secondary)
        }
        .sheet(isPresented: Binding(get: { recording != nil }, set: { if !$0 { recording = nil } })) {
            VStack(alignment: .leading, spacing: 16) {
                Text(L("Press shortcut…")).font(.headline)
                Text(L("Include Command or Control. Press Escape to cancel. System-reserved shortcuts may be unavailable."))
                if let error { Text(error).foregroundStyle(.red) }
                ShortcutCapture { event in
                    guard let id = recording else { return }
                    if event.keyCode == 53 { recording = nil; error = nil; return }
                    guard let binding = ProjectionKey(event: event) else {
                        error = L("Use Command or Control with a letter, number, symbol, arrow or function key."); return
                    }
                    if let conflict = store.conflict(binding, excluding: id) {
                        error = L("This shortcut is reserved for “{0}”.", L(conflict.title)); return
                    }
                    if store.set(binding, for: id) { recording = nil; error = nil }
                }.frame(width: 1, height: 1)
                Button(L("Cancel")) { recording = nil; error = nil }.keyboardShortcut(.cancelAction)
            }.padding(24).frame(width: 440)
        }
    }

    private func shortcutCard(_ actions: [ProjectionShortcut]) -> some View {
        settingsCard {
            VStack(spacing: 0) {
                ForEach(actions) { action in
                    let custom = store.overrides[action.id]
                    let currentLabel = supportsMapping ? custom?.label ?? action.defaultLabel : action.defaultLabel
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(L(action.id == "back" ? "Go back" : action.title))
                            if custom != nil {
                                Text(L("Default") + ": " + action.defaultLabel)
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Button {
                            recording = action.id; error = nil
                        } label: {
                            Text(currentLabel)
                                .font(.system(.callout, design: .monospaced))
                                .fixedSize()
                        }
                        .controlSize(.small)
                        .disabled(!supportsMapping)
                        .accessibilityLabel(L(action.title) + ", " + currentLabel)
                        .accessibilityIdentifier("shortcut-" + action.id)
                        if custom != nil {
                            Button { store.reset(action.id); recording = nil; error = nil } label: {
                                Image(systemName: "arrow.counterclockwise")
                            }
                            .controlSize(.small)
                            .help(L("Restore Default"))
                            .accessibilityLabel(L("Restore Default") + ": " + L(action.title))
                        }
                    }
                    .padding(.vertical, 8).padding(.horizontal, 12)
                    if action.id != actions.last?.id { Divider() }
                }
            }
        }
    }

}

// First-responder capture confined to the editor sheet; no global event tap or permission.
private struct ShortcutCapture: NSViewRepresentable {
    let receive: (NSEvent) -> Void
    func makeNSView(context: Context) -> CaptureView { let view = CaptureView(); view.receive = receive; return view }
    func updateNSView(_ view: CaptureView, context: Context) { view.receive = receive }
    final class CaptureView: NSView {
        var receive: ((NSEvent) -> Void)?
        override var acceptsFirstResponder: Bool { true }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }; self.window?.makeFirstResponder(self)
            }
        }
        override func keyDown(with event: NSEvent) { if !event.isARepeat { receive?(event) } }
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard window?.firstResponder === self else { return false }
            keyDown(with: event); return true
        }
    }
}
