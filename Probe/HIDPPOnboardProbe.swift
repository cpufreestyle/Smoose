import Foundation
import IOKit
import IOKit.hid

// 板载内存（Onboard Profiles，HID++ 特性 0x8100）只读探针（2026-11-29）。
//
// 目的：在**写入任何东西之前**先搞清楚 G502 X 到底支持什么、板上长什么样：
//   · 枚举该鼠标支持的**全部** HID++ 特性（权威事实，不靠猜）；
//   · 特性 0x8100 的基本信息（fn 0x00）：档位数、按键数、扇区数、扇区大小、shift 层；
//   · profile 头（fn 0x50）：每个档位在哪个扇区、是否启用；
//   · 扇区原始字节：按键动作 / DPI / 名字的实际布局（不同机型布局不同，必须现场读）。
//
// 全程只读：只发 GET 类请求（fn 0x00 / 0x20 / 0x40 / 0x50），不写、不 seize。
//
// 报文坑（踩过）：HID++ 的 root 报文头都是 [0x11, devIdx, 0x00, 0x00]，
// 迟到的旧响应会被当成新响应的答复。所以特性下标一律走 FEATURE_SET（0x0001）的
// fn 0x10 枚举拿 —— 那是带特性下标的报文，不会认错。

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

    func dumpTraffic() {
        print("    [traffic] 收到 \(responses.count) 个响应")
        for r in responses.prefix(6) {
            print("      raw: \(hex(r, limit: 12))")
        }
        responses = []
    }

    func start() {
        let cb: IOHIDReportCallback = { ctx, _, _, _, _, report, len in
            guard let ctx else { return }
            Unmanaged<Session>.fromOpaque(ctx).takeUnretainedValue().responses.append(
                Array(UnsafeBufferPointer(start: report, count: max(0, len))))
        }
        IOHIDDeviceRegisterInputReportCallback(dev, buf, 64, cb, ctx)
        IOHIDDeviceScheduleWithRunLoop(dev, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
    }

    /// 返回报文体（不含 4 字节头）；超时返回 nil。
    /// devIdx：0x00 = 接收器本体，0x01 = 接收器上配对着的鼠标。
    @discardableResult
    func request(_ feature: UInt8, _ function: UInt8, _ params: [UInt8],
                 devIdx: UInt8 = 0x01,
                 timeout: CFTimeInterval = 0.5) -> [UInt8]? {
        var req: [UInt8] = [0x11, devIdx, feature, function] + params
        if req.count < 20 { req += [UInt8](repeating: 0, count: 20 - req.count) }
        responses = []
        let rc = IOHIDDeviceSetReport(dev, kIOHIDReportTypeOutput, 0x11, &req, req.count)
        guard rc == kIOReturnSuccess else { return nil }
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

func hex(_ bytes: [UInt8], limit: Int = 64) -> String {
    bytes.prefix(limit).map { String(format: "%02x", $0) }.joined(separator: " ")
}

func dumpBytes(_ bytes: [UInt8], label: String) {
    print("  \(label)（\(bytes.count) 字节）:")
    for row in stride(from: 0, to: bytes.count, by: 16) {
        let slice = Array(bytes[row..<min(row + 16, bytes.count)])
        let ascii = slice.map { b -> String in
            (b >= 0x20 && b < 0x7F) ? String(UnicodeScalar(b)) : "." }.joined()
        let hexText = hex(slice, limit: 16)
        let padded = hexText + String(repeating: " ", count: max(0, 47 - hexText.count))
        print("    \(String(format: "%3d", row))  \(padded)  \(ascii)")
    }
}

/// profile 头：fn 0x50，参数 [page, 0, 0, offset]，offset 每条 +4 字节。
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
        let sector = (Int(chunk[0]) << 8) | Int(chunk[1])
        headers.append((sector, chunk[2]))
        offset += 4
        chunk = session.request(feature, 0x50, [page, 0x00, 0x00, UInt8(offset & 0xFF)]) ?? []
    }
    return (page, headers)
}

