# OpenDMXUSB

[日本語](README_ja.md)

Send 512 channels of DMX from Swift on macOS through an [ENTTEC Open DMX USB (70303)](https://cdn.enttec.com/pdf/assets/70303/70303_OPEN_DMX_USB_DATASHEET.pdf). Set the levels once and the library keeps sending frames in the background. You can update a single channel, change a range together, or black out the entire universe without losing the stored levels.

The serial output design follows the [bbb.opendmxusb Max external](https://github.com/bbb-max-externals/bbb.opendmxusb). OpenDMXUSB runs independently of Max.

## Requirements

- Swift 5.9 or later and macOS 13 or later
- An Open DMX USB exposed as a virtual serial port under `/dev/cu.*`

This package supports output only. DMX USB PRO devices and RDM are unsupported.

## Installation

In Xcode, add `https://github.com/2bbb/swift-open-dmx-usb.git` as a package dependency and select the **OpenDMXUSB** library.

In a Swift package, add this entry to the package's `dependencies` array.

```swift
.package(url: "https://github.com/2bbb/swift-open-dmx-usb.git", from: "0.1.0")
```

Add the product to your target's `dependencies` array.

```swift
.product(name: "OpenDMXUSB", package: "swift-open-dmx-usb")
```

## Quick start

Call `try OpenDMXUSB.availablePorts()` and identify your adapter by its serial number or by unplugging and reconnecting it. The list includes unrelated devices. Close any other app using the port.

This example assumes an RGB fixture on channels 1–3. Keep the `Lighting` instance alive for the duration of the show. Opening the port starts output immediately, with all unspecified channels initially at zero.

```swift
import OpenDMXUSB

final class Lighting {
    let dmx = OpenDMXUSB()

    func start(port: String) throws {
        try dmx.set([32, 0, 0], startingAt: 1)
        try dmx.open(port: port, framesPerSecond: 40)
    }

    func update(green: UInt8) throws {
        try dmx.set(channel: 2, value: green)
    }

    func stop() throws {
        try dmx.close(blackout: true)
    }
}
```

## Output behavior

- Channels are numbered 1–512. Values are `UInt8` (0–255). A range update either fits completely or throws without changing any levels.
- Set `dmx.blackout = true` to keep transmitting zeros. Set it to `false` to restore the latest levels, including changes made during blackout.
- `try dmx.close()` waits for the current frame and closes the port. Pass `blackout: true` to send a final zero frame first. Reopening preserves levels and the blackout setting. Opening and closing are synchronous, so keep them out of real-time callbacks.
- If transmission fails, output stops and `dmx.status` becomes `.failed(let message)`. Reconnect the adapter and call `open` again. Inspect recent errors with `log show --last 5m --predicate 'subsystem == "OpenDMXUSB"'`.

The sender uses 250,000 baud, 8N2, a break, a mark after break, start code 0 and 512 data slots. The requested rate is 1–44 fps (default 40). USB latency and host scheduling affect the actual rate.

## Verification

Run `swift test` without an adapter. The tests use a pseudo-terminal to check frame contents, continuous output, blackout, disconnect and recovery.

A hardware test confirmed reception with changing values on channels 1–30. Electrical timing and the effective frame rate were not measured.

## Dependencies and license

No third-party packages are required. The library uses the [macOS SDK](https://developer.apple.com/macos/) under Apple's SDK terms, with a small C header for the serial speed setting. Tests use XCTest.

[MIT License](LICENSE) © 2026 2bit
