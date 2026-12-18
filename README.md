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
.package(url: "https://github.com/2bbb/swift-open-dmx-usb.git", from: "0.3.0")
```

Add the product to your target's `dependencies` array.

```swift
.product(name: "OpenDMXUSB", package: "swift-open-dmx-usb")
```

## Quick start

Call `try OpenDMXUSB.availablePorts()` and identify your adapter by its serial number or by unplugging and reconnecting it. The list includes unrelated devices. Close any other app using the port.

This example assumes an RGB fixture on channels 1–3. Keep the `Lighting` instance alive for the duration of the show. Output starts when the adapter connects, with all unspecified channels initially at zero.

```swift
import OpenDMXUSB

final class Lighting {
    let dmx = OpenDMXUSB()

    func start(port: String) throws {
        try dmx.set([32, 0, 0], startingAt: 1)
        dmx.onStatusChange = { status in print(status) }
        try dmx.open(port: port)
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

The sender uses 250,000 baud, 8N2, a break, a mark after break, start code 0 and 512 data slots. The requested rate is 1–44 fps (default 40). USB latency and host scheduling affect the actual rate.

## Automatic reconnection

Automatic reconnection is enabled by default starting in 0.3.0. Use a verified `/dev/cu.usbserial-<serial>` adapter. Each attempt checks that exact path, FTDI USB IDs `0403:6001`, and the matching USB serial number. Pass `autoReconnect: false` for other naming schemes or to keep the 0.2.0 default. FTDI IDs alone do not identify a DMX interface.

- If the adapter is absent, busy or mismatched, `open` returns while the sender waits. It retries after 0.5, 1, 2 and then 5 seconds, repeating at 5 seconds until successful. An interrupted output follows the same schedule. After detected system sleep the sender reopens the port before the next frame.
- The first frame uses the latest levels, including edits made offline. For a dark restart, set `dmx.blackout = true` before connecting or while waiting. A final blackout on close does not change this setting.
- `close()` cancels pending retries. If a final blackout cannot be sent, `close(blackout: true)` still stops retries and throws. Close before switching ports.
- `dmx.onStatusChange` delivers changes on a separate serial queue. Use the main actor for UI updates. Handle the new `.connecting` and `.reconnecting` cases in exhaustive switches. `.transmitting` means the first host write and drain completed. Check `dmx.lastError` during retries or after `.failed`. A successful frame or explicit close clears it.
- With `autoReconnect: false`, call `open` again after a failure. Inspect the log with `log show --last 5m --predicate 'subsystem == "OpenDMXUSB"'`.

## Verification

Run `swift test` without an adapter. The tests use a pseudo-terminal to check frame contents, continuous output, blackout, disconnect and recovery.

The tests also simulate sleep and verify that closing cancels retries. Physical hotplug and sleep recovery have not been verified.

A hardware test with 0.1.0 confirmed reception with changing values on channels 1–30. Electrical timing and the effective frame rate were not measured.

## Dependencies and license

No third-party packages are required. The library uses the [macOS SDK](https://developer.apple.com/macos/) under Apple's SDK terms, with a small C header for the serial speed setting. Tests use XCTest.

[MIT License](LICENSE) © 2026 2bit
