// gcnative launcher: the CFBundleExecutable of every app gcnative builds from a GameCube disc.
// The game comes from Info.plist (GCNGameID, GCNTitle, GCNRunner, GCNModule). Shows a settings
// window built from Resources/launcher.json, writes the chosen values into the runtime's config.ini,
// Config/GFX.ini and Config/GCPadNew.ini (or passes them as runner options), then runs the ModernGekko
// runner (Contents/MacOS/<GCNRunner>) as a child and quits when it exits.
// Saves and settings files: ~/Library/Application Support/GCNative/<game ID>; game output:
// ~/Library/Logs/GCNative/<game ID>.log (the previous run's kept as <game ID>.prev.log).
// Launcher choices are saved as launcher.<id> in this app's preferences. Hold Option while opening the
// app, or pass --launcher, to show the window when "Show this window at launch" is off.
// --no-launcher (or GCN_LAUNCHER=0) starts the game without the window; --list-controllers prints the
// connected gamepads under the names the runner will see, then exits.
import AppKit
import SwiftUI

// MARK: - Settings schema (launcher.json)

struct Setting: Decodable, Identifiable {
    let id: String
    let kind: String          // "choice" or "toggle"
    let level: String         // "basic" or "advanced"
    let label: String
    let note: String
    let target: String        // "config" (config.ini), "gfx" (Config/GFX.ini), "arg" (runner flag), "argvalue" (runner option + value) or "pad" (GCPadNew.ini, PadConfig)
    let section: String?
    let key: String
    let `default`: String
    let options: [[String]]?
    let on: String?
    let off: String?

    func isValid(_ value: String) -> Bool {
        if kind == "toggle" { return value == on || value == off }
        return options?.contains { $0.first == value } ?? false
    }
}

struct Schema: Decodable {
    let settings: [Setting]
    let controls: [[String]]
}

typealias IniEntry = (section: String, key: String, value: String)

enum Game {
    private static func info(_ key: String) -> String {
        Bundle.main.object(forInfoDictionaryKey: key) as? String ?? ""
    }
    static let id = info("GCNGameID")
    static let title = info("GCNTitle")
    static let runnerName = info("GCNRunner")
    static let moduleName = info("GCNModule")
    /// "GameCube" or "Wii"; apps built before GCNPlatform existed are GameCube.
    static let platform = info("GCNPlatform").isEmpty ? "GameCube" : info("GCNPlatform")
    static var isComplete: Bool { ![id, title, runnerName, moduleName].contains("") }
}

enum Paths {
    static let resources = Bundle.main.resourceURL!
    static let runner = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/\(Game.runnerName)")
    static let game = resources.appendingPathComponent("game")
    static let module = resources.appendingPathComponent(Game.moduleName)
    static let userDir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/GCNative/\(Game.id)")
    static let logDir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/GCNative")
}

// MARK: - Model

final class LauncherModel: ObservableObject {
    let schema: Schema
    @Published var values: [String: String] = [:]
    @Published var showAtLaunch: Bool

    private let defaults = UserDefaults.standard

    init(schema: Schema) {
        self.schema = schema
        showAtLaunch = defaults.object(forKey: "launcher.showWindow") as? Bool ?? true
        var resolved: [String: String] = [:]
        for s in schema.settings {
            let saved = defaults.string(forKey: "launcher.\(s.id)")
            resolved[s.id] = saved.flatMap { s.isValid($0) ? $0 : nil } ?? s.default
        }
        values = resolved
    }

    func binding(_ s: Setting) -> Binding<String> {
        Binding(get: { self.values[s.id] ?? s.default }, set: { self.values[s.id] = $0 })
    }

    func toggleBinding(_ s: Setting) -> Binding<Bool> {
        Binding(get: { self.values[s.id] == s.on }, set: { self.values[s.id] = ($0 ? s.on : s.off) ?? s.default })
    }

    var changedFromDefaults: Bool { schema.settings.contains { values[$0.id] != $0.default } }

    func resetToDefaults() {
        values = Dictionary(uniqueKeysWithValues: schema.settings.map { ($0.id, $0.default) })
    }

    func save() {
        for s in schema.settings { defaults.set(values[s.id], forKey: "launcher.\(s.id)") }
        defaults.set(showAtLaunch, forKey: "launcher.showWindow")
    }
}

// MARK: - Writing the runtime's settings

