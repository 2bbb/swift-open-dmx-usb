import Foundation
import OSLog

public enum DMXError: LocalizedError, Equatable, Sendable {
    case invalidPort, invalidFrameRate, invalidChannelRange, alreadyOpen, notOpen
    case serial(String, Int32)

    public var errorDescription: String? {
        switch self {
        case .invalidPort: return "Expected a /dev/cu.* serial port."
        case .invalidFrameRate: return "Frame rate must be 1...44 fps."
        case .invalidChannelRange: return "The entire update must fit within channels 1...512."
        case .alreadyOpen: return "Close the current DMX port first."
        case .notOpen: return "No DMX port is open."
        case let .serial(operation, code):
            return "\(operation): \(String(cString: strerror(code))) (errno \(code))"
        }
    }
}

/// Continuous output for one ENTTEC Open DMX USB. Retain this object while transmitting.
public final class OpenDMXUSB: @unchecked Sendable {
    public enum Status: Equatable, Sendable {
        case closed, transmitting, failed(String)
    }

    private static let zeros = [UInt8](repeating: 0, count: 513)
    private let logger = Logger(subsystem: "OpenDMXUSB", category: "serial")

    // Only the queue touches the port and timer. Never hold the lock across USB I/O.
    private let queue = DispatchQueue(label: "OpenDMXUSB.output", qos: .userInitiated)
    private var port: SerialPort?
    private var timer: DispatchSourceTimer?

    private let lock = NSLock()
    private var state = Status.closed
    private var masked = false
    private var frame = zeros // Index 0 is always the DMX start code.

    public init() {}

    deinit {
        timer?.cancel()
    }

    /// All macOS callout ports, including devices unrelated to DMX.
    public static func availablePorts() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: "/dev")
            .filter { $0.hasPrefix("cu.") }.sorted().map { "/dev/" + $0 }
    }

    public var status: Status { lock.withLock { state } }

    /// Mask all channels on subsequent frames without losing stored levels.
    public var blackout: Bool {
        get { lock.withLock { masked } }
        set { lock.withLock { masked = newValue } }
    }

    public func set(channel: Int, value: UInt8) throws {
        try set([value], startingAt: channel)
    }

    /// Update consecutive channels atomically. A range error leaves all levels unchanged.
    public func set(_ values: [UInt8], startingAt channel: Int = 1) throws {
        guard (1...512).contains(channel), values.count <= 513 - channel else {
            throw DMXError.invalidChannelRange
        }
        lock.withLock {
            frame.replaceSubrange(channel..<(channel + values.count), with: values)
        }
    }

    /// Starts refreshing immediately with the stored levels (initially all zero).
    public func open(port path: String, framesPerSecond: Int = 40) throws {
        try start(framesPerSecond: framesPerSecond) { try SerialPort(path: path) }
    }

    func start(framesPerSecond: Int, makePort: () throws -> SerialPort) throws {
        guard (1...44).contains(framesPerSecond) else { throw DMXError.invalidFrameRate }
        try queue.sync {
            guard port == nil else { throw DMXError.alreadyOpen }
            do {
                port = try makePort()
            } catch {
                fail(error)
                throw error
            }
            let source = DispatchSource.makeTimerSource(queue: queue)
            let interval = DispatchTimeInterval.nanoseconds(1_000_000_000 / framesPerSecond)
            source.setEventHandler { [weak self] in self?.refresh(interval: interval) }
            timer = source
            lock.withLock { state = .transmitting }
            source.schedule(deadline: .now())
            source.activate()
            logger.info("DMX output started at up to \(framesPerSecond) fps")
        }
    }

    private func refresh(interval: DispatchTimeInterval) {
        guard let port else { return }
        let next = DispatchTime.now() + interval
        let snapshot = lock.withLock { masked ? Self.zeros : frame }
        do {
            try port.send(snapshot)
            // Schedule from this frame's start. Never queue missed frames.
            timer?.schedule(deadline: next)
        } catch {
            fail(error)
        }
    }

    /// Wait for any frame in flight. Optionally send a final zero frame before releasing the port.
    public func close(blackout: Bool = false) throws {
        try queue.sync {
            guard let port else {
                if blackout { throw DMXError.notOpen }
                return
            }
            do {
                if blackout { try port.send(Self.zeros) }
                stop(.closed)
                logger.info("DMX output closed")
            } catch {
                fail(error)
                throw error
            }
        }
    }

    private func fail(_ error: Error) {
        let message = error.localizedDescription
        stop(.failed(message))
        logger.error("DMX output stopped: \(message, privacy: .public)")
    }

    private func stop(_ status: Status) {
        timer?.cancel()
        timer = nil
        port = nil
        lock.withLock { state = status }
    }
}
