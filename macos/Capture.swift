// CoreAudio process tap -> private aggregate -> interleaved system/mic Float32.
// Aggregate/tap setup follows Koe's Recorder.swift (MIT), © 2026 Eduard Tsarionov.
// See THIRD_PARTY_NOTICES.md. No virtual driver or playback routing changes.
import Foundation
import AVFoundation
import CoreAudio
import Darwin

struct CaptureError: Error { let message: String }
func check(_ status: OSStatus, _ message: String) throws {
    if status != noErr { throw CaptureError(message: "\(message) (CoreAudio \(status))") }
}
func address(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}
func ids(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) throws -> [AudioObjectID] {
    var addr = address(selector, scope), size: UInt32 = 0
    try check(AudioObjectGetPropertyDataSize(object, &addr, 0, nil, &size), "Read device list")
    var result = [AudioObjectID](repeating: 0, count: Int(size) / 4)
    try check(AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &result), "Read devices")
    return result
}
func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) throws -> String {
    var addr = address(selector)
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    try check(AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value), "Read device name")
    guard let value else { throw CaptureError(message: "Empty device name") }
    return value.takeRetainedValue() as String
}
func defaultDevice(_ selector: AudioObjectPropertySelector) throws -> AudioObjectID {
    var addr = address(selector), id = AudioObjectID(0), size: UInt32 = 4
    try check(AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id), "Read default device")
    return id
}
func format(_ stream: AudioObjectID) throws -> AudioStreamBasicDescription {
    var addr = address(kAudioStreamPropertyVirtualFormat), asbd = AudioStreamBasicDescription()
    var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
    try check(AudioObjectGetPropertyData(stream, &addr, 0, nil, &size, &asbd), "Read stream format")
    return asbd
}
func microphone(_ name: String) throws -> AudioObjectID {
    if name == "default" { return try defaultDevice(kAudioHardwarePropertyDefaultInputDevice) }
    let devices = try ids(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices)
    let inputs = try devices.filter { !(try ids($0, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput)).isEmpty }
    let names = try inputs.map { ($0, try string($0, kAudioObjectPropertyName)) }
    if let match = names.first(where: { $0.1.caseInsensitiveCompare(name) == .orderedSame }) { return match.0 }
    let words = name.lowercased().split(separator: " ").filter { !["microphone", "микрофон", "mic"].contains($0) }
    let matches = names.filter { pair in !words.isEmpty && words.allSatisfy { pair.1.lowercased().contains($0) } }
    guard matches.count == 1 else { throw CaptureError(message: "Микрофон '\(name)' не найден или имя неоднозначно. Выберите микрофон в настройках.") }
    return matches[0].0
}

@available(macOS 14.2, *)
final class Capture {
    var tap = AudioObjectID(0), aggregate = AudioObjectID(0)
    var proc: AudioDeviceIOProcID?
    let queue = DispatchQueue(label: "lecturer.capture", qos: .userInteractive)
    var silenceProcess: Process?
    var listeners: [(AudioObjectPropertySelector, AudioObjectPropertyListenerBlock)] = []
    var timeout: DispatchSourceTimer?
    var routeTimer: DispatchSourceTimer?
    var lastFrameTime = DispatchTime.now().uptimeNanoseconds
    var framesSent: UInt64 = 0
    var duration: Double = 0
    var diagnosticSent = false
    var primed = false
    var transport: PCMTransport?

