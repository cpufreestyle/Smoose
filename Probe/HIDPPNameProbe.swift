import Foundation
import IOKit
import IOKit.hid

// 真实型号补读的只读探针（2026-11-29）。
//
// 目的：拿到「每个接收器当前到底读到了什么」的真机事实，为第四十五轮
// 「明确不支持 / 暂时读不到」的分类提供依据。
// 全程只读：不 seize、不 SetReport、不改任何设置。

let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
IOHIDManagerSetDeviceMatching(manager, [kIOHIDVendorIDKey: 0x046D] as CFDictionary)
IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
defer { IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone)) }

guard let set = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> else {
    print("拿不到罗技设备列表")
    exit(1)
}

print("── 罗技 0xFF00 控制接口 ──")
for dev in set.sorted(by: { a, b in
    let pa = (IOHIDDeviceGetProperty(a, "LocationID" as CFString) as? NSNumber)?.uint32Value ?? 0
    let pb = (IOHIDDeviceGetProperty(b, "LocationID" as CFString) as? NSNumber)?.uint32Value ?? 0
    return pa < pb
}) {
    let page = (IOHIDDeviceGetProperty(dev, kIOHIDPrimaryUsagePageKey as CFString) as? NSNumber)?.intValue ?? 0
    guard page == 0xFF00 else { continue }
    let pid = (IOHIDDeviceGetProperty(dev, kIOHIDProductIDKey as CFString) as? NSNumber)?.uint64Value ?? 0
    let loc = (IOHIDDeviceGetProperty(dev, "LocationID" as CFString) as? NSNumber)?.uint32Value ?? 0
    let product = (IOHIDDeviceGetProperty(dev, kIOHIDProductKey as CFString) as? String) ?? "?"
    print(String(format: "PID 0x%04x  LocationID 0x%08x  Product=%@", pid, loc, product))
}

let result = HIDPPNameReader.readHardwareNames()
print("── 真实型号补读结果 ──")
print("names     = \(result.names)")
print("retryable = \(result.retryable)")