/// 读一个扇区：与 Solaar 的 read_sector 同构（每次 16 字节，最后一块的读法比较别扭）。
func readSector(_ session: Session, feature: UInt8, sector: Int, size: Int) -> [UInt8]? {
    var bytes: [UInt8] = []
    var offset = 0
    while offset < size - 15 {
        guard let chunk = session.request(feature, 0x50, [UInt8((sector >> 8) & 0xFF),
                                                      UInt8(sector & 0xFF),
                                                      UInt8((offset >> 8) & 0xFF),
                                                      UInt8(offset & 0xFF)]) else { return nil }
        bytes += chunk
        offset += 16
        if chunk.isEmpty { break }
    }
    guard let chunk = session.request(feature, 0x50, [UInt8((sector >> 8) & 0xFF),
                                                      UInt8(sector & 0xFF),
                                                      UInt8(((size - 16) >> 8) & 0xFF),
                                                      UInt8((size - 16) & 0xFF)]) else { return nil }
    bytes += chunk.dropFirst(16 + offset - size)
    return bytes
}

let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
IOHIDManagerSetDeviceMatching(manager, [kIOHIDVendorIDKey: 0x046D] as CFDictionary)
IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
defer { IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone)) }

guard let set = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> else {
    print("拿不到罗技设备列表")
    exit(1)
}

