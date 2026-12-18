import Darwin
import XCTest
@testable import OpenDMXUSB

final class OpenDMXUSBTests: XCTestCase {
    // Exercise the actual BREAK, write and drain loop without opening any USB device.
    private func terminal() throws -> (master: Int32, slave: Int32) {
        var master: Int32 = -1
        var slave: Int32 = -1
        var options = termios()
        cfmakeraw(&options)
        guard openpty(&master, &slave, nil, &options, nil) == 0 else {
            throw DMXError.serial("openpty", errno)
        }
        // Match the nonblocking callout descriptor used by SerialPort(path:).
        XCTAssertEqual(fcntl(slave, F_SETFL, O_NONBLOCK), 0)
        return (master, slave)
    }

    private func start(_ dmx: OpenDMXUSB) throws -> Int32 {
        let (master, slave) = try terminal()
        try dmx.start(framesPerSecond: 40, autoReconnect: false) { SerialPort(owning: slave) }
        return master
    }

    private func readFrame(_ master: Int32) throws -> [UInt8] {
        var bytes: [UInt8] = []
        while bytes.count < 513 {
            var pollFD = pollfd(fd: master, events: Int16(POLLIN), revents: 0)
            guard poll(&pollFD, 1, 1_000) > 0 else { throw DMXError.serial("poll", ETIMEDOUT) }
            var chunk = [UInt8](repeating: 0, count: 513 - bytes.count)
            let n = Darwin.read(master, &chunk, chunk.count)
            guard n > 0 else { throw DMXError.serial("read", errno) }
            bytes.append(contentsOf: chunk.prefix(n))
        }
        return bytes
    }

    // The reader may be descheduled while older frames are in flight.
    private func expectFrame(_ expected: [UInt8], from master: Int32) throws {
        let deadline = ContinuousClock.now + .seconds(1)
        repeat {
            if try readFrame(master) == expected { return }
        } while ContinuousClock.now < deadline
        XCTFail("Output did not reflect the updated levels")
    }

    func testContinuousFramesAndBlackout() async throws {
        let dmx = OpenDMXUSB()
        try dmx.set([10, 13, 255])
        try dmx.set(channel: 512, value: 91)
        XCTAssertThrowsError(try dmx.set([1, 2], startingAt: 512))
        XCTAssertThrowsError(try dmx.set(channel: 0, value: 1))

        let master = try start(dmx)
        defer { Darwin.close(master) }
        var expected = [UInt8](repeating: 0, count: 513)
        expected[1...3] = [10, 13, 255]
        expected[512] = 91
        XCTAssertEqual(try readFrame(master), expected)
        XCTAssertEqual(try readFrame(master), expected)
        dmx.blackout = true
        try expectFrame([UInt8](repeating: 0, count: 513), from: master)
        try dmx.set(channel: 1, value: 42)
        dmx.blackout = false
        expected[1] = 42
        try expectFrame(expected, from: master)
        // A PTY can only drain its final write while the master keeps reading.
        let stopping = Task.detached { try dmx.close(blackout: true) }
        try expectFrame([UInt8](repeating: 0, count: 513), from: master)
        try await stopping.value
        XCTAssertEqual(dmx.status, .closed)
    }

    func testDisconnectStopsOutputAndAllowsReopen() throws {
        let dmx = OpenDMXUSB()
        let master = try start(dmx)
        _ = try readFrame(master)
        Darwin.close(master)
        let deadline = ContinuousClock.now + .seconds(1)
        while ContinuousClock.now < deadline {
            if case .failed = dmx.status { break }
            usleep(1_000)
        }
        guard case .failed = dmx.status else { return XCTFail("Missing disconnect error") }
        XCTAssertThrowsError(try dmx.close(blackout: true))
        XCTAssertEqual(dmx.status, .closed)
        let next = try start(dmx)
        defer { Darwin.close(next) }
        _ = try readFrame(next)
        try dmx.close()
    }

