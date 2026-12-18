import COpenDMX
import Darwin
import Foundation

/// A single owner performs all I/O on the output queue.
final class SerialPort {
    private let fd: Int32

    init(owning descriptor: Int32) {
        fd = descriptor
    }

    convenience init(path: String, device: USBDevice? = nil) throws {
        let prefix = "/dev/cu."
        guard path.hasPrefix(prefix), path.count > prefix.count,
              !path.dropFirst(prefix.count).contains("/"), !path.utf8.contains(0) else {
            throw DMXError.invalidPort
        }
        let attachment = try device?.attachment()
        let fd = Darwin.open(path, O_RDWR | O_NOCTTY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw DMXError.serial("open", errno) }
        self.init(owning: fd)
        // A hot swap between lookup and open must not configure a replacement.
        guard try device?.attachment() == attachment else { throw DMXError.deviceMismatch }
        var info = stat()
        try check(fstat(fd, &info), "fstat")
        guard info.st_mode & S_IFMT == S_IFCHR else { throw DMXError.invalidPort }
        try check(ioctl(fd, TIOCEXCL), "TIOCEXCL")

        var options = termios()
        try check(tcgetattr(fd, &options), "tcgetattr")
        cfmakeraw(&options)
        options.c_cflag &= ~tcflag_t(CSIZE | PARENB | PARODD | CRTSCTS | CDTR_IFLOW | CDSR_OFLOW | CCAR_OFLOW)
        options.c_cflag |= tcflag_t(CS8 | CSTOPB | CLOCAL | CREAD)
        options.c_iflag &= ~tcflag_t(IXON | IXOFF | IXANY)
        try check(cfsetspeed(&options, speed_t(B19200)), "cfsetspeed")
        try check(tcsetattr(fd, TCSANOW, &options), "8N2")
        // tcsetattr would overwrite the non-standard speed if called afterwards.
        try check(OpenDMXSetSpeed(fd), "IOSSIOSPEED")
        try check(tcflush(fd, TCIOFLUSH), "tcflush")
        var lines = TIOCM_RTS | TIOCM_DTR
        try check(ioctl(fd, TIOCMBIC, &lines), "clear RTS/DTR")
    }

    deinit {
        Darwin.close(fd)
    }

    func send(_ frame: [UInt8]) throws {
        try check(ioctl(fd, TIOCSBRK), "BREAK on")
        wait(microseconds: 200)
        try check(ioctl(fd, TIOCCBRK), "BREAK off")
        wait(microseconds: 20)

        // Bound both partial writes and the drain if the adapter stops responding.
        let deadline = ContinuousClock.now + .milliseconds(250)
        try frame.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                guard ContinuousClock.now < deadline else { throw DMXError.serial("write", ETIMEDOUT) }
                let n = Darwin.write(fd, bytes.baseAddress! + offset, bytes.count - offset)
                if n > 0 {
                    offset += n
                } else if n == 0 || errno == EAGAIN || errno == EINTR {
                    wait(microseconds: 1_000)
                } else {
                    throw DMXError.serial("write", errno)
                }
            }
        }
        var pending: Int32 = 0
        while true {
            try check(ioctl(fd, TIOCOUTQ, &pending), "TIOCOUTQ")
            if pending == 0 { break }
            guard ContinuousClock.now < deadline else { throw DMXError.serial("drain", ETIMEDOUT) }
            wait(microseconds: 1_000)
        }
        // An empty driver queue does not imply an idle UART. Allow 11 bits per slot + USB margin.
        wait(microseconds: frame.count * 44 + 1_000)
    }

    private func check(_ result: Int32, _ operation: String) throws {
        if result < 0 { throw DMXError.serial(operation, errno) }
    }

    private func wait(microseconds: Int) {
        var remaining = timespec(tv_sec: 0, tv_nsec: microseconds * 1_000)
        var request = remaining
        while nanosleep(&request, &remaining) == -1 && errno == EINTR {
            request = remaining
        }
    }
}
