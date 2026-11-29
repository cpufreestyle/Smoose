import Foundation
import IOKit
import IOKit.hid

// 真实型号补读「被干扰 → 恢复」的真机探针（2026-11-29）。
//
// 目的：验证第四十五轮的分类与重试策略在**真实硬件**上成立：
//   ① 别的进程独占 HID++ 接口时，补读会失败 —— 且必须被判成「暂时读不到」而不是「不支持」；
//   ② 接口释放后，同一条补读路径能自己把真实型号读回来（这正是 App 慢速兜底要做的事）。
// 全程只读：不 SetReport、不改任何设备设置；独占只用于人为制造干扰。
//
// 用法：
//   HIDPPNameRetryProbe hog <秒>   —— 独占 0xFF00 接口并保持 N 秒
//   HIDPPNameRetryProbe read        —— 按 HIDPPNameRetry 策略补读，失败就按节奏重试

let mode = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "read"

func receivers(_ manager: IOHIDManager) -> [IOHIDDevice] {
    guard let set = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> else { return [] }
    return set.filter {
        let page = (IOHIDDeviceGetProperty($0, kIOHIDPrimaryUsagePageKey as CFString) as? NSNumber)?.intValue ?? 0
        return page == 0xFF00
    }
}

func openManager() -> IOHIDManager {
    let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    IOHIDManagerSetDeviceMatching(m, [kIOHIDVendorIDKey: 0x046D] as CFDictionary)
    IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone))
    return m
}

if mode == "hog" {
    let seconds = Double(CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : "20") ?? 20
    let m = openManager()
    var hogged: IOHIDDevice?
    for dev in receivers(m) {
        if IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeSeizeDevice)) == kIOReturnSuccess {
            hogged = dev
            let pid = (IOHIDDeviceGetProperty(dev, kIOHIDProductIDKey as CFString) as? NSNumber)?.uint64Value ?? 0
            print("已独占 PID 0x\(String(pid, radix: 16)) 的 0xFF00 接口，保持 \(seconds) 秒")
            break
        }
    }
    if hogged == nil {
        print("没抢到独占（别的进程占着）")
        exit(1)
    }
    Thread.sleep(forTimeInterval: seconds)
    IOHIDDeviceClose(hogged!, IOOptionBits(kIOHIDOptionsTypeNone))
    print("已释放独占")
    exit(0)
}

// ---- read 模式：按策略补读 ----
var retry = HIDPPNameRetry()
var attempt = 0
while attempt < 5 {
    attempt += 1
    let r = HIDPPNameReader.readHardwareNames()
    if !r.names.isEmpty {
        print("第 \(attempt) 次补读拿到名字：\(r.names) —— 重试结束")
        break
    }
    guard let delay = retry.nextDelay() else {
        print("第 \(attempt) 次仍失败，预算用尽，放弃")
        break
    }
    print("第 \(attempt) 次仍失败（retryable=\(r.retryable)，"
          + "unsupported=\(HIDPPNameCache.shared.unsupportedLocations)），按策略等 \(delay) 秒后再试")
    Thread.sleep(forTimeInterval: delay)
}
