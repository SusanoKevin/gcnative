// gcnative builder: a window for gcnative-build.sh. Drop GameCube or Wii disc images (or folders of
// them), press Build, and it runs the script with them, shows its output, and offers to open each app
// it builds. The repository folder comes from Info.plist (GCNRepo, set by make_gui.sh), else the
// folder that contains this app.
import AppKit
import SwiftUI
import UniformTypeIdentifiers

let discExtensions: Set<String> = ["iso", "gcm", "wbfs"]

/// A disc image to build, with what its header says.
struct Disc: Identifiable, Hashable {
    let url: URL
    let id: String          // game ID, or "?" if the header is unreadable
    let platform: String    // "GameCube", "Wii" or "Unknown"
    let name: String

    /// Reads the disc header: at 0 for .iso/.gcm, at 0x200 in a .wbfs file.
    init(url: URL) {
        self.url = url
        var header = Data()
        if let handle = try? FileHandle(forReadingFrom: url) {
            let magic = (try? handle.read(upToCount: 4)) ?? Data()
            try? handle.seek(toOffset: magic == Data("WBFS".utf8) ? 0x200 : 0)
            header = (try? handle.read(upToCount: 0x60)) ?? Data()
            try? handle.close()
        }
        func word(_ offset: Int) -> UInt32 {
            header.count >= offset + 4
                ? header[offset..<offset + 4].reduce(0) { $0 << 8 | UInt32($1) } : 0
        }
        let isWii = word(0x18) == 0x5D1C_9EA3, isGameCube = word(0x1C) == 0xC233_9F3D
        platform = isWii ? "Wii" : isGameCube ? "GameCube" : "Unknown"
        id = header.count >= 6 ? String(decoding: header[0..<6], as: UTF8.self) : "?"
        let rawName = header.count >= 0x60 ? header[0x20..<0x60].prefix { $0 != 0 } : Data()
        let title = String(decoding: rawName, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        name = title.isEmpty ? url.deletingPathExtension().lastPathComponent : title
    }
}

@MainActor
final class Builder: ObservableObject {
    /// One builder for the window and for files opened with the app (Dock icon, Open With).
    static let shared = Builder()

    @Published var discs: [Disc] = []
    @Published var log = ""
    @Published var status = "Drop GameCube or Wii disc images here."
    @Published var running = false
    @Published var builtApps: [URL] = []
    @Published var failed = false
    private var process: Process?
    private var cancelled = false

    static let repo: URL = {
        if let path = Bundle.main.object(forInfoDictionaryKey: "GCNRepo") as? String,
           FileManager.default.fileExists(atPath: path + "/gcnative-build.sh") {
            return URL(fileURLWithPath: path)
        }
        return Bundle.main.bundleURL.deletingLastPathComponent()
    }()

    /// Adds disc images, and the disc images directly inside any folder, skipping repeats.
    func add(_ urls: [URL]) {
        let fm = FileManager.default
        for url in urls {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            let files = isDir.boolValue
                ? ((try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? [])
                    .sorted { $0.lastPathComponent < $1.lastPathComponent }
                : [url]
            for file in files where discExtensions.contains(file.pathExtension.lowercased())
                && !discs.contains(where: { $0.url == file }) {
                discs.append(Disc(url: file))
            }
        }
        if !running {
            failed = discs.isEmpty
            status = discs.isEmpty ? "No .iso, .gcm or .wbfs files there." : "Ready to build."
        }
    }

    func build() {
        let script = Builder.repo.appendingPathComponent("gcnative-build.sh")
        guard FileManager.default.isExecutableFile(atPath: script.path) else {
            status = "gcnative-build.sh not found in \(Builder.repo.path)."
            failed = true
            return
        }
        log = ""
        builtApps = []
        failed = false
        cancelled = false
        running = true
        status = "Starting…"

        let process = Process()
        // perl puts the script in its own process group, so Cancel can stop make and the compilers too.
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = ["-e", "setpgrp(0, 0); exec @ARGV or die $!", "--", script.path]
            + discs.map(\.url.path)
        var env = ProcessInfo.processInfo.environment
        // Apps opened from Finder get a minimal PATH; the script needs Homebrew's tools.
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
        process.environment = env
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            let text = String(decoding: data, as: UTF8.self)
            Task { @MainActor in self?.receive(text) }
        }
        process.terminationHandler = { [weak self] finished in
            let code = finished.terminationStatus
            Task { @MainActor in self?.finish(code: code) }
        }
        do {
            try process.run()
            self.process = process
        } catch {
            running = false
            failed = true
            status = "Could not start the build: \(error.localizedDescription)"
        }
    }

