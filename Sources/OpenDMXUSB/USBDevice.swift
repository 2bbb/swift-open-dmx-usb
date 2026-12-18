import Foundation
import IOKit
import IOKit.serial

/// Automatic output requires a serial-numbered FTDI callout, even on the first open.
struct USBDevice {
    let path: String
    let serial: String

    init(path: String) throws {
        let prefix = "/dev/cu.usbserial-"
        guard path.hasPrefix(prefix), path.count > prefix.count,
              !path.contains("\0"), !path.dropFirst(prefix.count).contains("/") else {
            throw DMXError.invalidReconnectPort
        }
        self.path = path
        serial = String(path.dropFirst(prefix.count))
    }

    func matches(vendor: Int?, product: Int?, serial: String?) -> Bool {
        vendor == 0x0403 && product == 0x6001 && serial == self.serial
    }

    /// Return the registry ID of this attachment. Never fall back to another port.
    func attachment() throws -> UInt64 {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault,
            IOServiceMatching(kIOSerialBSDServiceValue), &iterator) == KERN_SUCCESS else {
            throw DMXError.serial("IOServiceGetMatchingServices", EIO)
        }
        defer { IOObjectRelease(iterator) }
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard property(service, kIOCalloutDeviceKey) as? String == path else { continue }
            var id: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(service, &id) == KERN_SUCCESS,
                  matchesUSBParent(of: service) else { throw DMXError.deviceMismatch }
            return id
        }
        throw DMXError.serial("USB device lookup", ENOENT)
    }

    private func property(_ entry: io_registry_entry_t, _ key: String) -> CFTypeRef? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    // Read all attributes from one device, never from its upstream USB hub.
    private func matchesUSBParent(of entry: io_registry_entry_t) -> Bool {
        var parent: io_registry_entry_t = 0
        guard IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) == KERN_SUCCESS else {
            return false
        }
        defer { IOObjectRelease(parent) }
        if IOObjectConformsTo(parent, "IOUSBHostDevice") != 0 {
            return matches(vendor: property(parent, "idVendor") as? Int,
                           product: property(parent, "idProduct") as? Int,
                           serial: property(parent, "USB Serial Number") as? String)
        }
        return matchesUSBParent(of: parent)
    }
}