enum IniFile {
    /// Sets each [section] key = value in an INI file, keeping every other line as it is.
    static func update(_ url: URL, _ entries: [IniEntry]) throws {
        var lines = ((try? String(contentsOf: url, encoding: .utf8)) ?? "").components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        for e in entries {
            let header = "[\(e.section)]"
            guard let start = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == header }) else {
                if !lines.isEmpty { lines.append("") }
                lines.append(contentsOf: [header, "\(e.key) = \(e.value)"])
                continue
            }
            let end = lines[(start + 1)...].firstIndex { $0.trimmingCharacters(in: .whitespaces).hasPrefix("[") } ?? lines.count
            let existing = lines[(start + 1)..<end].firstIndex { line in
                line.split(separator: "=", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces) == e.key
            }
            if let i = existing { lines[i] = "\(e.key) = \(e.value)" } else { lines.insert("\(e.key) = \(e.value)", at: end) }
        }
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
    }
}

enum Controllers {
    /// The connected gamepads, named as SDL (and so the runner's Dolphin) names them, in SDL's order.
    static func connected() -> [String] {
        guard SDL_Init(SDL_INIT_GAMEPAD) else { return [] }
        defer { SDL_QuitSubSystem(SDL_INIT_GAMEPAD) }
        // Pads handled by Apple's GameController framework show up only after the run loop has turned.
        let deadline = Date(timeIntervalSinceNow: 1.5)
        repeat {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
            SDL_UpdateGamepads()
        } while !SDL_HasGamepad() && Date() < deadline
        var count: Int32 = 0
        guard let ids = SDL_GetGamepads(&count) else { return [] }
        defer { SDL_free(ids) }
        return (0..<Int(count)).compactMap { i in SDL_GetGamepadNameForID(ids[i]).map { String(cString: $0) } }
    }
}

/// Writes Config/GCPadNew.ini for GameCube port 1: the first gamepad with the keyboard alongside it,
/// or the keyboard alone. Gamepad buttons are positional (Button S = bottom face button on any pad).
enum PadConfig {
    static let keyboard = "Quartz/0/Keyboard & Mouse"

    // GameCube control, gamepad input, keyboard key
    static let bindings: [(control: String, pad: String, key: String)] = [
        ("Buttons/A", "Button S", "X"), ("Buttons/B", "Button E", "Z"),
        ("Buttons/X", "Button W", "C"), ("Buttons/Y", "Button N", "S"),
        ("Buttons/Z", "Shoulder R", "D"), ("Buttons/Start", "Start", "Return"),
        ("Main Stick/Up", "Left Y+", "Up Arrow"), ("Main Stick/Down", "Left Y-", "Down Arrow"),
        ("Main Stick/Left", "Left X-", "Left Arrow"), ("Main Stick/Right", "Left X+", "Right Arrow"),
        ("C-Stick/Up", "Right Y+", "I"), ("C-Stick/Down", "Right Y-", "K"),
        ("C-Stick/Left", "Right X-", "J"), ("C-Stick/Right", "Right X+", "L"),
        ("Triggers/L", "Trigger L", "Q"), ("Triggers/R", "Trigger R", "W"),
        ("Triggers/L-Analog", "Trigger L", ""), ("Triggers/R-Analog", "Trigger R", ""),
        ("D-Pad/Up", "Pad N", "T"), ("D-Pad/Down", "Pad S", "G"),
        ("D-Pad/Left", "Pad W", "F"), ("D-Pad/Right", "Pad E", "H"),
    ]
    static let calibration = "100.00 141.42 100.00 141.42 100.00 141.42 100.00 141.42"

    static func write(_ url: URL, gamepad: String?, rumble: Bool) throws {
        var lines = ["[GCPad1]"]
        if let gamepad {
            lines.append("Device = SDL/0/\(gamepad)")
            for b in bindings {
                let key = b.key.isEmpty ? "" : " | `\(keyboard):\(b.key)`"
                lines.append("\(b.control) = `\(b.pad)`\(key)")
            }
            lines.append("Main Stick/Modifier = `\(keyboard):Left Shift`")
            if rumble { lines.append("Rumble/Motor = `Motor L` | `Motor R`") }
        } else {
            lines.append("Device = \(keyboard)")
            for b in bindings where !b.key.isEmpty { lines.append("\(b.control) = `\(b.key)`") }
            lines.append("Main Stick/Modifier = `Left Shift`")
        }
        lines += ["Main Stick/Calibration = \(calibration)", "C-Stick/Calibration = \(calibration)"]
        try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
    }
}

enum GameRunner {
    static var process: Process?

