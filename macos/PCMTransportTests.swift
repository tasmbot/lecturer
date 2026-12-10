// Deterministic pipe tests: no audio hardware, permissions, or lecture content.
import Foundation
import Darwin

private final class ResultBox {
    var data = Data()
    var failure = ""
    var gap = 0
}

@main
struct PCMTransportTests {
    static func pipePair() -> [Int32] {
        var fds: [Int32] = [0, 0]
        precondition(pipe(&fds) == 0)
        return fds
    }

    private static func reader(fd: Int32, expected: Int, delay: TimeInterval, result: ResultBox) -> DispatchGroup {
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            Thread.sleep(forTimeInterval: delay)
            var bytes = [UInt8](repeating: 0, count: 8192)
            while result.data.count < expected {
                let n = Darwin.read(fd, &bytes, min(bytes.count, expected - result.data.count))
                if n <= 0 { break }
                result.data.append(contentsOf: bytes[..<n])
            }
            group.leave()
        }
        return group
    }

    static func main() {
        signal(SIGPIPE, SIG_IGN)
        do {
            let fds = pipePair(), result = ResultBox()
            let payload = Data((0..<262144).map { UInt8(truncatingIfNeeded: $0) })
            let spool = PCMTransport(fd: fds[1], capacityBytes: 524288, writeLimit: 997,
                                     onFailure: { result.failure = $0 })
            let drain = reader(fd: fds[0], expected: payload.count, delay: 0.35, result: result)
            let start = Date()
            for offset in stride(from: 0, to: payload.count, by: 8000) {
                spool.enqueue(payload.subdata(in: offset..<min(offset + 8000, payload.count)))
            }
            precondition(Date().timeIntervalSince(start) < 0.2, "Producer blocked on slow reader")
            precondition(spool.finish(), "Timed out draining buffered audio")
            precondition(drain.wait(timeout: .now() + 2) == .success)
            precondition(result.data == payload, "Partial/retried writes corrupted PCM")
            precondition(spool.retryCount > 0 && spool.shortWriteCount > 0)
            precondition(spool.droppedBytes == 0 && result.failure.isEmpty)
            close(fds[0]); close(fds[1])
            print("PASS delayed reader + EAGAIN + partial writes: exact PCM preserved")
        }
        do {
            let fds = pipePair(), result = ResultBox()
            let spool = PCMTransport(fd: fds[1], capacityBytes: 64,
                                     onFailure: { result.failure = $0 }, onGap: { result.gap += $0 })
            let drain = reader(fd: fds[0], expected: 256, delay: 0, result: result)
            spool.enqueue(Data(repeating: 127, count: 256))
            precondition(spool.finish())
            precondition(drain.wait(timeout: .now() + 2) == .success)
            precondition(result.data == Data(count: 256))
            precondition(spool.droppedBytes == 256 && result.gap == 256 && result.failure.isEmpty)
            close(fds[0]); close(fds[1])
            print("PASS memory limit: ordered silence instead of recording termination")
        }
        do {
            let fds = pipePair(), result = ResultBox()
            close(fds[0])
            let spool = PCMTransport(fd: fds[1], capacityBytes: 4096,
                                     onFailure: { result.failure = $0 })
            spool.enqueue(Data(count: 1024))
            precondition(spool.finish())
            precondition(result.failure.contains("errno=\(EPIPE)"))
            close(fds[1])
            print("PASS genuine disconnected consumer: explicit EPIPE error")
        }
        do {
            let fds = pipePair(), result = ResultBox()
            let spool = PCMTransport(fd: fds[1], capacityBytes: 524288,
                                     onFailure: { result.failure = $0 })
            spool.enqueue(Data(count: 262144))
            Thread.sleep(forTimeInterval: 0.1)
            let start = Date()
            spool.cancel()
            precondition(Date().timeIntervalSince(start) < 0.5)
            close(fds[0]); close(fds[1])
            print("PASS stop while pipe is full: cancellation remains responsive")
        }
    }
}
