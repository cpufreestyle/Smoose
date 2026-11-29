import Foundation
import IOKit
import IOKit.hid

// 板载宏（macro）扇区的只读取证（2026-11-29）。
//
// 目的：搞清楚「中键跑一段自定义按键序列（比如 135790）」在这台 G502 X 上到底怎么存。
// 公开资料只有别的机型的逆向结果（3 字节项：0x43 按下 / 0x44 松开 / 0x40 等待），
// **不能照搬** —— 不同机型的板载配置格式不一样。
//
// 本探针只读：
//   ① 可写空间里 6..15 号扇区（宏区）现在是什么；
//   ② 出厂 ROM（page=1）里的档位有没有「宏动作」按钮；
//      有的话按它记录的 (sector, address) 去读那个宏扇区 —— 那就是本机的权威格式样本。

setvbuf(stdout, nil, _IONBF, 0)

final class Session {
    let dev: IOHIDDevice
    private let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
    private var responses: [[UInt8]] = []
    private var ctx: UnsafeMutableRawPointer?

    init(dev: IOHIDDevice) {
        self.dev = dev
        buf.initialize(repeating: 0, count: 64)
        ctx = Unmanaged.passUnretained(self).toOpaque()
    }
    deinit { buf.deallocate() }

    func start() {
        let cb: IOHIDReportCallback = { ctx, _, _, _, _, report, len in
            guard let ctx else { return }
            Unmanaged<Session>.fromOpaque(ctx).takeUnretainedValue().responses.append(
                Array(UnsafeBufferPointer(start: report, count: max(0, len))))
        }
        IOHIDDeviceRegisterInputReportCallback(dev, buf, 64, cb, ctx)
        IOHIDDeviceScheduleWithRunLoop(dev, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
    }

    @discardableResult
    func request(_ feature: UInt8, _ function: UInt8, _ params: [UInt8],
                 devIdx: UInt8 = 0x01, timeout: CFTimeInterval = 0.5) -> [UInt8]? {
        var req: [UInt8] = [0x11, devIdx, feature, function] + params
        if req.count < 20 { req += [UInt8](repeating: 0, count: 20 - req.count) }
        responses = []
        guard IOHIDDeviceSetReport(dev, kIOHIDReportTypeOutput, 0x11, &req, req.count) == kIOReturnSuccess else { return nil }
        let deadline = CFAbsoluteTimeGetCurrent() + timeout
        repeat {
            CFRunLoopRunInMode(CFRunLoopMode.defaultMode, 0.02, false)
            if let hit = responses.first(where: {
                $0.count >= 5 && $0[0] == 0x11 && $0[1] == devIdx && $0[2] == feature && $0[3] == function
            }) {
                return Array(hit.dropFirst(4))
            }
        } while CFAbsoluteTimeGetCurrent() < deadline
        return nil
    }
}

func hex(_ bytes: [UInt8], limit: Int = 32) -> String {
    bytes.prefix(limit).map { String(format: "%02x", $0) }.joined(separator: " ")
}

func dump(_ bytes: [UInt8], label: String, rows: Int = 12) {
    print("  \(label)（\(bytes.count) 字节）:")
    for row in stride(from: 0, to: min(bytes.count, rows * 16), by: 16) {
        let slice = Array(bytes[row..<min(row + 16, bytes.count)])
        let ascii = slice.map { b -> String in (b >= 0x20 && b < 0x7F) ? String(UnicodeScalar(b)) : "." }.joined()
        let hexText = hex(slice, limit: 16)
        print("    \(String(format: "%3d", row))  \(hexText + String(repeating: " ", count: max(0, 47 - hexText.count)))  \(ascii)")
    }
}

func crc16(_ data: [UInt8]) -> UInt16 {
    var crc: UInt16 = 0xFFFF
    for byte in data {
        crc ^= UInt16(byte) << 8
        for _ in 0..<8 { crc = (crc & 0x8000) != 0 ? (crc << 1) ^ 0x1021 : crc << 1 }
    }
    return crc
}

func readSector(_ session: Session, feature: UInt8, sector: Int, size: Int) -> [UInt8]? {
    var bytes: [UInt8] = []
    var offset = 0
    while offset < size - 15 {
        guard let chunk = session.request(feature, 0x50, [UInt8((sector >> 8) & 0xFF), UInt8(sector & 0xFF),
                                                          UInt8((offset >> 8) & 0xFF), UInt8(offset & 0xFF)]) else { return nil }
        guard !chunk.isEmpty else { return nil }
        bytes += chunk
        offset += 16
    }
    guard let chunk = session.request(feature, 0x50, [UInt8((sector >> 8) & 0xFF), UInt8(sector & 0xFF),
                                                      UInt8(((size - 16) >> 8) & 0xFF), UInt8((size - 16) & 0xFF)]) else { return nil }
    bytes += chunk.dropFirst(16 + offset - size)
    return bytes
}

func readHeaders(_ session: Session, feature: UInt8) -> (page: UInt8, headers: [(sector: Int, enabled: UInt8)]) {
    var page: UInt8 = 0x00
    var offset = 0
    var chunk = session.request(feature, 0x50, [0x00, 0x00, 0x00, 0x00]) ?? []
    if chunk.count >= 4 {
        let head = Array(chunk.prefix(4))
        if head == [0x00, 0x00, 0x00, 0x00] || head == [0xFF, 0xFF, 0xFF, 0xFF] {
            page = 0x01
            chunk = session.request(feature, 0x50, [0x01, 0x00, 0x00, 0x00]) ?? []
        }
    }
    var headers: [(sector: Int, enabled: UInt8)] = []
    var guardCount = 0
    while chunk.count >= 3 && !(chunk[0] == 0xFF && chunk[1] == 0xFF) {
        guardCount += 1
        if guardCount > 32 { break }
        headers.append(((Int(chunk[0]) << 8) | Int(chunk[1]), chunk[2]))
        offset += 4
        chunk = session.request(feature, 0x50, [page, 0x00, 0x00, UInt8(offset & 0xFF)]) ?? []
    }
    return (page, headers)
}

let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
IOHIDManagerSetDeviceMatching(manager, [kIOHIDVendorIDKey: 0x046D] as CFDictionary)
IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
defer { IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone)) }
guard let set = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> else { exit(1) }

