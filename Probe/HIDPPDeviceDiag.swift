import Foundation
import IOKit.hid

// 诊断：罗技 HID 设备可见性 / 能否独占打开 / 有没有被别的进程占着。
let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
IOHIDManagerSetDeviceMatching(manager, [kIOHIDVendorIDKey: 0x046D] as CFDictionary)
let rc = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
print("manager open rc=\(rc)")

var found = 0
for _ in 0..<3 {
    CFRunLoopRunInMode(CFRunLoopMode.defaultMode, 0.4, false)
    if let set = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> {
        for dev in set {
            found += 1
            let vid = (IOHIDDeviceGetProperty(dev, kIOHIDVendorIDKey as CFString) as? NSNumber)?.uint64Value ?? 0
            let pid = (IOHIDDeviceGetProperty(dev, kIOHIDProductIDKey as CFString) as? NSNumber)?.uint64Value ?? 0
            let prod = (IOHIDDeviceGetProperty(dev, kIOHIDProductKey as CFString) as? String) ?? "?"
            let plain = IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeNone))
            IOHIDDeviceClose(dev, IOOptionBits(kIOHIDOptionsTypeNone))
            let seize = IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeSeizeDevice))
            if seize == kIOReturnSuccess { IOHIDDeviceClose(dev, IOOptionBits(kIOHIDOptionsTypeSeizeDevice)) }
            print("  pid=0x\(String(pid, radix: 16)) vid=0x\(String(vid, radix: 16)) 「\(prod)」 普通开=\(plain) 独占开=\(seize)")
        }
    }
    if found > 0 { break }
}
print("找到设备数：\(found)")