    func cancel() {
        guard let process, process.isRunning else { return }
        cancelled = true
        kill(-process.processIdentifier, SIGTERM)
        status = "Cancelling…"
    }

    private func receive(_ text: String) {
        log += text
        if log.count > 200_000 { log = String(log.suffix(150_000)) }
        for line in text.split(separator: "\n") {
            if line.hasPrefix("[gcnative] built ") {
                builtApps.append(URL(fileURLWithPath: String(line.dropFirst("[gcnative] built ".count))))
            }
            if !cancelled && (line.hasPrefix("[gcnative]") || line.hasPrefix("[RED]")) {
                status = line.replacingOccurrences(of: "[gcnative] ", with: "")
            }
        }
    }

    private func finish(code: Int32) {
        // Let the last output arrive before the final status.
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(200))
            running = false
            process = nil
            failed = code != 0 && !cancelled
            if cancelled {
                status = "Cancelled."
            } else if code == 0 {
                status = builtApps.count == 1 ? "Built 1 app." : "Built \(builtApps.count) apps."
                discs = []
            } else {
                status = "The build failed (exit \(code)). The log below says why."
            }
        }
    }
}

struct BuilderView: View {
    @ObservedObject private var builder = Builder.shared
    @State private var dropTargeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text("gcnative").font(.title.weight(.semibold))
                Text("Turns a GameCube or Wii disc image you own into a native Mac app.")
                    .foregroundStyle(.secondary)
            }
            discList
            HStack {
                Button("Choose…", action: choose).disabled(builder.running)
                Button("Clear") { builder.discs = [] }.disabled(builder.running || builder.discs.isEmpty)
                Spacer()
                if builder.running {
                    ProgressView().controlSize(.small)
                    Button("Cancel", role: .cancel) { builder.cancel() }
                } else {
                    Button("Build") { builder.build() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(builder.discs.isEmpty)
                }
            }
            Text(builder.status)
                .foregroundStyle(builder.failed ? .red : .primary)
                .lineLimit(2).textSelection(.enabled)
            ForEach(builder.builtApps, id: \.self) { app in
                HStack {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: app.path)).resizable().frame(width: 28, height: 28)
                    Text(app.deletingPathExtension().lastPathComponent)
                    Spacer()
                    Button("Open") { NSWorkspace.shared.open(app) }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([app]) }
                }
            }
            logView
        }
        .padding(20)
        .frame(minWidth: 620, minHeight: 560)
    }

    private var discList: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [6]))
                .foregroundStyle(dropTargeted ? Color.accentColor : .secondary.opacity(0.5))
            if builder.discs.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "opticaldisc").font(.system(size: 34)).foregroundStyle(.secondary)
                    Text("Drop .iso, .gcm or .wbfs files or folders here").foregroundStyle(.secondary)
                }
            } else {
                List {
                    ForEach(builder.discs) { disc in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(disc.url.deletingPathExtension().lastPathComponent)
                                Text("\(disc.platform) · \(disc.id) · \(disc.name)")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if !builder.running {
                                Button { builder.discs.removeAll { $0 == disc } } label: {
                                    Image(systemName: "xmark.circle.fill")
                                }.buttonStyle(.borderless)
                            }
                        }
                    }
                }
                .scrollContentBackground(.hidden)
                .padding(4)
            }
        }
        .frame(height: 170)
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            guard !builder.running else { return false }
            for provider in providers {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    if let url { Task { @MainActor in builder.add([url]) } }
                }
            }
            return true
        }
    }

    private var logView: some View {
        ScrollViewReader { proxy in
            ScrollView {
                Text(builder.log.isEmpty ? " " : builder.log)
                    .font(.system(.caption, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(8)
                Color.clear.frame(height: 1).id("end")
            }
            .background(Color(nsColor: .textBackgroundColor).opacity(0.6))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .onChange(of: builder.log) { proxy.scrollTo("end", anchor: .bottom) }
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.allowedContentTypes = discExtensions.compactMap { UTType(filenameExtension: $0) } + [.folder]
        panel.message = "Choose GameCube or Wii disc images, or folders of them"
        if panel.runModal() == .OK { builder.add(panel.urls) }
    }
}

@main
struct GCNativeBuilderApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        Window("gcnative", id: "main") { BuilderView() }
            .windowResizability(.contentMinSize)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Discs dropped on the Dock icon or opened with the app join the list.
    func application(_ application: NSApplication, open urls: [URL]) {
        Builder.shared.add(urls)
    }
}
