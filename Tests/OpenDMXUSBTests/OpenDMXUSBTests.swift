import Darwin
import XCTest
@testable import OpenDMXUSB

final class OpenDMXUSBTests: XCTestCase {
    // Exercise the actual BREAK, write and drain loop without opening any USB device.
    private func start(_ dmx: OpenDMXUSB) throws -> Int32 {
        var master: Int32 = -1
        var slave: Int32 = -1
        var options = termios()
        cfmakeraw(&options)
        guard openpty(&master, &slave, nil, &options, nil) == 0 else {
            throw DMXError.serial("openpty", errno)
        }
        // Match the nonblocking callout descriptor used by SerialPort(path:).
        XCTAssertEqual(fcntl(slave, F_SETFL, O_NONBLOCK), 0)
        try dmx.start(framesPerSecond: 40) { SerialPort(owning: slave) }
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
        while dmx.status == .transmitting && ContinuousClock.now < deadline { usleep(1_000) }
        guard case .failed = dmx.status else { return XCTFail("Missing disconnect error") }
        XCTAssertThrowsError(try dmx.close(blackout: true))
        let next = try start(dmx)
        defer { Darwin.close(next) }
        _ = try readFrame(next)
        try dmx.close()
    }
}