    /// Writes the resolved settings, then starts the runner. Returns an error message on failure.
    static func start(_ model: LauncherModel) -> String? {
        let fm = FileManager.default
        let config = Paths.userDir.appendingPathComponent("Config")
        do {
            try fm.createDirectory(at: config, withIntermediateDirectories: true)
            try fm.createDirectory(at: Paths.logDir, withIntermediateDirectories: true)
            // The runner never creates Cache, and without it no shader cache is saved between launches.
            try fm.createDirectory(at: Paths.userDir.appendingPathComponent("Cache"), withIntermediateDirectories: true)
            let pad = config.appendingPathComponent("GCPadNew.ini")
            switch model.values["controller"] {
            case "custom":
                if !fm.fileExists(atPath: pad.path) {
                    try fm.copyItem(at: Paths.resources.appendingPathComponent("GCPadNew.ini"), to: pad)
                }
            case "keyboard":
                try PadConfig.write(pad, gamepad: nil, rumble: false)
            default:
                try PadConfig.write(pad, gamepad: Controllers.connected().first, rumble: model.values["rumble"] == "on")
            }
            var configEntries: [IniEntry] = []
            var gfxEntries: [IniEntry] = [("Settings", "SSAA", "False")]
            var args = ["--game", Paths.game.path, "--module", Paths.module.path,
                        "--user-dir", Paths.userDir.path, "--title", Game.title]
            for s in model.schema.settings {
                let v = model.values[s.id] ?? s.default
                switch s.target {
                case "config": configEntries.append((s.section ?? "Video", s.key, v))
                case "gfx": gfxEntries.append((s.section ?? "Settings", s.key, v))
                case "arg": if v == s.off { args.append(s.key) }   // a runner flag for the setting's off state (Sound off -> --mute)
                case "argvalue": args += [s.key, v]                // a runner option with the value (--graphics Metal)
                default: break
                }
            }
            try writeFrontendConfig(Paths.userDir.appendingPathComponent("config.ini"), configEntries)
            try IniFile.update(config.appendingPathComponent("GFX.ini"), gfxEntries)

            let log = Paths.logDir.appendingPathComponent("\(Game.id).log")
            let prev = Paths.logDir.appendingPathComponent("\(Game.id).prev.log")
            try? fm.removeItem(at: prev)
            try? fm.moveItem(at: log, to: prev)
            fm.createFile(atPath: log.path, contents: nil)
            let handle = try FileHandle(forWritingTo: log)

            let p = Process()
            p.executableURL = Paths.runner
            p.arguments = args
            p.currentDirectoryURL = Paths.userDir
            p.standardOutput = handle
            p.standardError = handle
            p.terminationHandler = { _ in DispatchQueue.main.async { NSApp.terminate(nil) } }
            try p.run()
            process = p
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// The runner reads config.ini's [Video] keys as "key=value".
    private static func writeFrontendConfig(_ url: URL, _ entries: [IniEntry]) throws {
        var text = "# Written by the gcnative launcher on every launch.\n[Video]\n"
        for e in entries where e.section == "Video" { text += "\(e.key)=\(e.value)\n" }
        text += "[Input]\n"
        try text.write(to: url, atomically: true, encoding: .utf8)
    }
}

// MARK: - Views

struct Box<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .padding(.horizontal, 14).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 10).fill(.background.secondary))
    }
}

struct SettingRow: View {
    let setting: Setting
    @ObservedObject var model: LauncherModel

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(setting.label)
                Spacer()
                if setting.kind == "toggle" {
                    Toggle("", isOn: model.toggleBinding(setting)).toggleStyle(.switch).labelsHidden()
                } else {
                    Picker("", selection: model.binding(setting)) {
                        ForEach(setting.options ?? [], id: \.self) { o in Text(o[1]).tag(o[0]) }
                    }
                    .labelsHidden().fixedSize()
                }
            }
            if !setting.note.isEmpty {
                Text(setting.note).font(.footnote).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 7)
    }
}

struct SettingsBox: View {
    let items: [Setting]
    @ObservedObject var model: LauncherModel

    var body: some View {
        Box {
            ForEach(Array(items.enumerated()), id: \.element.id) { i, s in
                SettingRow(setting: s, model: model)
                if i < items.count - 1 { Divider() }
            }
        }
    }
}

struct LauncherView: View {
    @ObservedObject var model: LauncherModel
    let play: () -> Void
    @State private var showAdvanced = false
    @State private var showControls = false
    @State private var gamepads: [String] = []

    var body: some View {
        VStack(spacing: 14) {
            header
            ScrollView {
                VStack(spacing: 12) {
                    SettingsBox(items: model.schema.settings.filter { $0.level == "basic" }, model: model)
                    controllerStatus
                    DisclosureGroup("Advanced settings", isExpanded: $showAdvanced) {
                        SettingsBox(items: model.schema.settings.filter { $0.level == "advanced" }, model: model)
                            .padding(.top, 6)
                    }
                    DisclosureGroup("Keyboard controls", isExpanded: $showControls) { controls }
                    if model.changedFromDefaults {
                        Button("Restore Defaults") { model.resetToDefaults() }.buttonStyle(.link)
                    }
                }
                .padding(.horizontal, 2)
            }
            lastLine
        }
        .padding(20)
        .frame(width: 480, height: 720)
        .onAppear { gamepads = Controllers.connected() }
    }

