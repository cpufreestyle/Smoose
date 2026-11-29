import Foundation

// HID++ 2.0 / 0x2201 (Adjustable DPI) 协议层（平台无关）
//
// 2026-11-12 从 LogitechHIDPP.swift 抽出：整段只依赖 Foundation，
// 不碰 IOKit / AppKit / RunLoop，任何平台接上自己的 HID 传输层即可复用。
// 这里只有「报文编解码 + 档位计算 + 写入结果判定」；设备枚举、SetReport、
// 接收器轮询与 DPI 自动同步策略仍留在 LogitechHIDPP.swift（macOS / IOKit 专属）。
//
// MARK: - HID++ 2.0 / 0x2201 (Adjustable DPI) 协议常量与纯函数
//
// 2026-11-06 真机探针结论（见 HANDOFF §4.9）：
//  - address 字节 = (function << 4) | swId(0x8)，所以 fn0..3 是 0x08/0x18/0x28/0x38。
//    旧实现写 0x03，且把 feature ID 的高字节 0x22 当成 feature index —— 设备从未接受过。
//  - feature index 必须由 root feature 的 getFeature(0x2201) 查询得到，本机 pid=0xc547 是 7，
//    另一个接收器 pid=0xc548 返回 0（明确不支持），不能对所有 0xFF00 设备无差别下发。
//  - DPI 列表是 16-bit big-endian 序列：具体档位 / 0xE000+step 步长编码 / 0x0000 结束。
//    本机回报 `00 00 64 e0 32 64 00` → 档位 [100, 25600]、步长 50，当前 5400、默认 1600。
//  报文格式对齐 libratbag `src/hidpp20.c` 的 ADJUSTABLE_DPI 实现。

public enum HIDPPDPICommand {
    public static let featureID: UInt16 = 0x2201
    public static let swID: UInt8 = 0x08
    public static let getSensorCount: UInt8 = 0x08
    public static let getSensorDPIList: UInt8 = 0x18
    public static let getSensorDPI: UInt8 = 0x28
    public static let setSensorDPI: UInt8 = 0x38
    public static let getFeature: UInt8 = 0x08   // root feature (index 0), fn0
}

// MARK: - HID++ 2.0 / 0x0005 (Device Name) 纯函数
//
// 罗技 unifying/Lightspeed 接收器在 IORegistry 里的 `Product` 恒为 "USB Receiver"，
// 真实鼠标型号只在接收器的 HID++ 特性 0x0005 里。2026-11-28 真机实测：
// 对 PID 0xC547 的 0xFF00 接口发 GET_FEATURE(0x0005) 得到 index 3，
// 再发 GET_DEVICE_NAME(index, fn1, 0x00) 读回 "G502 X LIGHTSPEE"。
//
// 报文布局：响应 [0]=0x11 reportID, [1]=deviceIndex, [2]=subId, [3]=address,
// [4...]=parameters；名字是 ASCII，0x00 结束或填满剩余字节。
public enum HIDPPDeviceName {
    public static let featureID: UInt16 = 0x0005
    public static let getFeature: UInt8 = 0x08
    public static let getDeviceNameCount: UInt8 = 0x08
    public static let getDeviceName: UInt8 = 0x18

    /// 从 GET_FEATURE(0x0005) 的响应中读 feature index。0 = 不支持该特性。
    public static func featureIndex(_ response: [UInt8]) -> UInt8? {
        guard response.count >= 5,
              response[0] == 0x11, response[2] == 0x00,
              response[3] == getFeature else { return nil }
        return response[4]
    }

