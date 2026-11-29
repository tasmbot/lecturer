// Native menu bar controller. The Python worker owns audio and the pipeline;
// UI state is driven only by JSONL events, never by parsing human-readable logs.
import AppKit
import SwiftUI
import Darwin

@MainActor
final class Controller: NSObject, ObservableObject, NSApplicationDelegate {
    @Published var state = "Готов к записи"
    @Published var source = UserDefaults.standard.string(forKey: "source") ?? "both"
    @Published var busy = false
    @Published var canStop = false
    @Published var elapsed = 0
    @Published var problem = ""
    @Published var summary = UserDefaults.standard.string(forKey: "summary") ?? ""
    var item: NSStatusItem!
    let popover = NSPopover()
    var worker: Process?
    var timer: Timer?
    var started: Date?
    var completed = false
    var buffer = Data()
    var logHandle: FileHandle?
    let root = (Bundle.main.object(forInfoDictionaryKey: "LecturerRepository") as? String) ?? ""
    var logURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Lecturer/worker.log")
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = NSImage(systemSymbolName: "waveform.circle", accessibilityDescription: "Lecturer")
        item.button?.target = self
        item.button?.action = #selector(toggle)
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: Panel(model: self))
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let started = self.started else { return }
                self.elapsed = Int(Date().timeIntervalSince(started))
            }
        }
    }

    @objc func toggle() {
        if popover.isShown { popover.performClose(nil) }
        else if let button = item.button {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
    }

    func start() {
        guard !busy else { return }
        UserDefaults.standard.set(source, forKey: "source")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: root + "/.venv/bin/python")
        process.currentDirectoryURL = URL(fileURLWithPath: root)
        process.arguments = ["-m", "lecturer", "start", "--source", source, "--events-json"]
        var env = ProcessInfo.processInfo.environment
        // Finder does not inherit the interactive shell's Homebrew PATH.
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        env["PYTHONUNBUFFERED"] = "1"
        env["PYTHONPATH"] = root
        process.environment = env
        let pipe = Pipe()
        process.standardOutput = pipe
        do {
            try FileManager.default.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: logURL.path) {
                FileManager.default.createFile(atPath: logURL.path, contents: nil)
            }
            logHandle = try FileHandle(forWritingTo: logURL)
            logHandle?.seekToEndOfFile()
            process.standardError = logHandle
            buffer = Data(); problem = ""; completed = false
            busy = true; canStop = false; state = "Запускаю…"; elapsed = 0
            worker = process
            try process.run()
            // One reader preserves event order and drains stdout before exit.
            DispatchQueue.global().async { [weak self] in
                while true {
                    let data = pipe.fileHandleForReading.availableData
                    if data.isEmpty { break }
                    DispatchQueue.main.async { self?.receive(data) }
                }
                process.waitUntilExit()
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.receive(Data(), flush: true)
                    self.busy = false; self.canStop = false; self.started = nil
                    if process.terminationStatus != 0 || !self.completed {
                        self.state = "Ошибка"
                        if self.problem.isEmpty { self.problem = "Процесс завершился без результата. Откройте журнал." }
                    }
                    self.worker = nil
                    try? self.logHandle?.close(); self.logHandle = nil
                    self.item.button?.image = NSImage(systemSymbolName: "waveform.circle", accessibilityDescription: "Lecturer")
                }
            }
        } catch {
            worker = nil; busy = false; canStop = false
            state = "Не удалось запустить"; problem = error.localizedDescription
            try? logHandle?.close(); logHandle = nil
        }
    }

    func receive(_ data: Data, flush: Bool = false) {
        buffer.append(data)
        while let newline = buffer.firstIndex(of: 10) {
            let line = Data(buffer[..<newline])
            buffer.removeSubrange(...newline)
            event(line)
        }
        if flush && !buffer.isEmpty { event(buffer); buffer = Data() }
    }

    func event(_ data: Data) {
        guard let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let event = value["event"] as? String else { return }
        if event == "error" || event == "warning" { problem = value["message"] as? String ?? "Ошибка" }
        if event == "state", let phase = value["state"] as? String {
            switch phase {
            case "starting": state = "Загружаю модель…"; canStop = true
            case "recording":
                state = "Идёт запись"; started = Date()
                item.button?.image = NSImage(systemSymbolName: "record.circle.fill", accessibilityDescription: "Recording")
            case "summarizing": state = "Создаю конспект…"; canStop = false; started = nil
            case "exporting": state = "Экспортирую в Anytype…"; canStop = false
            default: break
            }
        }
        if event == "completed" {
            completed = true
            summary = value["summary_path"] as? String ?? ""
            UserDefaults.standard.set(summary, forKey: "summary")
            state = "Обработка завершена"
        }
    }

    func stop() {
        guard let worker, worker.isRunning, canStop else { return }
        canStop = false; state = "Завершаю запись…"
        // SIGINT closes capture gracefully, then summary/export can finish.
        worker.interrupt()
    }

    func open(_ path: String) { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if busy {
            let alert = NSAlert()
            alert.messageText = "Lecturer ещё обрабатывает запись"
            alert.informativeText = "Остановите запись и дождитесь завершения обработки перед выходом."
            alert.runModal()
            return .terminateCancel
        }
        return .terminateNow
    }
}

struct Panel: View {
    @ObservedObject var model: Controller
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Lecturer").font(.title2).bold()
            Text(model.state).foregroundStyle(.secondary)
            Picker("Источник", selection: $model.source) {
                Text("Системный звук").tag("screen")
                Text("Микрофон").tag("mic")
                Text("Системный звук + микрофон").tag("both")
            }.disabled(model.busy)
            Text("Для системного звука выберите выход Lecturer - Screen или Lecturer - AirPods в macOS.")
                .font(.caption).foregroundStyle(.secondary)
            if model.busy {
                Button(model.canStop ? "Остановить · \(model.elapsed / 60):\(String(format: "%02d", model.elapsed % 60))" : "Идёт обработка…") { model.stop() }
                    .disabled(!model.canStop)
            } else {
                Button("Начать запись") { model.start() }.keyboardShortcut("r")
            }
            if !model.problem.isEmpty {
                Text(model.problem).foregroundStyle(.red).font(.caption).textSelection(.enabled)
            }
            Divider()
            Button("Открыть последний конспект") { model.open(model.summary) }
                .disabled(model.summary.isEmpty || !FileManager.default.fileExists(atPath: model.summary))
            Button("Открыть папку последней записи") { model.open((model.summary as NSString).deletingLastPathComponent) }
                .disabled(model.summary.isEmpty)
            Button("Открыть журнал") { model.open(model.logURL.path) }
            Button("Выход") { NSApp.terminate(nil) }
        }.padding(18).frame(width: 340)
    }
}

MainActor.assumeIsolated {
    let application = NSApplication.shared
    let controller = Controller()
    application.delegate = controller
    application.run()
}