    private var header: some View {
        VStack(spacing: 6) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 72, height: 72)
            Text(Game.title).font(.title2.weight(.semibold)).multilineTextAlignment(.center)
            Text("\(Game.platform) · native recompilation").font(.callout).foregroundStyle(.secondary)
            Button(action: play) {
                Label("Play", systemImage: "play.fill")
                    .font(.system(.title3, design: .rounded).weight(.semibold)).padding(.horizontal, 30)
            }
            .buttonStyle(.glassProminent)
            .controlSize(.extraLarge)
            .keyboardShortcut(.defaultAction)
            .padding(.top, 8)
        }
        .padding(.top, 8)
    }

    private var controllerStatus: some View {
        HStack {
            Image(systemName: "gamecontroller")
            Text(gamepads.first.map { "Connected: \($0)" } ?? "No controller connected (keyboard only)")
                .font(.callout).foregroundStyle(.secondary)
            Spacer()
            Button("Refresh") { gamepads = Controllers.connected() }.buttonStyle(.link)
        }
        .padding(.horizontal, 4)
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 6) {
            Box {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 7) {
                    GridRow {
                        Text("GameCube").bold(); Text("Keyboard").bold(); Text("Controller").bold()
                    }
                    ForEach(model.schema.controls, id: \.self) { c in
                        GridRow {
                            Text(c[0])
                            Text(c[1]).foregroundStyle(.secondary)
                            Text(c.count > 2 ? c[2] : "").foregroundStyle(.secondary)
                        }
                    }
                }
                .font(.callout)
                .padding(.vertical, 6)
            }
            Text("Mapping file: ~/Library/Application Support/GCNative/\(Game.id)/Config/GCPadNew.ini")
                .font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
        }
        .padding(.top, 6)
    }

    private var lastLine: some View {
        VStack(spacing: 4) {
            Toggle("Show this window at launch", isOn: $model.showAtLaunch).toggleStyle(.checkbox)
            if !model.showAtLaunch {
                Text("Hold Option (⌥) while opening the app to see it again.").font(.footnote)
            }
        }
        .foregroundStyle(.secondary)
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow?
    var model: LauncherModel?

    func applicationDidFinishLaunching(_ note: Notification) {
        guard Game.isComplete else {
            fail("This app's Info.plist does not name its game (GCNGameID, GCNTitle, GCNRunner, GCNModule). Rebuild it with gcnative.")
            return
        }
        let loaded: LauncherModel
        do {
            let data = try Data(contentsOf: Paths.resources.appendingPathComponent("launcher.json"))
            loaded = LauncherModel(schema: try JSONDecoder().decode(Schema.self, from: data))
        } catch {
            fail("The app's settings list (launcher.json) could not be read: \(error.localizedDescription)")
            return
        }
        model = loaded
        let args = CommandLine.arguments
        let skipWindow = args.contains("--no-launcher") || ProcessInfo.processInfo.environment["GCN_LAUNCHER"] == "0"
        let wantWindow = loaded.showAtLaunch || NSEvent.modifierFlags.contains(.option) || args.contains("--launcher")
        if !skipWindow && wantWindow { showWindow(loaded) } else { play() }
    }

    private func showWindow(_ model: LauncherModel) {
        let w = NSWindow(contentRect: .zero, styleMask: [.titled, .closable, .fullSizeContentView],
                         backing: .buffered, defer: false)
        w.titlebarAppearsTransparent = true
        w.title = Game.title
        w.contentView = NSHostingView(rootView: LauncherView(model: model, play: { [weak self] in self?.play() }))
        w.center()
        w.isReleasedWhenClosed = false
        window = w
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func play() {
        guard let model else { return }
        model.save()
        if let message = GameRunner.start(model) { fail("The game could not start: \(message)"); return }
        window?.orderOut(nil)
        NSApp.setActivationPolicy(.accessory)   // the game's own window takes the Dock while it runs
    }

    private func fail(_ message: String) {
        let a = NSAlert()
        a.alertStyle = .critical
        a.messageText = Game.title
        a.informativeText = message
        a.runModal()
        NSApp.terminate(nil)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool {
        GameRunner.process == nil
    }

    func applicationWillTerminate(_ note: Notification) {
        if let p = GameRunner.process, p.isRunning { p.interrupt() }
    }
}

if CommandLine.arguments.contains("--list-controllers") {
    let pads = Controllers.connected()
    print(pads.isEmpty ? "no controllers connected" : pads.joined(separator: "\n"))
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
let mainMenu = NSMenu()
let appItem = NSMenuItem()
appItem.submenu = NSMenu()
appItem.submenu?.addItem(withTitle: "Quit \(Game.title)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
mainMenu.addItem(appItem)
app.mainMenu = mainMenu
app.run()
