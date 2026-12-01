import Foundation
import IOKit
import IOUSBHost

/// A microscope opened for control requests on its default pipe. macOS's UVC
/// driver owns interface 0 but does not block class requests here, so video
/// keeps running. Only used on `MicroscopeController`'s queue.
nonisolated final class USBDevice {
    private let device: IOUSBHostDevice
    private static let timeout: TimeInterval = 1

    /// Every attached a547:000b device, read from the IORegistry without opening it.
    static func list() -> [MicroscopeInfo] {
        services().compactMap { service in
            defer { IOObjectRelease(service) }
            return info(service)
        }
        .sorted { $0.locationID < $1.locationID }
    }

    /// Open the device at `camera.locationID`, verifying that it is still the
    /// same camera and firmware.
    init(_ camera: MicroscopeInfo) throws {
        var found: io_service_t = 0
        for service in Self.services() {
            if found == 0, Self.info(service) == camera {
                found = service
            } else {
                IOObjectRelease(service)
            }
        }
        guard found != 0 else {
            throw DeviceError("The microscope was disconnected or re-enumerated")
        }
        defer { IOObjectRelease(found) }
        guard camera.knownControlProfile else {
            throw DeviceError("Control mappings are established only for firmware 0419; found \(camera.firmwareString)")
        }
        do {
            device = try IOUSBHostDevice(__ioService: found, options: [], queue: nil, interestHandler: nil)
        } catch {
            throw DeviceError("Could not open the microscope's USB device: \(error.localizedDescription)")
        }
    }

    deinit { device.destroy() }

    /// Class request to interface 0; returns the bytes read (IN) or written (OUT).
    @discardableResult
    func request(type: UInt8, request: UInt8, value: UInt16, index: UInt16, data: inout [UInt8]) throws -> Int {
        var setup = IOUSBDeviceRequest()
        setup.bmRequestType = type
        setup.bRequest = request
        setup.wValue = value
        setup.wIndex = index
        setup.wLength = UInt16(data.count)
        let buffer = NSMutableData(bytes: data, length: data.count)
        var transferred = 0
        try device.__send(setup, data: buffer, bytesTransferred: &transferred, completionTimeout: Self.timeout)
        data = [UInt8](Data(referencing: buffer))
        return transferred
    }

    // MARK: IORegistry

    private static func services() -> [io_service_t] {
        guard let matching = IOServiceMatching("IOUSBHostDevice") as NSMutableDictionary? else { return [] }
        matching["idVendor"] = DeviceProfile.vendorID
        matching["idProduct"] = DeviceProfile.productID
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var services: [io_service_t] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            services.append(service)
        }
        return services
    }

    private static func info(_ service: io_service_t) -> MicroscopeInfo? {
        func property(_ key: String) -> Any? {
            IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        }
        guard let location = (property("locationID") as? NSNumber)?.uint32Value,
              let bcd = (property("bcdDevice") as? NSNumber)?.intValue
        else { return nil }
        return MicroscopeInfo(
            locationID: location,
            firmware: bcd,
            product: property("USB Product Name") as? String ?? property("kUSBProductString") as? String,
            serial: property("USB Serial Number") as? String ?? property("kUSBSerialNumberString") as? String
        )
    }
}
