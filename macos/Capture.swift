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
    var silenceEngine: AVAudioEngine?
    var silencePlayer: AVAudioPlayerNode?
    var listener: AudioObjectPropertyListenerBlock?
    var timeout: DispatchSourceTimer?
    var lastFrameTime = DispatchTime.now().uptimeNanoseconds
    var framesSent: UInt64 = 0
    var duration: Double = 0
    var diagnosticSent = false

    func stop() {
        timeout?.cancel(); timeout = nil
        if let listener {
            var addr = address(kAudioHardwarePropertyDefaultOutputDevice)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, DispatchQueue.main, listener)
        }
        listener = nil
        if let proc { AudioDeviceStop(aggregate, proc); AudioDeviceDestroyIOProcID(aggregate, proc) }
        proc = nil
        if aggregate != 0 { AudioHardwareDestroyAggregateDevice(aggregate); aggregate = 0 }
        if tap != 0 { AudioHardwareDestroyProcessTap(tap); tap = 0 }
        silencePlayer?.stop(); silenceEngine?.stop()
    }

    func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        stop(); exit(1)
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
        // Header is the only text on stdout; all subsequent bytes are PCM.
        let header: [String: Any] = ["sample_rate": Int(rate), "channels": 2]
        var headerData = try JSONSerialization.data(withJSONObject: header)
        headerData.append(10); FileHandle.standardOutput.write(headerData)
        // A slow consumer must never block CoreAudio's callback.
        _ = fcntl(STDOUT_FILENO, F_SETFL, fcntl(STDOUT_FILENO, F_GETFL) | O_NONBLOCK)
        try check(AudioDeviceCreateIOProcIDWithBlock(&proc, aggregate, queue) { [weak self] _, input, _, _, _ in
            guard let self else { return }
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            guard buffers.count == channels.count,
                  zip(buffers, channels).allSatisfy({ Int($0.mNumberChannels) == $1 }),
                  let first = buffers.first, channels[0] > 0 else { return }
            let count = Int(first.mDataByteSize) / (4 * channels[0])
            guard count > 0 else { return }
            let frameCounts = zip(buffers, channels).map { Int($0.mDataByteSize) / (4 * $1) }
            if !self.diagnosticSent && diagnostics {
                FileHandle.standardError.write(Data("stream rates=\(formats.map { $0.mSampleRate }), callback frames=\(frameCounts)\n".utf8))
                self.diagnosticSent = true
            }
            guard frameCounts.allSatisfy({ $0 == count }) else {
                DispatchQueue.main.async { self.fail("CoreAudio callback frame counts differ: \(frameCounts)") }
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
            let written = output.withUnsafeBytes { Darwin.write(STDOUT_FILENO, $0.baseAddress, $0.count) }
            guard written == count * 8 else {
                DispatchQueue.main.async { self.fail("Native audio consumer overflow/disconnected; recording stopped to avoid corrupt audio.") }
                return
            }
            self.lastFrameTime = DispatchTime.now().uptimeNanoseconds
            self.framesSent += UInt64(count)
            if self.duration > 0 && Double(self.framesSent) / rate >= self.duration {
                DispatchQueue.main.async { self.stop(); exit(0) }
            }
        }, "Create capture callback")
        try check(AudioDeviceStart(aggregate, proc), "Start native capture")
        if useSystem {
            // A tap may wait for playback and stall a shared microphone. Feed
            // digital silence so mic-only conversation still reaches the pipe.
            let engine = AVAudioEngine(), player = AVAudioPlayerNode()
            let fmt = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
            let zero = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 1024)!
            zero.frameLength = 1024
            memset(zero.floatChannelData![0], 0, 1024 * 4)
            memset(zero.floatChannelData![1], 0, 1024 * 4)
            engine.attach(player); engine.connect(player, to: engine.mainMixerNode, format: fmt)
            player.scheduleBuffer(zero, at: nil, options: .loops)
            try engine.start(); player.play()
            silenceEngine = engine; silencePlayer = player
        }
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.fail("Выходное устройство изменилось. Запись остановлена; начните новую запись на новом устройстве.")
        }
        var addr = address(kAudioHardwarePropertyDefaultOutputDevice)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, DispatchQueue.main, listener)
        self.listener = listener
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
