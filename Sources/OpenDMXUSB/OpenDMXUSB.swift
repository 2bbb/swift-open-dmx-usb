import Foundation
import OSLog

public enum DMXError: LocalizedError, Equatable, Sendable {
    case invalidPort, invalidFrameRate, invalidChannelRange, alreadyOpen, notOpen
    case invalidReconnectPort, deviceMismatch
    case serial(String, Int32)

    public var errorDescription: String? {
        switch self {
        case .invalidPort: return "Expected a /dev/cu.* serial port."
        case .invalidReconnectPort: return "Automatic reconnect requires /dev/cu.usbserial-<USB serial number>."
        case .deviceMismatch: return "The selected port does not match the expected FTDI device."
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
        case closed, connecting, transmitting, reconnecting, failed(String)
    }

    private static let zeros = [UInt8](repeating: 0, count: 513)
    private let logger = Logger(subsystem: "OpenDMXUSB", category: "serial")

    // Only the queue touches the port and timer. Never hold the lock across USB I/O.
    private let queue = DispatchQueue(label: "OpenDMXUSB.output", qos: .userInitiated)
    private let notifications = DispatchQueue(label: "OpenDMXUSB.status")
    private var session: Session?

    // Each open owns its own timer. Queued work cannot inherit a later session's port.
    private final class Session {
        let timer: DispatchSourceTimer
        let interval: DispatchTimeInterval
        let autoReconnect: Bool
        let makePort: () throws -> SerialPort
        var port: SerialPort?
        var retryIndex = 0
        var lastTick: ClockSample?

        init(queue: DispatchQueue, fps: Int, autoReconnect: Bool,
             makePort: @escaping () throws -> SerialPort) {
            timer = DispatchSource.makeTimerSource(queue: queue)
            interval = .nanoseconds(1_000_000_000 / fps)
            self.autoReconnect = autoReconnect
            self.makePort = makePort
        }
    }

    struct ClockSample {
        var continuous = ContinuousClock.now
        var awake = SuspendingClock.now

        func slept(since previous: ClockSample) -> Bool {
            let elapsed = previous.continuous.duration(to: continuous)
            return elapsed - previous.awake.duration(to: awake) > .milliseconds(100)
        }
    }

    private let lock = NSLock()
    private var state = Status.closed
    private var handler: (@Sendable (Status) -> Void)?
    private var errorMessage: String?
    private var masked = false
    private var frame = zeros // Index 0 is always the DMX start code.

    private let sampleClocks: () -> ClockSample

    public convenience init() {
        self.init(sampleClocks: { ClockSample() })
    }

    init(sampleClocks: @escaping () -> ClockSample) {
        self.sampleClocks = sampleClocks
    }

    deinit {
        session?.timer.cancel()
    }

    /// All macOS callout ports, including devices unrelated to DMX.
    public static func availablePorts() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: "/dev")
            .filter { $0.hasPrefix("cu.") }.sorted().map { "/dev/" + $0 }
    }

    public var status: Status { lock.withLock { state } }

    /// Most recent connection failure, cleared by a successful frame or explicit close.
    public var lastError: String? { lock.withLock { errorMessage } }

    /// Changes are delivered in order on a separate serial queue. Capture owners weakly.
    public var onStatusChange: (@Sendable (Status) -> Void)? {
        get { lock.withLock { handler } }
        set { lock.withLock { handler = newValue } }
    }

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

    /// By default, wait for the selected serial-numbered FTDI adapter and reconnect after a disconnect.
    /// Pass false for manual connections or other callout naming schemes.
    public func open(port path: String, framesPerSecond: Int = 40, autoReconnect: Bool = true) throws {
        let device = try autoReconnect ? USBDevice(path: path) : nil
        try start(framesPerSecond: framesPerSecond, autoReconnect: autoReconnect) {
            try SerialPort(path: path, device: device)
        }
    }

    func start(framesPerSecond: Int, autoReconnect: Bool,
               makePort: @escaping () throws -> SerialPort) throws {
        guard (1...44).contains(framesPerSecond) else { throw DMXError.invalidFrameRate }
        try queue.sync {
            guard session == nil else { throw DMXError.alreadyOpen }
            let current = Session(queue: queue, fps: framesPerSecond,
                                  autoReconnect: autoReconnect, makePort: makePort)
            session = current
            current.timer.setEventHandler { [weak self, weak current] in
                guard let self, let current, self.session === current else { return }
                self.refresh(current)
            }
            current.timer.activate()
            transition(to: .connecting)
            do {
                current.port = try makePort()
                current.timer.schedule(deadline: .now())
            } catch {
                if !recover(current, from: error) { throw error }
            }
        }
    }

    private func refresh(_ current: Session) {
        do {
            let now = sampleClocks()
            if current.autoReconnect, let last = current.lastTick, now.slept(since: last) {
                current.port = nil
                transition(to: .reconnecting)
                logger.info("Reopening DMX port after system sleep")
            }
            current.lastTick = now
            if current.port == nil { current.port = try current.makePort() }
            guard let port = current.port else { return }
            let next = DispatchTime.now() + current.interval
            let snapshot = lock.withLock { masked ? Self.zeros : frame }
            try port.send(snapshot)
            if status != .transmitting {
                current.retryIndex = 0
                transition(to: .transmitting)
                logger.info("First DMX frame sent")
            }
            current.timer.schedule(deadline: next)
        } catch {
            _ = recover(current, from: error)
        }
    }

    /// Stop retries even if the optional final blackout cannot be sent.
    public func close(blackout: Bool = false) throws {
        try queue.sync {
            defer {
                stop()
                transition(to: .closed)
                logger.info("DMX output closed")
            }
            if blackout {
                guard let port = session?.port else { throw DMXError.notOpen }
                try port.send(Self.zeros)
            }
        }
    }

    private func stop() {
        session?.timer.cancel()
        session?.port = nil
        session = nil
    }

    private func recover(_ current: Session, from error: Error) -> Bool {
        let message = error.localizedDescription
        // An unplugged driver can report different errors during BREAK, write or drain.
        let duringOutput = current.port != nil
        current.port = nil
        guard current.autoReconnect, duringOutput || (error as? DMXError)?.canRetry == true else {
            stop()
            transition(to: .failed(message), error: message)
            logger.error("DMX output stopped: \(message, privacy: .public)")
            return false
        }
        let delays = [500, 1_000, 2_000, 5_000]
        let delay = delays[current.retryIndex]
        // Limit repeated log entries while an adapter is absent for a long time.
        if current.retryIndex < delays.count - 1 || lastError != message {
            logger.notice("DMX retry in \(delay) ms: \(message, privacy: .public)")
        }
        current.retryIndex = min(current.retryIndex + 1, delays.count - 1)
        transition(to: .reconnecting, error: message)
        current.timer.schedule(deadline: .now() + .milliseconds(delay))
        return true
    }

    private func transition(to newState: Status, error: String? = nil) {
        let callback = lock.withLock { () -> (@Sendable (Status) -> Void)? in
            errorMessage = error
            guard state != newState else { return nil }
            state = newState
            return handler
        }
        if let callback { notifications.async { callback(newState) } }
    }
}

private extension DMXError {
    var canRetry: Bool {
        switch self {
        case .deviceMismatch: return true
        case let .serial(_, code):
            return [ENOENT, ENODEV, ENXIO, EIO, EBUSY, EAGAIN, EINTR, ETIMEDOUT,
                    EBADF, EPIPE, ENOTTY].contains(code)
        default: return false
        }
    }
}
