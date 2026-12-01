import Foundation

/// A true mid-stream upload throttle. We hand `URLSession` the *input* half of a
/// bound stream pair as the request body, and feed the *output* half from a
/// slice of the encrypted file at a rate the token bucket allows. Because `URLSession` can
/// only send as fast as we produce, this caps actual on-the-wire throughput —
/// not just the per-file average.
///
/// The producer runs on its own thread with a run loop so `Thread.sleep` (the
/// throttle) blocks nothing else. With no limit set it simply streams the
/// slice, which is how multipart parts are sent without loading them.
final class ThrottledBodyStream: NSObject, StreamDelegate {
    /// Hand this to `URLRequest.httpBodyStream`.
    let bodyStream: InputStream

    private let output: OutputStream
    private let fileHandle: FileHandle
    private let limiter: SyncTokenBucket
    private let blockSize = 32 * 1024
    private var pending = Data()
    private var remaining: Int64
    private var finished = false
    /// Guards `cancelled` and `runLoop`. Without it, a cancel that lands while
    /// the thread is starting is missed, and the thread is never reaped.
    private let lock = NSLock()
    private var cancelled = false
    private var runLoop: CFRunLoop?

    init(slice: FileSlice, limiter: SyncTokenBucket) throws {
        var input: InputStream?
        var output: OutputStream?
        Stream.getBoundStreams(withBufferSize: 64 * 1024, inputStream: &input, outputStream: &output)
        guard let input, let output else { throw CocoaError(.fileReadUnknown) }
        self.bodyStream = input
        self.output = output
        self.fileHandle = try FileHandle(forReadingFrom: slice.url)
        try fileHandle.seek(toOffset: UInt64(slice.offset))
        self.remaining = slice.length
        self.limiter = limiter
        super.init()
    }

    /// Begin producing. Call once, before/while the upload task runs.
    func start() {
        let thread = Thread { [self] in
            let cancelledEarly = lock.withLock { () -> Bool in
                runLoop = CFRunLoopGetCurrent()
                return cancelled
            }
            if cancelledEarly { finish(); return }
            output.delegate = self
            output.schedule(in: .current, forMode: .default)
            output.open()
            RunLoop.current.run()
        }
        thread.name = "ca.straybits.snapsiphon.throttle"
        thread.stackSize = 512 * 1024
        thread.start()
    }

    /// Tear down the producer once the upload task has finished. Without this,
    /// a completed upload whose output stream never fires a terminal event
    /// leaves the producer thread parked in its run loop forever — one leaked
    /// thread (plus stream buffers and an open file handle) per throttled
    /// upload. Idempotent; safe to call from any thread.
    func cancel() {
        let runLoop = lock.withLock { () -> CFRunLoop? in
            cancelled = true
            return self.runLoop
        }
        guard let runLoop else { return }   // pre-start: the thread checks the flag
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.defaultMode.rawValue) { [self] in finish() }
        CFRunLoopWakeUp(runLoop)
    }

    func stream(_ aStream: Stream, handle eventCode: Stream.Event) {
        guard aStream === output else { return }
        switch eventCode {
        case .hasSpaceAvailable:
            pump()
        case .errorOccurred, .endEncountered:
            finish()
        default:
            break
        }
    }

    private func pump() {
        while output.hasSpaceAvailable {
            if pending.isEmpty {
                // A failed or short read ends the body early, and the request
                // then fails for not matching its Content-Length. The pool
                // stops read buffers piling up for the life of the thread.
                let chunk = autoreleasepool {
                    (try? fileHandle.read(upToCount: Int(min(remaining, Int64(blockSize))))) ?? Data()
                }
                if chunk.isEmpty {
                    finish()
                    return
                }
                remaining -= Int64(chunk.count)
                // Throttle *before* feeding this block onto the wire.
                limiter.consume(chunk.count)
                pending = chunk
            }
            let written = pending.withUnsafeBytes { raw -> Int in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return -1 }
                return output.write(base, maxLength: pending.count)
            }
            if written <= 0 { return }         // no space / error — wait for next event
            pending.removeFirst(written)
        }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        output.close()
        output.remove(from: .current, forMode: .default)
        try? fileHandle.close()
        CFRunLoopStop(CFRunLoopGetCurrent())
    }
}

/// A pacing scheduler that blocks the calling producer thread to enforce the
/// rate. One is shared by all of a file's parts. The lock matters because a
/// cancelled part's producer can still be winding down as the next one starts.
///
/// Uses a virtual clock: each block of `n` bytes "costs" `n / rate` seconds, and
/// we advance a `nextSendTime` cursor by that cost, sleeping until the cursor is
/// reached before releasing the block. This holds the true average at the cap
/// (unlike a naive allowance bucket, which double-credits time spent asleep and
/// ends up running at roughly twice the limit). After an idle gap the cursor
/// snaps to now, so pauses don't bank up an unbounded burst.
final class SyncTokenBucket {
    private let bytesPerSecond: Double
    private let lock = NSLock()
    private var nextSendTime: Date

    init(bytesPerSecond: Double) {
        self.bytesPerSecond = bytesPerSecond
        self.nextSendTime = Date()
    }

    func consume(_ bytes: Int) {
        guard bytesPerSecond > 0 else { return }
        let wait = lock.withLock { () -> TimeInterval in
            let now = Date()
            if nextSendTime < now { nextSendTime = now }    // don't bank idle time
            let releaseAt = nextSendTime
            nextSendTime = nextSendTime.addingTimeInterval(Double(bytes) / bytesPerSecond)
            return releaseAt.timeIntervalSince(now)
        }
        if wait > 0 { Thread.sleep(forTimeInterval: wait) }
    }
}