    /// 从 GET_DEVICE_NAME 的响应中解析名字。返回 nil 表示报文不合法或名字为空。
    public static func parse(_ response: [UInt8]) -> String? {
        guard response.count >= 5,
              response[0] == 0x11,
              response[3] == getDeviceName else { return nil }
        let bytes = Array(response[4...]).prefix(while: { $0 != 0 })
        guard !bytes.isEmpty else { return nil }
        let name = String(bytes: bytes, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let name, !name.isEmpty else { return nil }
        return name
    }

    /// 系统给接收器 / 未知设备的通用名。读到这种名字说明拿到的还是接收器本身，
    /// 不是真实鼠标，展示时应当回退而不是当成型号。
    public static func isGenericName(_ name: String) -> Bool {
        let lowered = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lowered == "usb receiver"
            || lowered == "usb hid device"
            || lowered == "unknown pointer device"
            || lowered == "logitech device"
    }

    /// HID++ 错误帧识别。真机 2026-11-28 实测：接收器偶发回
    /// `10 01 8F 00 08 08 00` —— [2]=0x8F 是 error 标志，[5]=0x08 是 Resource Error，
    /// 常见于 G HUB / Logi Options+ 刚释放接口、接收器资源还没复位的时候。
    /// 这种帧**不是**「不支持该特性」，隔一两秒重试通常能拿到真实名字。
    public static func isErrorFrame(_ response: [UInt8]) -> Bool {
        response.count >= 3 && (response[2] == 0x8F || response[1] == 0x8F)
    }
}

// MARK: - 真实型号补读：结果分类与重试节奏（2026-11-29）
//
// 为什么需要分类：第四十三轮只区分「读到 / 没读到」，于是「设备明确不支持 0x0005」
// 和「接收器此刻在 Resource Error」被当成同一件事——前者再读一万次也不会有名字，
// 后者隔一分钟就能恢复。把两者分开，补读循环才能既不停空转、又不轻易放弃。
//
// 为什么需要慢速兜底：实测接收器从 Resource Error 恢复后，**正在运行的 App 不会自动重探**
// （探测只在启动 / 插拔 / 手动「刷新」触发），游戏页就一直停在 "USB Receiver"。
// 第四十四轮把它记成「已知限制」。本轮给出自动恢复：快速阶段失败后转入慢速阶段，
// 每分钟再试一次，最多 30 分钟；读到名字立刻停，绝不后台空转。
public enum HIDPPNameReadResult: Equatable {
    /// 读到了真实型号
    case name(String)
    /// 设备明确不支持 0x0005 —— 再读也不会有，不该重试
    case unsupported
    /// 收到 HID++ 错误帧（Resource Error 等）—— 稍后重试通常能好
    case transientError
    /// 接收器完全没响应（多半在睡）—— 稍后重试
    case noResponse
    /// 设备根本打不开（被别的进程独占 / 临时 IOKit 错误）—— 同样属于「暂时读不到」
    case openFailed

    /// 是否值得稍后再试一次
    public var retryable: Bool {
        switch self {
        case .name, .unsupported: return false
        case .transientError, .noResponse, .openFailed: return true
        }
    }
}

/// 把「逐个接收器的补读结果」归并成「读到的型号 / 明确不支持的 / 还要不要重试」。
/// 纯逻辑，harness 可离线断言。
public enum HIDPPNameBatch {
    public static func merge(_ results: [(locationID: UInt32, result: HIDPPNameReadResult)])
        -> (names: [UInt32: String], unsupported: Set<UInt32>, retryable: Bool) {
        var names: [UInt32: String] = [:]
        var unsupported: Set<UInt32> = []
        var retryable = false
        for entry in results {
            switch entry.result {
            case .name(let name):
                names[entry.locationID] = name
            case .unsupported:
                unsupported.insert(entry.locationID)
            case .transientError, .noResponse, .openFailed:
                retryable = true
            }
        }
        return (names, unsupported, retryable)
    }
}

/// 名字补读的重试节奏（纯逻辑，便于 harness 反向验证）。
/// 快速阶段：接收器刚插上 / 刚醒，3 秒一次，最多 6 次。
/// 慢速阶段：快速阶段全失败（多半是 Resource Error），60 秒一次，最多 30 次（30 分钟）。
/// 之后彻底放弃，等用户插拔或点「刷新」—— 绝不无限循环。
public struct HIDPPNameRetry {
    public static let quickPause: TimeInterval = 3
    public static let quickAttempts = 6
    public static let slowPause: TimeInterval = 60
    public static let slowAttempts = 30

    public private(set) var failures = 0
    public init() {}

    /// 记录一次失败，返回下一次该等多久；nil = 放弃（已用完预算）。
    public mutating func nextDelay() -> TimeInterval? {
        failures += 1
        if failures <= Self.quickAttempts { return Self.quickPause }
        if failures <= Self.quickAttempts + Self.slowAttempts { return Self.slowPause }
        return nil
    }

    /// 读到名字（或确认设备不支持）后清零，下一轮从头再来。
    public mutating func reset() { failures = 0 }

