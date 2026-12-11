// Native menu bar controller. The Python worker owns audio and the pipeline;
// UI state is driven only by JSONL events, never by parsing human-readable logs.
import AppKit
import SwiftUI
import Darwin
import ServiceManagement
import UserNotifications
import Combine

@MainActor
final class Controller: NSObject, ObservableObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    @Published var state = "Готов к записи"
    @Published var source = UserDefaults.standard.string(forKey: "source") ?? "both"
    @Published var busy = false {
        didSet {
            // Finish worker cleanup and final notifications before relaunch.
            if !busy { DispatchQueue.main.async { self.updates.resumeWhenIdle() } }
        }
    }
    lazy var updates = Updates(isBusy: { [weak self] in self?.busy ?? false })
    var updateObservation: AnyCancellable?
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
    var settingsWindow: NSWindow?
    @Published var atLogin = false
    @Published var settingsMessage = ""
    @Published var notificationStatus = "Не проверено"
    let root = (Bundle.main.object(forInfoDictionaryKey: "LecturerRepository") as? String) ?? ""
    // Missing files do not change a standalone app into a local development build.
    var isStandalone: Bool { root.isEmpty }
    var expectedWorker: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/LecturerWorker.app/Contents/MacOS/lecturer-worker")
    }
    var bundledWorker: URL? {
        return FileManager.default.isExecutableFile(atPath: expectedWorker.path) ? expectedWorker : nil
    }
    var supportURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Lecturer", isDirectory: true)
    }
    var configURL: URL {
        isStandalone ? supportURL.appendingPathComponent(".env") : URL(fileURLWithPath: root + "/.env")
    }
    var logURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Lecturer/worker.log")
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        do {
            try FileManager.default.createDirectory(at: supportURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            if isStandalone && !FileManager.default.fileExists(atPath: configURL.path),
               let example = Bundle.main.url(forResource: "Config", withExtension: "example") {
                try Data(contentsOf: example).write(to: configURL, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
            }
        } catch { settingsMessage = "Не удалось подготовить конфигурацию: \(error.localizedDescription)" }
        UNUserNotificationCenter.current().delegate = self
        refreshPreferencesStatus()
        updates.start(standalone: isStandalone)
        updateObservation = updates.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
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
        guard !busy, !updates.gate.installationRequested else { return }
        if isStandalone && bundledWorker == nil {
            state = "Приложение перемещено или установлено не полностью"
            problem = "Закройте Lecturer через «Выход» и запустите его заново из Applications. Если ошибка повторится, скопируйте туда целиком Lecturer.app. Устанавливать Python не требуется."
            return
        }
        if !isStandalone && !FileManager.default.isExecutableFile(atPath: root + "/.venv/bin/python") {
            state = "Окружение разработки недоступно"
            problem = "Эта локальная сборка требует .venv в checkout. Используйте автономную сборку Lecturer.app или выполните setup.sh в репозитории."
            return
        }
        UserDefaults.standard.set(source, forKey: "source")
        let process = Process()
        process.executableURL = isStandalone ? expectedWorker : URL(fileURLWithPath: root + "/.venv/bin/python")
        process.currentDirectoryURL = isStandalone ? supportURL : URL(fileURLWithPath: root)
        process.arguments = (isStandalone ? [] : ["-m", "lecturer"]) + ["start", "--source", source, "--events-json"]
        var env = ProcessInfo.processInfo.environment
        // Finder does not inherit the interactive shell's Homebrew PATH.
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        env["PYTHONUNBUFFERED"] = "1"
        if !isStandalone { env["PYTHONPATH"] = root }
        else { env.removeValue(forKey: "PYTHONPATH"); env.removeValue(forKey: "PYTHONHOME") }
        env["LECTURER_ENV_FILE"] = configURL.path
        env["LECTURER_CAPTURE_BACKEND"] = UserDefaults.standard.string(forKey: "captureBackend") ?? "native"
        env["LECTURER_NATIVE_HELPER"] = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/LecturerCapture").path
        // The GUI toggle is authoritative even if an imported .env enables WAV.
        env["LECTURER_SAVE_SOURCE_AUDIO"] = UserDefaults.standard.bool(forKey: "saveSourceAudio") ? "true" : "false"
        // Only explicit GUI overrides win over .env; empty fields inherit it.
        for (key, variable) in [
            "microphone": "LECTURER_MIC_DEVICE",
            "sessionsRoot": "LECTURER_SESSIONS_ROOT",
            "whisperModel": "LECTURER_WHISPER_MODEL_PATH",
            "language": "LECTURER_WHISPER_LANGUAGE",
            "micGain": "LECTURER_MIC_GAIN",
            "systemGain": "LECTURER_SYSTEM_GAIN",
        ] {
            let value = UserDefaults.standard.string(forKey: key)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !value.isEmpty { env[variable] = value }
        }
        let exportChoice = UserDefaults.standard.string(forKey: "anytypeExport") ?? "inherit"
        if exportChoice != "inherit" { env["LECTURER_ANYTYPE_ENABLED"] = exportChoice }
        for key in ["LECTURER_MIC_GAIN", "LECTURER_SYSTEM_GAIN"] {
            if let raw = env[key], Double(raw).map({ $0.isFinite && $0 >= 0 }) != true {
                problem = "Усиление должно быть неотрицательным числом (например 1.0)."
                return
            }
        }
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
                    self.notify(
                        title: self.completed ? (self.problem.isEmpty ? "Конспект готов" : "Обработка завершена с предупреждением") : "Ошибка Lecturer",
                        body: self.problem.isEmpty ? "Нажмите, чтобы открыть результат записи." : self.problem,
                        path: self.completed ? (FileManager.default.fileExists(atPath: self.summary) ? self.summary : (self.summary as NSString).deletingLastPathComponent) : self.logURL.path
                    )
                    self.worker = nil
                    try? self.logHandle?.close(); self.logHandle = nil
                    self.item.button?.image = NSImage(systemSymbolName: "waveform.circle", accessibilityDescription: "Lecturer")
                }
            }
        } catch {
            worker = nil; busy = false; canStop = false
            state = "Не удалось запустить"; problem = error.localizedDescription
            try? logHandle?.close(); logHandle = nil
            notify(title: "Не удалось запустить запись", body: problem, path: logURL.path)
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
                state = "Идёт запись"
                if started == nil { started = Date() }
                item.button?.image = NSImage(systemSymbolName: "record.circle.fill", accessibilityDescription: "Recording")
            case "reconnecting": state = "Переподключаю аудио…"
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

    func showSettings() {
        popover.performClose(nil)
        refreshPreferencesStatus()
        if settingsWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: PreferencesPanel(model: self)))
            window.title = "Настройки Lecturer"
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.isReleasedWhenClosed = false
            window.center()
            settingsWindow = window
        }
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func importConfig() {
        guard !busy else { return }
        let picker = NSOpenPanel()
        picker.showsHiddenFiles = true
        picker.canChooseDirectories = false
        picker.allowsMultipleSelection = false
        picker.message = "Выберите .env из прежнего checkout Lecturer. Он будет скопирован в настройки приложения."
        guard picker.runModal() == .OK, let url = picker.url else { return }
        let alert = NSAlert()
        alert.messageText = "Заменить конфигурацию приложения?"
        alert.informativeText = "Будут импортированы настройки и ключи Anytype из выбранного файла."
        alert.addButton(withTitle: "Импортировать")
        alert.addButton(withTitle: "Отмена")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do {
            try Data(contentsOf: url).write(to: configURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
            settingsMessage = "Конфигурация импортирована. Сохранение WAV управляется переключателем отдельно."
        } catch { settingsMessage = error.localizedDescription }
    }

    func refreshPreferencesStatus() {
        atLogin = SMAppService.mainApp.status == .enabled
        UNUserNotificationCenter.current().getNotificationSettings { result in
            let label: String
            switch result.authorizationStatus {
            case .authorized, .provisional, .ephemeral: label = "Разрешены"
            case .denied: label = "Отключены в macOS"
            default: label = "Разрешение ещё не запрошено"
            }
            DispatchQueue.main.async { self.notificationStatus = label }
        }
    }

    func setLogin(_ enabled: Bool) {
        // Login registration must refer to a stable installed app, not dist/.
        guard !enabled || Bundle.main.bundleURL.path.hasPrefix("/Applications/") || Bundle.main.bundleURL.path.hasPrefix(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/").path) else {
            settingsMessage = "Сначала скопируйте Lecturer.app в Applications и запустите именно эту копию."
            return
        }
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            settingsMessage = SMAppService.mainApp.status == .requiresApproval
                ? "Разрешите автозапуск в настройках macOS → Основные → Объекты входа."
                : "Настройка автозапуска сохранена."
        } catch { settingsMessage = error.localizedDescription }
        refreshPreferencesStatus()
    }

    func enableNotifications() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, error in
            DispatchQueue.main.async {
                if let error { self.settingsMessage = error.localizedDescription }
                self.refreshPreferencesStatus()
            }
        }
    }

    func notify(title: String, body: String, path: String) {
        guard UserDefaults.standard.bool(forKey: "notificationsEnabled") else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.userInfo = ["path": path]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)) { error in
            if let error { NSLog("Lecturer notification: %@", error.localizedDescription) }
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        let path = response.notification.request.content.userInfo["path"] as? String
        DispatchQueue.main.async {
            if let path, !path.isEmpty { self.open(path) }
        }
        completionHandler()
    }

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
    @AppStorage("captureBackend") var captureBackend = "native"
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Lecturer").font(.title2).bold()
            Text(model.state).foregroundStyle(.secondary)
            Picker("Источник", selection: $model.source) {
                Text("Системный звук").tag("screen")
                Text("Микрофон").tag("mic")
                Text("Системный звук + микрофон").tag("both")
            }.disabled(model.busy)
            Text(captureBackend == "native" ? "Нативный захват: используйте обычные AirPods или динамики. Разрешите системное аудио при первом запуске." : "Для системного звука выберите выход Lecturer - Screen или Lecturer - AirPods в macOS.")
                .font(.caption).foregroundStyle(.secondary)
            if model.busy {
                Button(model.canStop ? "Остановить · \(model.elapsed / 60):\(String(format: "%02d", model.elapsed % 60))" : "Идёт обработка…") { model.stop() }
                    .disabled(!model.canStop)
            } else {
                Button("Начать запись") { model.start() }.keyboardShortcut("r")
                    .disabled(model.updates.gate.installationRequested)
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
            Button("Настройки…") { model.showSettings() }
            UpdateControls(updates: model.updates)
            Button("Выход") { NSApp.terminate(nil) }
        }.padding(18).frame(width: 340)
    }
}