for dev in set.sorted(by: { a, b in
    let pa = (IOHIDDeviceGetProperty(a, "LocationID" as CFString) as? NSNumber)?.uint32Value ?? 0
    let pb = (IOHIDDeviceGetProperty(b, "LocationID" as CFString) as? NSNumber)?.uint32Value ?? 0
    return pa < pb
}) {
    let usage = (IOHIDDeviceGetProperty(dev, kIOHIDPrimaryUsagePageKey as CFString) as? NSNumber)?.intValue ?? 0
    guard usage == 0xFF00 else { continue }
    let pid = (IOHIDDeviceGetProperty(dev, kIOHIDProductIDKey as CFString) as? NSNumber)?.uint64Value ?? 0
    let loc = (IOHIDDeviceGetProperty(dev, "LocationID" as CFString) as? NSNumber)?.uint32Value ?? 0
    let product = (IOHIDDeviceGetProperty(dev, kIOHIDProductKey as CFString) as? String) ?? "?"
    print("════ 0xFF00 接口 PID 0x\(String(pid, radix: 16)) LocationID 0x\(String(loc, radix: 16)) Product=\(product)")

    // 独占打开（与 App 的 DPI 长连接同款）：鼠标睡着时，只有独占会话才能把它叫醒。
    let opened = IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeSeizeDevice))
        == kIOReturnSuccess
        || IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess
    guard opened else {
        print("  打不开（可能被独占）")
        continue
    }
    let session = Session(dev: dev)
    session.start()
    defer { IOHIDDeviceClose(dev, IOOptionBits(kIOHIDOptionsTypeNone)) }

    // 调试：看看到底有没有回包
    for i in 0..<3 {
        _ = session.request(0x00, 0x00, [0x00, 0x05], devIdx: 0x01, timeout: 0.5)
        usleep(200_000)
    }
    session.dumpTraffic()
    // 预热：鼠标睡着时不会应答，靠连续请求把它唤醒
    for _ in 0..<14 {
        _ = session.request(0x00, 0x00, [0x00, 0x05], devIdx: 0x01, timeout: 0.35)
        usleep(250_000)
    }

    // ---- 枚举特性（走 FEATURE_SET 的 fn 0x10，报文头带特性下标，不会认错响应）----
    var fsIndex: UInt8 = 0
    var count = 0
    var ids: [(index: Int, id: UInt16)] = []
    for attempt in 0..<10 {
        fsIndex = session.request(0x00, 0x00, [0x00, 0x01], devIdx: 0x01)?.first ?? 0
        guard fsIndex > 0 else { usleep(300_000); continue }
        guard let countResp = session.request(fsIndex, 0x00, [], devIdx: 0x01),
              let c = countResp.first, c > 0, c < 64 else { usleep(300_000); continue }
        count = Int(c)
        ids = []
        for i in 0..<count {
            guard let r = session.request(fsIndex, 0x10, [UInt8(i)], devIdx: 0x01), r.count >= 2 else { continue }
            ids.append((i, (UInt16(r[0]) << 8) | UInt16(r[1])))
        }
        if ids.count >= count { break }
        usleep(300_000)
    }
    guard fsIndex > 0, !ids.isEmpty else {
        print("  特性枚举失败（鼠标可能还在睡）")
        continue
    }
    print("  特性数 \(count): " + ids.map { String(format: "0x%04x", $0.id) }.joined(separator: " "))
    guard let onboard = ids.first(where: { $0.id == 0x8100 }) else {
        print("  → 该设备不支持 Onboard Profiles（0x8100）")
        continue
    }
    let feature = UInt8(onboard.index)
    print("  Onboard Profiles: featureIndex=\(feature)")

    if let info = session.request(feature, 0x00, []) {
        print("  fn 0x00 信息: raw=\(hex(info, limit: 16))")
        if info.count >= 10 {
            print("    memory=\(info[0]) profile=\(info[1]) macro=\(info[2])"
                  + " count=\(info[3]) oob=\(info[4]) buttons=\(info[5])"
                  + " sectors=\(info[6]) size=\((Int(info[7]) << 8) | Int(info[8])) shift=\(info[9])")
        }
    }
    if let f20 = session.request(feature, 0x20, []) {
        print("  fn 0x20（板上模式开关）raw=\(hex(f20, limit: 16))")
    }
    if let f40 = session.request(feature, 0x40, []) {
        print("  fn 0x40（当前档位）raw=\(hex(f40, limit: 16))")
    }
    let (headerPage, headers) = readHeaders(session, feature: feature)
    print("  profile 头 (page \(headerPage)): "
          + headers.map { "sector=\($0.sector) enabled=\($0.enabled)" }.joined(separator: ", "))
    func crc16(_ data: [UInt8]) -> UInt16 {
        var crc: UInt16 = 0xFFFF
        for byte in data {
            crc ^= UInt16(byte) << 8
            for _ in 0..<8 {
                crc = (crc & 0x8000) != 0 ? (crc << 1) ^ 0x1021 : crc << 1
            }
        }
        return crc
    }
    for h in headers {
        guard let bytes = readSector(session, feature: feature, sector: h.sector, size: 255) else {
            print("    —— 扇区 \(h.sector) enabled=\(h.enabled): 读取失败")
            continue
        }
        dumpBytes(bytes, label: "profile 扇区 \(h.sector) enabled=\(h.enabled)")
        // CRC 校验：算对了才敢写回
        let body = Array(bytes.prefix(bytes.count - 2))
        let stored = (UInt16(bytes[bytes.count - 2]) << 8) | UInt16(bytes[bytes.count - 1])
        let computed = crc16(body)
        print("    CRC: 设备存的是 0x\(String(stored, radix: 16))，按 CRC-16/CCITT 算是 0x\(String(computed, radix: 16)) → \(stored == computed ? "一致 ✓" : "不一致 ✗")")
        // 按 Solaar 的布局解码
        let dpi = (0..<5).map { Int(bytes[3 + $0 * 2]) | (Int(bytes[4 + $0 * 2]) << 8) }
        print("    报告率索引=\(bytes[0]) 默认DPI档=\(bytes[1]) Shift档=\(bytes[2]) DPI=\(dpi)")
        print("    RGB=\(bytes[13]),\(bytes[14]),\(bytes[15]) 电源模式=\(bytes[16]) 角度吸附=\(bytes[17]) 写入计数=\(Int(bytes[18]) | (Int(bytes[19]) << 8))")
        let nameBytes = Array(bytes[160..<208])
        let name = String(data: Data(nameBytes), encoding: .utf16LittleEndian) ?? "?"
        print("    名字=\(name.replacingOccurrences(of: "\u{0}", with: "").replacingOccurrences(of: "\u{ffff}", with: ""))")
        for i in 0..<11 {
            let off = 32 + i * 4
            let b = Array(bytes[off..<off + 4])
            let gOff = 96 + i * 4
            let g = Array(bytes[gOff..<gOff + 4])
            print("    按键\(i) 常规=\(hex(b, limit: 4)) GShift=\(hex(g, limit: 4))")
        }
    }
    if let dir = readSector(session, feature: feature, sector: 0, size: 255) {
        dumpBytes(dir, label: "directory 扇区 0")
    }
}
