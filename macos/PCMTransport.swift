// Bounded PCM spool. CoreAudio enqueues quickly; only the writer waits on a pipe.
import Foundation
import Darwin

final class PCMTransport {
    private enum Packet {
        case audio(Data)
        case silence(Int)
    }
    private let condition = NSCondition()
    private let done = DispatchGroup()
    private let fd: Int32
    private let capacity: Int
    private let writeLimit: Int
    private let onFailure: (String) -> Void
    private let onGap: (Int) -> Void
    private var packets: [Packet] = []
    private var head = 0
    private var queuedBytes = 0
    private var cancelled = false
    private var finished = false
    private(set) var retryCount = 0
    private(set) var shortWriteCount = 0
    private(set) var droppedBytes = 0

    init(fd: Int32, capacityBytes: Int, writeLimit: Int = Int.max,
         onFailure: @escaping (String) -> Void, onGap: @escaping (Int) -> Void = { _ in }) {
        self.fd = fd
        self.capacity = capacityBytes
        self.writeLimit = writeLimit
        self.onFailure = onFailure
        self.onGap = onGap
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        done.enter()
        DispatchQueue(label: "lecturer.pcm.writer", qos: .userInitiated).async {
            self.run()
            self.done.leave()
        }
    }

    func enqueue(_ data: Data) {
        condition.lock()
        defer { condition.unlock() }
        guard !cancelled && !finished else { return }
        if queuedBytes + data.count <= capacity {
            packets.append(.audio(data))
            queuedBytes += data.count
        } else {
            // A permanently stalled consumer cannot be buffered forever.
            // Replace only overflow audio with ordered silence, so playback
            // time stays correct and capture need not terminate.
            if packets.count > head, case .silence(let n) = packets[packets.count - 1] {
                packets[packets.count - 1] = .silence(n + data.count)
            } else {
                packets.append(.silence(data.count))
            }
            droppedBytes += data.count
        }
        condition.signal()
    }

    private func next() -> Packet? {
        condition.lock()
        defer { condition.unlock() }
        while head == packets.count && !cancelled && !finished { condition.wait() }
        guard !cancelled, head < packets.count else { return nil }
        let packet = packets[head]
        if case .audio(let data) = packet { queuedBytes -= data.count }
        packets[head] = .silence(0) // Release consumed Data immediately.
        head += 1
        if head >= 128 && head * 2 >= packets.count {
            packets.removeFirst(head)
            head = 0
        }
        return packet
    }

    private func isCancelled() -> Bool {
        condition.lock()
        defer { condition.unlock() }
        return cancelled
    }

    private func send(_ data: Data) -> Bool {
        var offset = 0
        while offset < data.count && !isCancelled() {
            let count = min(data.count - offset, writeLimit)
            let n = data.withUnsafeBytes { raw in
                Darwin.write(fd, raw.baseAddress!.advanced(by: offset), count)
            }
            if n > 0 {
                if n < data.count - offset { shortWriteCount += 1 }
                offset += n
                continue
            }
            let code = errno
            if n < 0 && code == EINTR { continue }
            if n < 0 && (code == EAGAIN || code == EWOULDBLOCK) {
                retryCount += 1
                var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let result = poll(&descriptor, 1, 100)
                if result < 0 && errno != EINTR {
                    onFailure("Audio pipe poll failed: errno=\(errno)")
                    return false
                }
                continue
            }
            onFailure("Audio consumer disconnected: errno=\(code) (\(String(cString: strerror(code))))")
            return false
        }
        return !isCancelled()
    }

    private func run() {
        while let packet = next() {
            switch packet {
            case .audio(let data):
                if !send(data) { return }
            case .silence(let bytes):
                if bytes > 0 { onGap(bytes) }
                var remaining = bytes
                while remaining > 0 {
                    let n = min(remaining, 65536)
                    if !send(Data(count: n)) { return }
                    remaining -= n
                }
            }
        }
    }

    // Used by deterministic transport tests; normal capture cancels on stop
    // because the parent intentionally stops reading when the user stops.
    func finish(timeout: Double = 5) -> Bool {
        condition.lock(); finished = true; condition.broadcast(); condition.unlock()
        return done.wait(timeout: .now() + timeout) == .success
    }

    func cancel() {
        condition.lock()
        cancelled = true
        packets.removeAll(); head = 0; queuedBytes = 0
        condition.broadcast()
        condition.unlock()
        _ = done.wait(timeout: .now() + 2)
    }
}