for dev in set.sorted(by: { a, b in
    let pa = (IOHIDDeviceGetProperty(a, "LocationID" as CFString) as? NSNumber)?.uint32Value ?? 0
    let pb = (IOHIDDeviceGetProperty(b, "LocationID" as CFString) as? NSNumber)?.uint32Value ?? 0
    return pa < pb
}) {
    let usage = (IOHIDDeviceGetProperty(dev, kIOHIDPrimaryUsagePageKey as CFString) as? NSNumber)?.intValue ?? 0
    guard usage == 0xFF00 else { continue }
    guard IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess else { continue }
    let session = Session(dev: dev)
    session.start()
    defer { IOHIDDeviceClose(dev, IOOptionBits(kIOHIDOptionsTypeNone)) }

    // 唤醒：鼠标睡着时只有连续几次请求才稳（实测需要 3 次以上、间隔 200ms）
    for _ in 0..<6 {
        _ = session.request(0x00, 0x00, [0x00, 0x05], devIdx: 0x01, timeout: 0.5)
        usleep(200_000)
    }

    var fsIndex: UInt8 = 0
    var ids: [(index: Int, id: UInt16)] = []
    for _ in 0..<10 {
        fsIndex = session.request(0x00, 0x00, [0x00, 0x01], devIdx: 0x01)?.first ?? 0
        guard fsIndex > 0,
              let countResp = session.request(fsIndex, 0x00, [], devIdx: 0x01),
              let c = countResp.first, c > 0, c < 64 else { usleep(300_000); continue }
        ids = []
        for i in 0..<Int(c) {
            guard let r = session.request(fsIndex, 0x10, [UInt8(i)], devIdx: 0x01), r.count >= 2 else { continue }
            ids.append((i, (UInt16(r[0]) << 8) | UInt16(r[1])))
        }
        print("  [枚举] fsIndex=\(fsIndex) count=\(c) 取到 \(ids.count) 个: " + ids.map { String(format: "0x%04x", $0.id) }.joined(separator: " "))
        if ids.count >= Int(c) { break }
        usleep(300_000)
    }
    guard let onboard = ids.first(where: { $0.id == 0x8100 }) else {
        print("不支持 0x8100")
        continue
    }
    let feature = UInt8(onboard.index)
    let info = session.request(feature, 0x00, []) ?? []
    print("════ 特性下标 \(feature) · count=\(info.count > 3 ? info[3] : 0) buttons=\(info.count > 5 ? info[5] : 0)"
          + " sectors=\(info.count > 6 ? info[6] : 0) size=\(info.count > 8 ? (Int(info[7]) << 8 | Int(info[8])) : 0)")

    // ① 可写空间里 6..15 号扇区（宏区）
    print("── 可写空间的 6..15 号扇区 ──")
    for s in 6...15 {
        guard let bytes = readSector(session, feature: feature, sector: s, size: 255) else {
            print("  扇区 \(s)：读失败")
            continue
        }
        let allFF = bytes.dropLast(2).allSatisfy { $0 == 0xFF }
        let body = Array(bytes.prefix(bytes.count - 2))
        let stored = (UInt16(bytes[bytes.count - 2]) << 8) | UInt16(bytes[bytes.count - 1])
        print("  扇区 \(s)：\(allFF ? "全 FF（空）" : "有内容") · 前 24 字节 \(hex(bytes, limit: 24))"
              + " · CRC 存 \(String(stored, radix: 16)) / 算 \(String(crc16(body), radix: 16))"
              + (stored == crc16(body) ? " ✓" : " ✗"))
        if !allFF { dump(bytes, label: "扇区 \(s) 全文", rows: 16) }
    }

    // ② 出厂 ROM 里的档位：有没有「宏动作」按钮可作样本
    print("── 出厂 ROM（page 1）──")
    let (page, headers) = readHeaders(session, feature: feature)
    print("  ROM 表头：\(headers.map { "sector=\($0.sector) enabled=\($0.enabled)" })")
    for h in headers {
        guard let bytes = readSector(session, feature: feature, sector: h.sector, size: 255) else { continue }
        var macros: [(slot: Int, sector: Int, address: Int, bytes: [UInt8])] = []
        for i in 0..<11 {
            let off = 32 + i * 4
            guard off + 4 <= bytes.count else { continue }
            let b = Array(bytes[off..<off + 4])
            let behavior = b[0] >> 4
            if behavior == 0x0 || behavior == 0x1 {
                let sector = ((Int(b[0]) & 0x0F) << 8) + Int(b[1])
                let address = (Int(b[2]) << 8) + Int(b[3])
                macros.append((slot: i, sector: sector, address: address, bytes: b))
            }
        }
        print("  ROM 档位扇区 \(h.sector)：宏动作 \(macros.map { "槽\($0.slot)→扇区\($0.sector)址\($0.address) [\($0.bytes.map { String(format: "%02x", $0) }.joined(separator: " "))]" })")
        for m in macros {
            guard let macro = readSector(session, feature: feature, sector: m.sector, size: 255) else { continue }
            dump(macro, label: "宏扇区 \(m.sector)（由 ROM 槽 \(m.slot) 指向，地址 \(m.address)）", rows: 16)
        }
    }
}