    func testStartupRetryAndHotplugUseLatestLevels() throws {
        let dmx = OpenDMXUSB()
        let first = try terminal()
        let second = try terminal()
        defer { Darwin.close(second.master) }
        let connected = DispatchSemaphore(value: 0)
        let retrying = DispatchSemaphore(value: 0)
        dmx.onStatusChange = { state in
            if state == .transmitting { connected.signal() }
            if state == .reconnecting { retrying.signal() }
        }
        var attempts = 0
        try dmx.start(framesPerSecond: 40, autoReconnect: true) {
            attempts += 1
            switch attempts {
            case 1: throw DMXError.serial("open", ENOENT)
            case 2: return SerialPort(owning: first.slave)
            case 3: return SerialPort(owning: second.slave)
            default: throw DMXError.invalidPort
            }
        }
        XCTAssertEqual(retrying.wait(timeout: .now() + 1), .success)
        XCTAssertNotNil(dmx.lastError)
        try dmx.set([12, 23])
        XCTAssertEqual(try readFrame(first.master)[1...2], [12, 23])
        XCTAssertEqual(connected.wait(timeout: .now() + 1), .success)
        XCTAssertNil(dmx.lastError)
        Darwin.close(first.master)
        XCTAssertEqual(retrying.wait(timeout: .now() + 1), .success)
        try dmx.set(channel: 1, value: 51)
        dmx.blackout = true
        XCTAssertEqual(try readFrame(second.master), [UInt8](repeating: 0, count: 513))
        XCTAssertEqual(connected.wait(timeout: .now() + 1), .success)
        dmx.blackout = false
        var expected = [UInt8](repeating: 0, count: 513)
        expected[1...2] = [51, 23]
        try expectFrame(expected, from: second.master)
        try dmx.close()
    }

    func testWakeReopensBeforeNextFrame() throws {
        let first = try terminal()
        let second = try terminal()
        defer {
            Darwin.close(first.master)
            Darwin.close(second.master)
        }
        var tick = 0
        let dmx = OpenDMXUSB(sampleClocks: {
            var sample = OpenDMXUSB.ClockSample()
            if tick > 0 { sample.continuous += .seconds(30) }
            tick += 1
            return sample
        })
        var ports = [first.slave, second.slave].makeIterator()
        try dmx.start(framesPerSecond: 40, autoReconnect: true) {
            guard let fd = ports.next() else { throw DMXError.invalidPort }
            return SerialPort(owning: fd)
        }
        _ = try readFrame(first.master)
        _ = try readFrame(second.master)
        try dmx.close()
    }

    func testCloseCancelsPendingRetryEvenWhenFinalBlackoutFails() throws {
        let dmx = OpenDMXUSB()
        let retried = DispatchSemaphore(value: 0)
        var first = true
        try dmx.start(framesPerSecond: 40, autoReconnect: true) {
            if !first { retried.signal() }
            first = false
            throw DMXError.serial("open", EBUSY)
        }
        XCTAssertEqual(dmx.status, .reconnecting)
        XCTAssertThrowsError(try dmx.open(port: "/dev/cu.usbserial-OTHER")) {
            XCTAssertEqual($0 as? DMXError, .alreadyOpen)
        }
        XCTAssertThrowsError(try dmx.close(blackout: true))
        XCTAssertEqual(dmx.status, .closed)
        XCTAssertNil(dmx.lastError)
        XCTAssertEqual(retried.wait(timeout: .now() + 0.65), .timedOut)
        XCTAssertEqual(dmx.status, .closed)
    }

    func testAutomaticPortSelectionRequiresMatchingFTDIIdentity() throws {
        let dmx = OpenDMXUSB()
        XCTAssertThrowsError(try dmx.open(port: "/dev/cu.bluetooth"))
        let path = "/dev/cu.usbserial-" + UUID().uuidString
        let device = try USBDevice(path: path)
        XCTAssertTrue(device.matches(vendor: 0x0403, product: 0x6001, serial: device.serial))
        XCTAssertFalse(device.matches(vendor: 0x0403, product: 0x6001, serial: "OTHER"))
        XCTAssertFalse(device.matches(vendor: 0x0403, product: 0x6010, serial: device.serial))
        try dmx.open(port: path)
        XCTAssertEqual(dmx.status, .reconnecting)
        try dmx.close()
        XCTAssertEqual(dmx.status, .closed)

        XCTAssertThrowsError(try dmx.open(port: path, autoReconnect: false)) {
            XCTAssertEqual($0 as? DMXError, .serial("open", ENOENT))
        }
        guard case .failed = dmx.status else { return XCTFail("Manual mode must not retry") }
    }
}