struct PreferencesPanel: View {
    @ObservedObject var model: Controller
    @AppStorage("microphone") var microphone = ""
    @AppStorage("sessionsRoot") var sessionsRoot = ""
    @AppStorage("whisperModel") var whisperModel = ""
    @AppStorage("language") var language = ""
    @AppStorage("micGain") var micGain = ""
    @AppStorage("systemGain") var systemGain = ""
    @AppStorage("anytypeExport") var anytypeExport = "inherit"
    @AppStorage("notificationsEnabled") var notificationsEnabled = false
    @AppStorage("saveSourceAudio") var saveSourceAudio = false
    @AppStorage("captureBackend") var captureBackend = "native"

    func chooseFolder(_ assign: (String) -> Void) {
        let picker = NSOpenPanel()
        picker.canChooseDirectories = true; picker.canChooseFiles = false
        picker.allowsMultipleSelection = false; picker.canCreateDirectories = true
        if picker.runModal() == .OK, let url = picker.url { assign(url.path) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Настройки записи").font(.title2).bold()
            Text("Изменения сохраняются автоматически и применяются к следующей записи. Пустые поля используют значения из .env.")
                .font(.caption).foregroundStyle(.secondary)
            Group {
                Picker("Захват аудио", selection: $captureBackend) {
                    Text("Нативный CoreAudio (macOS 14.2+)").tag("native")
                    Text("BlackHole (резервный)").tag("blackhole")
                }
                TextField("Микрофон (имя или default)", text: $microphone)
                Text(captureBackend == "native" ? "Для обоих источников выберите физический микрофон. Встроенный микрофон MacBook сохраняет качество звука AirPods." : "Для двух источников используется Aggregate из .env; порядок каналов настраивается там же.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    TextField("Папка сессий", text: $sessionsRoot)
                    Button("Выбрать…") { chooseFolder { sessionsRoot = $0 } }
                }
                HStack {
                    TextField("Папка модели Whisper", text: $whisperModel)
                    Button("Выбрать…") { chooseFolder { whisperModel = $0 } }
                }
                TextField("Язык Whisper (ru, en…)", text: $language)
                HStack {
                    TextField("Усиление микрофона (1.0)", text: $micGain)
                    TextField("Усиление системы (1.0)", text: $systemGain)
                }
                Picker("Экспорт в Anytype", selection: $anytypeExport) {
                    Text("Из .env").tag("inherit")
                    Text("Включён").tag("true")
                    Text("Выключен").tag("false")
                }
                Toggle("Сохранять аудио записи (WAV)", isOn: $saveSourceAudio)
                Text("По умолчанию выключено. Транскрипт и конспект сохраняются всегда; старые WAV остаются на месте.")
                    .font(.caption).foregroundStyle(.secondary)
            }.disabled(model.busy)
            Divider()
            Toggle("Открывать при входе в macOS", isOn: Binding(get: { model.atLogin }, set: { model.setLogin($0) }))
            UpdateControls(updates: model.updates, preferences: true)
            Toggle("Уведомлять о результате", isOn: Binding(get: { notificationsEnabled }, set: {
                notificationsEnabled = $0
                if $0 { model.enableNotifications() }
            }))
            HStack {
                Text("Уведомления: \(model.notificationStatus)").font(.caption)
                Button("Разрешить…") { model.enableNotifications() }
                Button("Тест") { model.notify(title: "Lecturer", body: "Уведомления работают.", path: model.logURL.deletingLastPathComponent().path) }
                    .disabled(!notificationsEnabled)
            }
            if !model.settingsMessage.isEmpty { Text(model.settingsMessage).font(.caption).foregroundStyle(.secondary) }
            HStack {
                Button("Открыть .env") { model.open(model.configURL.path) }
                Button("Импортировать .env…") { model.importConfig() }.disabled(model.busy)
                Button("Обновить статус") { model.refreshPreferencesStatus() }
            }
        }.padding(22).frame(width: 560)
    }
}

MainActor.assumeIsolated {
    if CommandLine.arguments.contains("--runtime-info") {
        let model = Controller()
        let info: [String: Any] = ["standalone": model.isStandalone,
                                 "bundle": Bundle.main.bundleURL.path,
                                 "worker_exists": model.bundledWorker != nil,
                                 "worker": model.isStandalone ? model.expectedWorker.path : model.root + "/.venv/bin/python",
                                 "config": model.configURL.path]
        let data = try! JSONSerialization.data(withJSONObject: info, options: [.sortedKeys])
        print(String(decoding: data, as: UTF8.self))
        exit(0)
    }
    let application = NSApplication.shared
    let controller = Controller()
    application.delegate = controller
    application.run()
}