    func stop() {
        timeout?.cancel(); timeout = nil
        routeTimer?.cancel(); routeTimer = nil
        for (selector, listener) in listeners {
            var addr = address(selector)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, DispatchQueue.main, listener)
        }
        listeners.removeAll()
        if let proc { AudioDeviceStop(aggregate, proc); AudioDeviceDestroyIOProcID(aggregate, proc) }
        proc = nil
        transport?.cancel(); transport = nil
        if aggregate != 0 { AudioHardwareDestroyAggregateDevice(aggregate); aggregate = 0 }
        if tap != 0 { AudioHardwareDestroyProcessTap(tap); tap = 0 }
        if let silenceProcess, silenceProcess.isRunning { silenceProcess.terminate() }
        silenceProcess = nil
    }

    func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        stop(); exit(1)
    }

    func reconnect(_ message: String) -> Never {
        // The parent supervisor recreates the tap after macOS settles, and
        // resamples the new stream back to the session's original sample rate.
        FileHandle.standardError.write(Data(("LECTURER_RECONNECT " + message + "\n").utf8))
        stop(); exit(75)
    }

    func watchRoutes(_ selectors: [AudioObjectPropertySelector]) throws {
        var baselines: [(AudioObjectPropertySelector, AudioObjectID)] = []
        for selector in selectors {
            let original = try defaultDevice(selector)
            baselines.append((selector, original))
            let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                if (try? defaultDevice(selector)) != original {
                    self?.reconnect("Audio device changed")
                }
            }
            var addr = address(selector)
            if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, DispatchQueue.main, listener) == noErr {
                listeners.append((selector, listener))
            }
        }
        // Also cover route changes coalesced/lost during CoreAudio startup.
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 0.25, repeating: 0.25)
        timer.setEventHandler { [weak self] in
            for (selector, original) in baselines {
                if let current = try? defaultDevice(selector), current != original {
                    self?.reconnect("Audio route changed (poll)")
                }
            }
        }
        timer.resume(); routeTimer = timer
    }

    func start(mode: String, micName: String) throws {
        let useMic = mode != "screen", useSystem = mode != "mic"
        if useMic {
            if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                let done = DispatchSemaphore(value: 0)
                AVCaptureDevice.requestAccess(for: .audio) { _ in done.signal() }
                done.wait()
            }
            guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
                throw CaptureError(message: "Разрешите микрофон для Lecturer в настройках конфиденциальности macOS.")
            }
        }
        var devices: [[String: Any]] = []
        var micStreamCount = 0
        var micUID: String?
        if useMic {
            let mic = try microphone(micName)
            // User-made aggregates are deliberately rejected in native mode.
            // Each session needs a plain physical microphone on one clock.
            var addr = address(kAudioDevicePropertyTransportType), transport: UInt32 = 0, size: UInt32 = 4
            try check(AudioObjectGetPropertyData(mic, &addr, 0, nil, &size, &transport), "Read microphone type")
            guard transport != kAudioDeviceTransportTypeAggregate else { throw CaptureError(message: "В нативном режиме выберите физический микрофон, а не Aggregate.") }
            micUID = try string(mic, kAudioDevicePropertyDeviceUID)
            micStreamCount = try ids(mic, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput).count
            devices = [[kAudioSubDeviceUIDKey: micUID!, kAudioSubDeviceDriftCompensationKey: false]]
        }
        var taps: [[String: Any]] = []
        if useSystem {
            let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
            desc.name = "Lecturer"; desc.isPrivate = true; desc.muteBehavior = .unmuted
            try check(AudioHardwareCreateProcessTap(desc, &tap), "Разрешите захват системного аудио для Lecturer в macOS")
            taps = [[kAudioSubTapUIDKey: desc.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]]
        }
        var desc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Lecturer private capture",
            kAudioAggregateDeviceUIDKey: "com.lecturer.capture." + UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: devices,
            kAudioAggregateDeviceTapListKey: taps,
        ]
        if let micUID { desc[kAudioAggregateDeviceMainSubDeviceKey] = micUID }
        try check(AudioHardwareCreateAggregateDevice(desc as CFDictionary, &aggregate), "Create private capture device")
        let streams = try ids(aggregate, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput)
        let formats = try streams.map { try format($0) }
        // A process tap may report the headphones' 48 kHz while the master
        // microphone reports 44.1 kHz. HAL still delivers synchronized IOProc
        // buffers on the aggregate clock. Validate actual buffer frame counts
        // below instead of rejecting valid device-description sample rates.
        let layout = formats.map { "\($0.mChannelsPerFrame)ch \($0.mSampleRate)Hz \($0.mBitsPerChannel)bit flags=\($0.mFormatFlags) format=\($0.mFormatID)" }.joined(separator: "; ")
        if ProcessInfo.processInfo.environment["LECTURER_CAPTURE_INSPECT"] == "1" {
            FileHandle.standardOutput.write(Data("micStreams=\(micStreamCount), total=\(formats.count): \(layout)\n".utf8))
            stop(); exit(0)
        }
        guard !formats.isEmpty, formats.count == micStreamCount + (useSystem ? 1 : 0),
              formats.allSatisfy({ $0.mFormatID == kAudioFormatLinearPCM && $0.mFormatFlags & kAudioFormatFlagIsFloat != 0 && $0.mBitsPerChannel == 32 && $0.mSampleRate.isFinite && $0.mSampleRate > 0 && $0.mChannelsPerFrame > 0 }) else {
            throw CaptureError(message: "Unexpected CoreAudio stream layout: expected \(micStreamCount + (useSystem ? 1 : 0)) streams; \(layout)")
        }
        let channels = formats.map { Int($0.mChannelsPerFrame) }, rate = formats[0].mSampleRate
        let diagnostics = ProcessInfo.processInfo.environment["LECTURER_CAPTURE_DIAGNOSTICS"] == "1"
        if useSystem {
            // Prime the global tap with a short, silent system-player process.
            // An in-process AVAudioEngine can reassert its cached output route
            // while an aggregate tap is being rebuilt (notably with AirPods).
            let resource = URL(fileURLWithPath: CommandLine.arguments[0])
                .deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Resources/Silence.wav").path
            let path = ProcessInfo.processInfo.environment["LECTURER_SILENCE_FILE"] ?? resource
            guard FileManager.default.fileExists(atPath: path) else {
                throw CaptureError(message: "Silence primer resource missing; rebuild Lecturer.app")
            }
            let player = Process()
            player.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
            player.arguments = [path]
            player.standardOutput = FileHandle.nullDevice
            player.standardError = FileHandle.nullDevice
            try player.run()
            silenceProcess = player
        }
        // Header is the only text on stdout; all subsequent bytes are PCM.
        let header: [String: Any] = ["sample_rate": Int(rate), "channels": 2]
        var headerData = try JSONSerialization.data(withJSONObject: header)
        headerData.append(10); FileHandle.standardOutput.write(headerData)
        // A full OS pipe is normal backpressure, not a corrupt/disconnected
        // recording. A dedicated writer retries it outside the audio callback.
        transport = PCMTransport(fd: STDOUT_FILENO,
            capacityBytes: min(Int(rate) * 8 * 60, 64 * 1024 * 1024),
            onFailure: { [weak self] message in DispatchQueue.main.async { self?.fail(message) } },
            onGap: { bytes in
                let seconds = Double(bytes) / (rate * 8)
                FileHandle.standardError.write(Data("PCM backlog exceeded memory limit: \(seconds)s replaced with silence; recording continues.\n".utf8))
            })
        try check(AudioDeviceCreateIOProcIDWithBlock(&proc, aggregate, queue) { [weak self] _, input, _, _, _ in
            guard let self else { return }
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            guard buffers.count == channels.count,
                  zip(buffers, channels).allSatisfy({ Int($0.mNumberChannels) == $1 }),
                  let first = buffers.first, channels[0] > 0 else { return }
            let count = Int(first.mDataByteSize) / (4 * channels[0])
            guard count > 0 else { return }
            if !self.primed {
                self.primed = true
                // Stop the primer once the tap is delivering frames.
                DispatchQueue.main.async {
                    if let player = self.silenceProcess, player.isRunning { player.terminate() }
                    self.silenceProcess = nil
                }
            }
            let frameCounts = zip(buffers, channels).map { Int($0.mDataByteSize) / (4 * $1) }
            if !self.diagnosticSent && diagnostics {
                FileHandle.standardError.write(Data("stream rates=\(formats.map { $0.mSampleRate }), callback frames=\(frameCounts)\n".utf8))
                self.diagnosticSent = true
            }
            guard frameCounts.allSatisfy({ $0 == count }) else {
                DispatchQueue.main.async { self.reconnect("CoreAudio layout changed: \(frameCounts)") }
                return
            }
            var output = [Float](repeating: 0, count: count * 2)
            for (stream, buffer) in buffers.enumerated() {
                let n = channels[stream]
                guard n > 0, Int(buffer.mDataByteSize) >= count * n * 4,
                      let src = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
                let isMic = stream < micStreamCount
                for frame in 0..<count {
                    var sample: Float = 0
                    for channel in 0..<n { sample += src[frame * n + channel] / Float(n) }
                    output[frame * 2 + (isMic ? 1 : 0)] += sample / (isMic ? Float(micStreamCount) : 1)
                }
            }
            self.transport?.enqueue(output.withUnsafeBytes { Data($0) })
            self.lastFrameTime = DispatchTime.now().uptimeNanoseconds
            self.framesSent += UInt64(count)
            if self.duration > 0 && Double(self.framesSent) / rate >= self.duration {
                DispatchQueue.main.async { self.stop(); exit(0) }
            }
        }, "Create capture callback")
        // Install route monitoring before sending the first PCM frames. A user
        // can change devices again as soon as the UI reports resumed capture.
        var watched: [AudioObjectPropertySelector] = useSystem ? [kAudioHardwarePropertyDefaultOutputDevice] : []
        if useMic && micName == "default" { watched.append(kAudioHardwarePropertyDefaultInputDevice) }
        try watchRoutes(watched)
        try check(AudioDeviceStart(aggregate, proc), "Start native capture")
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 10, repeating: 3)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.queue.async {
                if DispatchTime.now().uptimeNanoseconds - self.lastFrameTime > 5_000_000_000 {
                    DispatchQueue.main.async { self.fail("Нет данных CoreAudio. Проверьте микрофон и разрешение «Запись экрана и системного аудио» для Lecturer.") }
                }
            }
        }
        timer.resume(); timeout = timer
    }
}

@main
struct CaptureMain {
static func main() {
if #available(macOS 14.2, *) {
    let args = CommandLine.arguments
    let capture = Capture()
    signal(SIGPIPE, SIG_IGN); signal(SIGTERM, SIG_IGN); signal(SIGINT, SIG_IGN)
    let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    term.setEventHandler { capture.stop(); exit(0) }; term.resume()
    interrupt.setEventHandler { capture.stop(); exit(0) }; interrupt.resume()
    // Parent death must also tear down the private aggregate and process tap.
    let parent = DispatchSource.makeProcessSource(identifier: getppid(), eventMask: .exit, queue: .main)
    parent.setEventHandler { capture.stop(); exit(0) }; parent.resume()
    do {
        capture.duration = Double(ProcessInfo.processInfo.environment["LECTURER_CAPTURE_TEST_SECONDS"] ?? "0") ?? 0
        try capture.start(mode: args.count > 1 ? args[1] : "both", micName: args.count > 2 ? args[2] : "default")
        RunLoop.main.run()
    } catch {
        capture.fail((error as? CaptureError)?.message ?? error.localizedDescription)
    }
} else {
    FileHandle.standardError.write(Data("Native capture requires macOS 14.2+\n".utf8)); exit(1)
}
}
}