    /// 预算是否已经用完
    public var exhausted: Bool { failures >= Self.quickAttempts + Self.slowAttempts }
}

public struct HIDPPDPIList: Equatable {
    public let sensorIndex: Int
    public let values: [Int]
    public let step: Int?
    public var min: Int { values.min() ?? 0 }
    public var max: Int { values.max() ?? 0 }
}

public enum HIDPPDPIParser {
    /// `p` 是响应的 parameters 区（从第 4 字节起，已去掉 reportID/devIdx/subId/address）。
    /// 返回 nil 表示报文太短或没解析出任何档位 —— 此时绝不能拿硬编码档位兜底。
    public static func parseList(_ p: [UInt8]) -> HIDPPDPIList? {
        guard p.count >= 3 else { return nil }
        var i = 1
        var values: [Int] = []
        var step: Int?
        while i + 1 < p.count {
            let v = (Int(p[i]) << 8) | Int(p[i + 1])
            if v == 0 { break }
            if v > 0xE000 { step = v - 0xE000 } else { values.append(v) }
            i += 2
        }
        guard !values.isEmpty else { return nil }
        return HIDPPDPIList(sensorIndex: Int(p[0]), values: values, step: step)
    }

    /// GET_SENSOR_DPI 响应：p[0]=sensorIndex，p[1..2]=当前 DPI，p[3..4]=默认 DPI（big-endian）
    public static func parseCurrent(_ p: [UInt8]) -> (current: Int, defaultValue: Int)? {
        guard p.count >= 5 else { return nil }
        return ((Int(p[1]) << 8) | Int(p[2]), (Int(p[3]) << 8) | Int(p[4]))
    }

    /// UI 档位 = 设备回报的具体档位 + 落在 [min,max] 且对齐步长的常用档位 + 当前值。
    /// 不再写死 400...3200：设备上限是多少就给到多少（本机 25600）。
    public static func selectableDPIs(_ list: HIDPPDPIList, current: Int? = nil) -> [Int] {
        let common = [100, 200, 400, 800, 1000, 1200, 1600, 2000, 2400, 3200,
                      4000, 6400, 8000, 12800, 16000, 25600]
        var out = Set(list.values)
        for v in common where v >= list.min && v <= list.max {
            if let s = list.step, s > 0, (v - list.min) % s != 0 { continue }
            out.insert(v)
        }
        if let c = current, c >= list.min && c <= list.max { out.insert(c) }
        return out.sorted()
    }

    /// SET_SENSOR_DPI 长报文（20 字节）。featureIndex 必须来自 getFeature 查询。
    public static func setRequest(featureIndex: UInt8, sensor: Int, dpi: Int) -> [UInt8] {
        var req = [UInt8](repeating: 0, count: 20)
        req[0] = 0x11                       // long report
        req[1] = 0x01                       // paired device index
        req[2] = featureIndex               // 不能用 0x22（那是 feature ID 高字节）
        req[3] = HIDPPDPICommand.setSensorDPI
        req[4] = UInt8(truncatingIfNeeded: sensor)
        let d = min(65535, max(0, dpi))
        req[5] = UInt8(truncatingIfNeeded: d >> 8)
        req[6] = UInt8(truncatingIfNeeded: d)
        return req
    }
}

/// 写入结果：只有「读回 == 目标值」才算成功。
/// 旧实现忽略 `IOHIDDeviceSetReport` 返回值、不读回，却无条件显示「已应用硬件 DPI」= 假绿。
public enum HIDPPDPIWriteVerdict: Equatable {
    case verified
    case setReportFailed
    case echoMismatch(Int)
    case readBackMismatch(Int)
    case noReadBack

    public var ok: Bool { self == .verified }

    public var reason: String {
        switch self {
        case .verified: return "读回确认"
        case .setReportFailed: return "报文未被驱动接受"
        case .echoMismatch(let v): return "设备回显 \(v) 与目标不符"
        case .readBackMismatch(let v): return "读回 \(v) 与目标不符"
        case .noReadBack: return "写入后读不到当前 DPI"
        }
    }
}

public enum HIDPPDPIWrite {
    /// 纯函数，便于 harness 反向验证：任一环缺失都必须判红。
    /// `echo == 0` 表示协议 v0 不回显（libratbag 允许），但仍必须读回校验。
    public static func verdict(setReportOK: Bool, echo: Int?, readBack: Int?, target: Int)
        -> HIDPPDPIWriteVerdict {
        guard setReportOK else { return .setReportFailed }
        if let e = echo, e != 0, e != target { return .echoMismatch(e) }
        guard let r = readBack else { return .noReadBack }
        return r == target ? .verified : .readBackMismatch(r)
    }
}
