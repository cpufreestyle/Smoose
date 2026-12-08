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
    // 注：0x08 这个功能号在不同文档里叫 swID / getSensorCount，是同一个东西，
    // 这里只保留实际用到的名字（曾同时预留两个同值常量，全是死代码）。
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

// MARK: - 板载内存档位（Onboard Profiles，HID++ 特性 0x8100）
//
// 2026-11-29 真机取证（G502 X LIGHTSPEE，接收器 PID 0xC547，devIdx=1 即配对的鼠标）：
//   · 该鼠标支持 0x8100，featureIndex=9；
//   · fn 0x00：memory=1、count=5（5 个档位）、buttons=11、sectors=16、size=255、shift=10；
//   · profile 头（fn 0x50）：扇区 1..5，启用的是 1、2；
//   · 扇区 255 字节，末 2 字节是 **CRC-16/CCITT（init 0xFFFF、poly 0x1021、大端）**，
//     实测算出来的 0x99f4 与设备存的完全一致 → 布局与 CRC 算法都验证过了，可以安全写回。
//
// 扇区布局（本机实测 + 与公开协议一致）：
//   [0]        报告率索引（1 = 1ms = 1000Hz）
//   [1]        默认 DPI 档下标   [2] Shift DPI 档下标
//   [3..<13]   5 个 DPI（每档 2 字节小端）
//   [13..<16]  RGB               [16] 电源模式   [17] 角度吸附
//   [18..<20]  写入计数          [20..<32] 保留
//   [28..<30]  按下超时         [30..<32] 抬起超时
//   [32..<76]  11 个按键（常规层，每键 4 字节）
//   [96..<140] 11 个按键（G-Shift 层，每键 4 字节）
//   [160..<208] 名字（UTF-16LE）
//   [208..<252] 灯光效果（4 段 × 11 字节）
//   [253..<255] CRC
//
// 本文件只放纯逻辑（不碰硬件），harness 可离线断言。

/// 板载档位里一个按键的动作（4 字节）。
public enum HIDPPOnboardAction: Equatable {
    /// 无动作（`ff ff ff ff`）
    case disabled
    /// 触发另一个鼠标键（`80 01 <值 2 字节大端>`）
    case mouseButton(UInt16)
    /// 键盘组合键（`80 02 <修饰键> <键码>`）
    case modifierKey(modifiers: UInt8, key: UInt8)
    /// 媒体键（`80 03 <值 2 字节大端>`）
    case consumerKey(UInt16)
    /// 设备自身的特殊功能（`90 <功能码> 00 00`）
    case deviceFunction(UInt8)
    /// 板载宏引用（`[behavior<<4 | 扇区高4位, 扇区低8位, 地址高, 地址低]`）。
    /// behavior：0 = 执行宏、1 = 停止宏 —— **必须原样保留**，否则回写会把用户的
    /// 「停止宏」按钮悄悄改成「执行宏」。
    case macro(behavior: UInt8, sector: UInt16, address: UInt16)
    /// 读不懂的原始 4 字节 —— 原样保留，绝不擅自改写
    case raw([UInt8])

    /// 从 4 字节解析。
    public static func parse(_ bytes: [UInt8]) -> HIDPPOnboardAction {
        guard bytes.count >= 4 else { return .raw(Array(bytes)) }
        let b = Array(bytes.prefix(4))
        if b[0] == 0xFF && b[1] == 0xFF && b[2] == 0xFF && b[3] == 0xFF { return .disabled }
        switch b[0] >> 4 {
        case 0x8:
            switch b[1] {
            case 0x01: return .mouseButton((UInt16(b[2]) << 8) | UInt16(b[3]))
            case 0x02: return .modifierKey(modifiers: b[2], key: b[3])
            case 0x03: return .consumerKey((UInt16(b[2]) << 8) | UInt16(b[3]))
            case 0x00: return .disabled
            default: return .raw(b)
            }
        case 0x9:
            return .deviceFunction(b[1])
        case 0x0, 0x1:
            // behavior 0/1 = 宏：扇区号 + 地址（behavior 原样带出去）
            let sector = (UInt16(b[0] & 0x0F) << 8) | UInt16(b[1])
            let address = (UInt16(b[2]) << 8) | UInt16(b[3])
            return .macro(behavior: b[0] >> 4, sector: sector, address: address)
        default:
            return .raw(b)
        }
    }

    /// 编码回 4 字节。
    ///
    /// 注意：设备自身的 FUNCTION 动作实测就是 `90 <码> 00 00`（第三字节 0x00），
    /// 与某些公开实现的写法不同 —— 这里以**本机实测**为准。
    public var bytes: [UInt8] {
        switch self {
        case .disabled: return [0xFF, 0xFF, 0xFF, 0xFF]
        case .mouseButton(let v): return [0x80, 0x01, UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
        case .modifierKey(let m, let k): return [0x80, 0x02, m, k]
        case .consumerKey(let v): return [0x80, 0x03, UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
        case .deviceFunction(let c): return [0x90, c, 0x00, 0x00]
        case .macro(let behavior, let sector, let address):
            return [UInt8((behavior & 0x0F) << 4) | UInt8((sector >> 8) & 0x0F), UInt8(sector & 0xFF),
                    UInt8((address >> 8) & 0xFF), UInt8(address & 0xFF)]
        case .raw(let b): return Array(b.prefix(4))
        }
    }

    /// 展示用文案。
    public var label: String {
        switch self {
        case .disabled: return "无动作"
        case .mouseButton(let v): return HIDPPOnboardCatalog.mouseButtonLabel(v)
        case .modifierKey(let m, let k):
            return "键盘 " + HIDPPOnboardCatalog.modifierLabel(m) + HIDPPOnboardCatalog.keyLabel(k)
        case .consumerKey(let v): return "媒体键 " + HIDPPOnboardCatalog.consumerLabel(v)
        case .deviceFunction(let c): return HIDPPOnboardCatalog.functionLabel(c)
        case .macro(let behavior, let sector, let address):
            let verb = behavior == 1 ? "停止宏" : "执行宏"
            return "\(verb)（扇区 \(sector) 起，偏移 \(address)）"
        case .raw(let b):
            return "自定义（" + b.map { String(format: "%02x", $0) }.joined(separator: " ") + "）"
        }
    }

    /// 这个动作是不是「滚轮倾斜」（设备功能 0x01 左倾 / 0x02 右倾）。
    ///
    /// ⚠️ 真机实测（G502 X，2026-11-30）：**倾斜这两格不接受自定义动作**——
    /// 把宏引用写进去，读回正常，但拨滚轮没有任何反应，横向滚动也没了
    /// （固件对倾斜走的是「设备功能」那条路，不查档位里的动作槽）。
    /// 所以界面给倾斜槽选动作时要提示，而不是让用户白忙一场。
    public var isTiltFunction: Bool {
        if case .deviceFunction(let code) = self { return code == 0x01 || code == 0x02 }
        return false
    }
}

/// 板载动作的可选目录（界面上给用户挑的那些）。
public enum HIDPPOnboardCatalog {
    /// 鼠标键位值 → 名称（本机实测：01 左、02 右、04 中、08 后退、10 前进）
    public static let mouseButtons: [(value: UInt16, label: String)] = [
        (0x01, "鼠标左键"), (0x02, "鼠标右键"), (0x04, "鼠标中键"),
        (0x08, "后退键"), (0x10, "前进键"),
    ]

    /// 设备特殊功能码 → 名称
    public static let deviceFunctions: [(value: UInt8, label: String)] = [
        (0x00, "无动作"), (0x01, "左倾"), (0x02, "右倾"),
        (0x03, "下一个 DPI"), (0x04, "上一个 DPI"), (0x05, "循环 DPI"),
        (0x06, "默认 DPI"), (0x07, "按住切 DPI（Shift+DPI）"),
        (0x08, "下一个档位"), (0x09, "上一个档位"), (0x0A, "循环档位"),
        (0x0B, "G-Shift"), (0x0C, "电池状态"), (0x0D, "选择档位"), (0x0E, "模式切换"),
    ]

    /// **不再提供「直设快捷键」（`80 02`）目录项**（2026-11-30 第五十七轮精简时删除）。
    ///
    /// 原因：真机实测（G502 X）直设快捷键**写得进、读得回、按了没反应** ——
    /// 第五十三/五十四轮就是被它坑了两次（用户「左倾改复制不成功」「测试不成功」）。
    /// 协议层仍然解析与编码 `80 02`（出厂档位里可能有这类值，必须原样保留），
    /// 但界面上不再给这个入口，避免再制造「看着设置好了其实没用」的坑。

    /// **板载宏型**的系统快捷键（2026-11-30 第五十六轮，真机验证可执行）。
    ///
    /// 这是本机**实测能按下就生效**的那种：做成宏（按下 + 松开）固件**会执行**，
    /// Ctrl 修饰键也生效（中键绑打字宏「AB」「135790」能打出字、
    /// Ctrl+C 宏绑 DPI-shift 键实测能复制 —— 用户确认「之前可以的 板载复制/粘贴」）。
    ///
    /// 修饰键位：Ctrl 0x01 / Shift 0x02 / Alt 0x04 / GUI 0x08（与 Solaar 的 KEYMOD 一致）。
    public static let macroShortcuts: [(label: String, modifiers: UInt8, key: UInt8)] = [
        ("复制（Ctrl+C）", 0x01, 0x06),
        ("粘贴（Ctrl+V）", 0x01, 0x19),
        ("剪切（Ctrl+X）", 0x01, 0x1B),
        ("全选（Ctrl+A）", 0x01, 0x04),
        ("撤销（Ctrl+Z）", 0x01, 0x1D),
        ("重做（Ctrl+Shift+Z）", 0x03, 0x1D),
        ("查找（Ctrl+F）", 0x01, 0x09),
        ("打印（Ctrl+P）", 0x01, 0x13),
        ("保存（Ctrl+S）", 0x01, 0x16),
    ]

    public static func mouseButtonLabel(_ value: UInt16) -> String {
        mouseButtons.first { $0.value == value }?.label ?? "鼠标键 0x" + String(value, radix: 16)
    }

    public static func functionLabel(_ code: UInt8) -> String {
        deviceFunctions.first { $0.value == code }?.label
            ?? "设备功能 0x" + String(code, radix: 16)
    }

    /// 修饰键位掩码（第二个字节）→ 名称。
    public static func modifierLabel(_ mask: UInt8) -> String {
        var parts: [String] = []
        if mask & 0x01 != 0 { parts.append("Ctrl") }
        if mask & 0x02 != 0 { parts.append("Shift") }
        if mask & 0x04 != 0 { parts.append("Alt") }
        if mask & 0x08 != 0 { parts.append("GUI") }
        return parts.isEmpty ? "" : parts.joined(separator: "+") + "+"
    }

    /// 键码 → 名称（只列常见键，未列的显示原始码）。
    public static func keyLabel(_ code: UInt8) -> String {
        switch code {
        case 0x04: return "A"; case 0x05: return "B"; case 0x06: return "C"
        case 0x07: return "D"; case 0x08: return "E"; case 0x09: return "F"
        case 0x0A: return "G"; case 0x0B: return "H"; case 0x0C: return "I"
        case 0x0D: return "J"; case 0x0E: return "K"; case 0x0F: return "L"
        case 0x10: return "M"; case 0x11: return "N"; case 0x12: return "O"
        case 0x13: return "P"; case 0x14: return "Q"; case 0x15: return "R"
        case 0x16: return "S"; case 0x17: return "T"; case 0x18: return "U"
        case 0x19: return "V"; case 0x1A: return "W"; case 0x1B: return "X"
        case 0x1C: return "Y"; case 0x1D: return "Z"
        case 0x1E: return "1"; case 0x1F: return "2"; case 0x20: return "3"
        case 0x21: return "4"; case 0x22: return "5"; case 0x23: return "6"
        case 0x24: return "7"; case 0x25: return "8"; case 0x26: return "9"
        case 0x27: return "0"
        case 0x28: return "回车"; case 0x29: return "Esc"; case 0x2A: return "退格"
        case 0x2B: return "Tab"; case 0x2C: return "空格"; case 0x2D: return "减号"
        case 0x2E: return "等于"; case 0x2F: return "左方括号"; case 0x30: return "右方括号"
        case 0x31: return "反斜杠"; case 0x33: return "分号"; case 0x34: return "单引号"
        case 0x35: return "重音键"; case 0x36: return "逗号"; case 0x37: return "句号"
        case 0x38: return "斜杠"; case 0x39: return "大写锁定"
        case 0x3A: return "F1"; case 0x3B: return "F2"; case 0x3C: return "F3"
        case 0x3D: return "F4"; case 0x3E: return "F5"; case 0x3F: return "F6"
        case 0x40: return "F7"; case 0x41: return "F8"; case 0x42: return "F9"
        case 0x43: return "F10"; case 0x44: return "F11"; case 0x45: return "F12"
        default: return "键码 0x" + String(code, radix: 16)
        }
    }

    /// 媒体键码 → 名称
    public static func consumerLabel(_ code: UInt16) -> String {
        switch code {
        case 0x00E2: return "静音"; case 0x00E9: return "音量+"
        case 0x00EA: return "音量-"; case 0x00CD: return "播放/暂停"
        case 0x00B5: return "下一曲"; case 0x00B6: return "上一曲"
        case 0x00B3: return "停止"; default: return "0x" + String(code, radix: 16)
        }
    }
}

extension HIDPPOnboardAction {
    /// 执行某个宏（界面新建宏引用时用；停止宏的行为位保留在解析侧）。
    public static func executeMacro(sector: UInt16, address: UInt16) -> HIDPPOnboardAction {
        .macro(behavior: 0, sector: sector, address: address)
    }
}

/// 一个板载档位（= 一个扇区）的可编辑部分 + 原始字节。
///
/// 保留 `raw` 是关键：除了我们显式改的字段，其余字节原样带回，
/// 这样写回时不会把设备自己的保留位、灯光效果、写计数抹掉。
public struct HIDPPOnboardProfile: Equatable {
    public static let sectorSize = 255

    /// 扇区原始字节（含末尾 CRC）
    public var raw: [UInt8]
    /// 常规层按键动作（11 个 × 4 字节）
    public var buttons: [HIDPPOnboardAction]
    /// G-Shift 层按键动作
    public var gbuttons: [HIDPPOnboardAction]

    /// 按键槽位数量。**不能从字节长度猜** —— 扇区里给 16 个槽留了位置，
    /// 但真正有几个键是设备上报的（本机 11 个，来自特性 0x8100 的 fn 0x00）。
    public let buttonCount: Int

    /// - Parameter buttonCount: 设备上报的按键数量（fn 0x00 的 buttons 字段）。
    public init(raw: [UInt8], buttonCount: Int) {
        self.raw = raw
        self.buttonCount = max(0, min(buttonCount, 16))
        let count = self.buttonCount
        var normal: [HIDPPOnboardAction] = []
        var shifted: [HIDPPOnboardAction] = []
        for i in 0..<count {
            let off = 32 + i * 4
            if off + 4 <= raw.count {
                normal.append(HIDPPOnboardAction.parse(Array(raw[off..<off + 4])))
            }
            let goff = 96 + i * 4
            if goff + 4 <= raw.count {
                shifted.append(HIDPPOnboardAction.parse(Array(raw[goff..<goff + 4])))
            }
        }
        self.buttons = normal
        self.gbuttons = shifted
    }

    public var reportRateIndex: UInt8 { raw.count > 0 ? raw[0] : 0 }
    // 注：raw[1]/raw[2] 是「默认 DPI 档位 / Shift DPI 档位」的下标。本版界面只显示 DPI 值本身，
    // 没有读这两个下标，所以不预留同名访问器（死代码不靠断言续命）。要用时按偏移重新加。
    public var dpiValues: [Int] {
        (0..<Self.dpiSlotCount).compactMap { dpi(at: $0) }
    }
    public var name: String {
        guard raw.count >= Self.nameOffset + Self.nameLength else { return "" }
        let slice = Array(raw[Self.nameOffset..<(Self.nameOffset + Self.nameLength)])
        let text = String(data: Data(slice), encoding: .utf16LittleEndian) ?? ""
        return text.replacingOccurrences(of: "\u{0}", with: "")
            .replacingOccurrences(of: "\u{ffff}", with: "")
    }

    /// 改某个常规层按键的动作（只动那 4 字节）。
    public mutating func setButton(_ index: Int, action: HIDPPOnboardAction) {
        let off = 32 + index * 4
        guard off + 4 <= raw.count else { return }
        let bytes = action.bytes
        for i in 0..<4 { raw[off + i] = bytes[i] }
        buttons[index] = action
    }

    /// 改某个 G-Shift 层按键的动作。
    public mutating func setGButton(_ index: Int, action: HIDPPOnboardAction) {
        let off = 96 + index * 4
        guard off + 4 <= raw.count else { return }
        let bytes = action.bytes
        for i in 0..<4 { raw[off + i] = bytes[i] }
        gbuttons[index] = action
    }

    /// 板载 DPI 槽数量（真机夹具：raw[3..<13] = 5 × u16 小端）。
    public static let dpiSlotCount = 5
    /// 名字区偏移与长度（真机夹具：UTF-16LE，未用部分填 0x0000）。
    public static let nameOffset = 160
    public static let nameLength = 48

    /// 该扇区里第 index 个 DPI 档位的值（0 = 出厂表示「这一档没启用」）。
    public func dpi(at index: Int) -> Int? {
        guard index >= 0, index < Self.dpiSlotCount else { return nil }
        let off = 3 + index * 2
        guard off + 2 <= raw.count else { return nil }
        return Int(raw[off]) | (Int(raw[off + 1]) << 8)
    }

    /// 改第 index 个 DPI 档位（只动那 2 字节）。调用前先用 `judgeDPI` 校验。
    @discardableResult
    public mutating func setDPI(index: Int, value: Int) -> Bool {
        guard index >= 0, index < Self.dpiSlotCount else { return false }
        let off = 3 + index * 2
        guard off + 2 <= raw.count, value >= 0, value <= 0xFFFF else { return false }
        raw[off] = UInt8(value & 0xFF)
        raw[off + 1] = UInt8((value >> 8) & 0xFF)
        return true
    }

    /// 改档位名字（UTF-16LE + 0x0000 补齐；至少留一个终止符的位置）。
    /// 调用前先用 `judgeName` 校验。
    @discardableResult
    public mutating func setName(_ text: String) -> Bool {
        guard raw.count >= Self.nameOffset + Self.nameLength else { return false }
        var bytes = [UInt8](repeating: 0, count: Self.nameLength)
        if let data = text.data(using: .utf16LittleEndian) {
            // 必须是偶数字节（UTF-16 单位），且留 2 字节终止符，别把字符截一半。
            let take = min(data.count & ~1, Self.nameLength - 2)
            for i in 0..<take { bytes[i] = data[i] }
        }
        for i in 0..<Self.nameLength { raw[Self.nameOffset + i] = bytes[i] }
        return true
    }

    /// 校验一个 DPI 值能否写进板载。**没有设备能力数据时一律拒绝** ——
    /// 板载写进鼠标不是能撤销的输入框，不知道范围就不该猜着写。
    public enum DPIVerdict: Equatable {
        case write(Int)       // 可以写（value 0 = 清掉这一档）
        case reject(String)
    }

    public static func judgeDPI(_ value: Int, capability: HIDPPDPIList?) -> DPIVerdict {
        guard value >= 0 else { return .reject("DPI 不能是负数") }
        guard value <= 0xFFFF else { return .reject("\(value) 超出板载能存的范围（≤ 65535）") }
        if value == 0 { return .write(0) }        // 出厂就是用 0 表示「这一档未启用」
        guard let c = capability, !c.values.isEmpty else {
            return .reject("还没读到设备的 DPI 能力（0x2201），不知道允许的范围，先别写进鼠标")
        }
        let lo = c.min, hi = c.max
        guard value >= lo, value <= hi else {
            return .reject("超出设备 DPI 范围 \(lo)–\(hi)")
        }
        if let step = c.step, step > 1, (value - lo) % step != 0 {
            let nearest = lo + ((value - lo + step / 2) / step) * step
            return .reject("不是步长 \(step) 的整数倍（最近可用：\(min(nearest, hi))）")
        }
        return .write(value)
    }

    /// 校验档位名。**留一个 UTF-16 终止符位置**，所以最多 23 个 UTF-16 单位。
    public enum NameVerdict: Equatable {
        case write(String)
        case reject(String)
    }

    public static func judgeName(_ text: String) -> NameVerdict {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .reject("档位名不能为空（出厂没有空名字）") }
        let units = Array(trimmed.utf16).count
        guard units <= 23 else { return .reject("名字太长：\(units) 个 UTF-16 单位，上限 23") }
        guard !trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            return .reject("名字里不能有控制字符（制表符 / 换行等）")
        }
        return .write(trimmed)
    }

    /// 重新计算 CRC 并写回末尾两字节（**写扇区前必须做**）。
    public mutating func refreshChecksum() {
        guard raw.count >= 2 else { return }
        let body = Array(raw.prefix(raw.count - 2))
        let crc = HIDPPOnboardCRC.crc16(body)
        raw[raw.count - 2] = UInt8((crc >> 8) & 0xFF)
        raw[raw.count - 1] = UInt8(crc & 0xFF)
    }

    /// 校验设备存下来的 CRC 是否与内容一致（读回校验用）。
    public var checksumValid: Bool {
        guard raw.count >= 2 else { return false }
        let body = Array(raw.prefix(raw.count - 2))
        let stored = (UInt16(raw[raw.count - 2]) << 8) | UInt16(raw[raw.count - 1])
        return stored == HIDPPOnboardCRC.crc16(body)
    }
}

/// 判断一个读回来的扇区是否**可信**（纯逻辑）。
///
/// 为什么需要：HID++ 通道是**非独占**打开的，G HUB / Logi Options+ 同时在读同一个接口时，
/// 我们的会话会收到**对方的响应**（IOKit 把报告发给该设备的所有 client）。
/// 实测：G HUB 运行期间读同一扇区，字节会在两个值之间来回跳 —— 那是串扰，不是设备变了。
///
/// 规则：
/// · 空扇区（255 字节全 0xFF，宏区的出厂状态）→ 可信；
/// · 其余必须 CRC 自洽 → 可信；
/// · 其它 → **不可信**（宁可读不到，也不拿脏数据去显示或写回）。
public enum HIDPPOnboardSectorTrust {
    public static func isPlausible(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == HIDPPOnboardProfile.sectorSize else { return false }
        if bytes.allSatisfy({ $0 == 0xFF }) { return true }
        return HIDPPOnboardProfile(raw: bytes, buttonCount: 1).checksumValid
    }
}

/// CRC-16/CCITT（init 0xFFFF、poly 0x1021、不反转、结果大端）。
/// 本机实测：设备扇区末尾两字节存的值与本算法算出来的一致（0x99f4）。
public enum HIDPPOnboardCRC {
    public static func crc16(_ data: [UInt8]) -> UInt16 {
        var crc: UInt16 = 0xFFFF
        for byte in data {
            crc ^= UInt16(byte) << 8
            for _ in 0..<8 {
                crc = (crc & 0x8000) != 0 ? (crc << 1) ^ 0x1021 : crc << 1
            }
        }
        return crc
    }
}

// MARK: - 板载宏（Onboard macro）
//
// 2026-11-29 真机取证（G502 X）：宏区 = 扇区 6..15，全部是空的（全 FF）；
// 出厂 ROM 的 5 个档位里也**没有任何宏动作按钮** —— 即这台机器上没有现成宏样本可抄。
// 所以下面这套编码来自公开的板载配置协议（与 Solaar 的 Button 解析、
// 以及公开的逆向结果一致），**必须靠真机写入验证**才能算数：
//   · 宏扇区内容：一串 3 字节项 + 0xFF 结束，末尾 2 字节是 CRC-16/CCITT；
//     项类型 0x43 = 按下（<修饰键> <键码>）、0x44 = 松开、0x40 = 等待（<毫秒 高> <毫秒 低>）；
//   · 按键指向宏：4 字节 [0x00 | 扇区高4位, 扇区低8位, 地址高, 地址低]
//     （behavior 0 = 执行宏、0x1 = 停止宏）。

/// 宏里的一个动作项。
public enum HIDPPOnboardMacroItem: Equatable {
    /// 按下某个键（修饰键掩码 + HID 键码）
    case keyDown(modifiers: UInt8, key: UInt8)
    /// 松开某个键
    case keyUp(modifiers: UInt8, key: UInt8)
    /// 等待若干毫秒
    case wait(ms: UInt16)

    /// 3 字节编码。
    public var bytes: [UInt8] {
        switch self {
        case .keyDown(let m, let k): return [0x43, m, k]
        case .keyUp(let m, let k): return [0x44, m, k]
        case .wait(let ms): return [0x40, UInt8((ms >> 8) & 0xFF), UInt8(ms & 0xFF)]
        }
    }

    /// 解析 3 字节项；不认识的类型返回 nil。
    public static func parse(_ bytes: [UInt8]) -> HIDPPOnboardMacroItem? {
        guard bytes.count >= 3 else { return nil }
        switch bytes[0] {
        case 0x43: return .keyDown(modifiers: bytes[1], key: bytes[2])
        case 0x44: return .keyUp(modifiers: bytes[1], key: bytes[2])
        case 0x40: return .wait(ms: (UInt16(bytes[1]) << 8) | UInt16(bytes[2]))
        default: return nil
        }
    }

    public var label: String {
        switch self {
        case .keyDown(let m, let k):
            return "按下 " + HIDPPOnboardCatalog.modifierLabel(m) + HIDPPOnboardCatalog.keyLabel(k)
        case .keyUp(let m, let k):
            return "松开 " + HIDPPOnboardCatalog.modifierLabel(m) + HIDPPOnboardCatalog.keyLabel(k)
        case .wait(let ms):
            return "等待 \(ms) 毫秒"
        }
    }
}

/// 一个板载宏（一串动作项）。
public struct HIDPPOnboardMacro: Equatable {
    /// 宏扇区可用字节数（255 - 2 字节 CRC）。
    public static let bodySize = 253
    public static let sectorSize = 255

    public var items: [HIDPPOnboardMacroItem]

    public init(items: [HIDPPOnboardMacroItem]) {
        self.items = items
    }

    /// 编码成完整扇区（253 字节内容 + 0xFF 填充 + 2 字节 CRC）。
    ///
    /// ⚠️ **空宏也必须带 CRC**（253×FF + CRC），不能写成 255 个 0xFF。
    /// 真机实测（2026-11-29）：设备里没用的宏扇区出厂是 255×FF（**只能读**），
    /// 但把这个 255×FF 原样写回去会被设备**拒绝**（「设备没有接受写入」）；
    /// 改成「253×FF + 正确 CRC」就写得进去、读回一致、解析成 0 个动作（语义上的空宏）。
    public func encoded() -> [UInt8] {
        var body: [UInt8] = []
        for item in items {
            let b = item.bytes
            if body.count + b.count > Self.bodySize { break }
            body += b
        }
        while body.count < Self.bodySize { body.append(0xFF) }
        let crc = HIDPPOnboardCRC.crc16(body)
        return body + [UInt8((crc >> 8) & 0xFF), UInt8(crc & 0xFF)]
    }

    /// 从扇区解析（遇到 0xFF 结束；CRC 不对返回 nil）。
    public static func decode(_ sector: [UInt8]) -> HIDPPOnboardMacro? {
        guard sector.count >= Self.sectorSize else { return nil }
        let body = Array(sector.prefix(Self.bodySize))
        // 全 FF = 空宏（设备上未使用的宏扇区就是这个样）
        if body.allSatisfy({ $0 == 0xFF }) { return HIDPPOnboardMacro(items: []) }
        let stored = (UInt16(sector[Self.bodySize]) << 8) | UInt16(sector[Self.bodySize + 1])
        guard stored == HIDPPOnboardCRC.crc16(body) else { return nil }
        var items: [HIDPPOnboardMacroItem] = []
        var i = 0
        while i + 3 <= body.count {
            if body[i] == 0xFF { break }
            guard let item = HIDPPOnboardMacroItem.parse(Array(body[i..<i + 3])) else { break }
            items.append(item)
            i += 3
        }
        return HIDPPOnboardMacro(items: items)
    }

    /// 把用户输入的字符串变成宏项序列。
    ///
    /// 支持：`135790`（连续字符）、`1 3 5`（空格分隔）、`^a`（Ctrl+A，按住修饰键）、
    /// `,100`（等待 100 毫秒）。认不出的字符**跳过**并在返回里如实说明。
    public static func fromText(_ text: String) -> (macro: HIDPPOnboardMacro, skipped: [Character]) {
        var items: [HIDPPOnboardMacroItem] = []
        var skipped: [Character] = []
        let chars = Array(text)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if ch == " " || ch == "\t" || ch == "\n" { i += 1; continue }
            if ch == "," {
                // 等待：,100
                var digits = ""
                var j = i + 1
                while j < chars.count, chars[j].isNumber {
                    digits.append(chars[j]); j += 1
                }
                if let ms = UInt16(digits) {
                    items.append(.wait(ms: ms))
                    i = j
                    continue
                }
                skipped.append(ch)
                i += 1
                continue
            }
            var modifiers: UInt8 = 0
            var body = ch
            if ch == "^" {
                // ^ 后面的字符带 Ctrl；再跟 + / ! / $ 可以叠加 Shift / Alt / GUI（macOS = Command）
                modifiers |= 0x01
                i += 1
                while i < chars.count {
                    switch chars[i] {
                    case "+": modifiers |= 0x02
                    case "!": modifiers |= 0x04
                    case "$": modifiers |= 0x08
                    default: break
                    }
                    if chars[i] == "+" || chars[i] == "!" || chars[i] == "$" { i += 1 } else { break }
                }
                guard i < chars.count else { break }
                body = chars[i]
            }
            guard let code = keyCode(for: body) else {
                skipped.append(ch)
                i += 1
                continue
            }
            items.append(.keyDown(modifiers: modifiers, key: code))
            items.append(.keyUp(modifiers: modifiers, key: code))
            i += 1
        }
        return (HIDPPOnboardMacro(items: items), skipped)
    }

    /// 字符 → HID 键码（US 布局）。
    public static func keyCode(for ch: Character) -> UInt8? {
        switch ch {
        case "a"..."z":
            return UInt8(ch.asciiValue! - 97 + 0x04)
        case "A"..."Z":
            return UInt8(ch.asciiValue! - 65 + 0x04)
        case "0":
            return 0x27
        case "1"..."9":
            // HID 键码：'1' = 0x1E … '9' = 0x26，'0' = 0x27
            return UInt8(ch.asciiValue! - 49 + 0x1E)
        case " ":
            return 0x2C
        case "-": return 0x2D
        case "=": return 0x2E
        case "[": return 0x2F
        case "]": return 0x30
        case "\\": return 0x31
        case ";": return 0x33
        case "'": return 0x34
        case ",": return 0x36
        case ".": return 0x37
        case "/": return 0x38
        case "`": return 0x35
        case "\t": return 0x2B
        case "\n": return 0x28
        default: return nil
        }
    }

    /// 一个「系统快捷键」宏（例如 Ctrl+C）。
    ///
    /// ⚠️ 为什么快捷键要做成**宏**而不是直设 `80 02`：
    /// 真机实测（G502 X，2026-11-30）——`80 02 <修饰键> <键码>` 这种直设快捷键
    /// **写得进、读得回、按了没反应**（固件不走这条路）；
    /// 但做成宏（按下 + 松开两个动作）固件**会执行**，Ctrl 修饰键也生效。
    public static func shortcut(modifiers: UInt8, key: UInt8) -> HIDPPOnboardMacro {
        HIDPPOnboardMacro(items: [
            .keyDown(modifiers: modifiers, key: key),
            .keyUp(modifiers: modifiers, key: key),
        ])
    }
}

/// 板载宏扇区的分配（纯逻辑，可离线断言）。
///
/// 宏区只有 6..15 共 10 个扇区，是**全设备共享**的（不属于某一个档位），
/// 所以：内容相同的宏要**复用**同一个扇区，否则改几个键就把扇区用光了。
public enum HIDPPOnboardMacroAllocator {
    /// 给一个宏挑扇区。
    /// - Parameters:
    ///   - macro: 要写进去的宏。
    ///   - deviceMacros: 设备上已知内容的宏扇区（扇区号 → 宏）。
    ///   - pendingMacros: 本次编辑已经安排好内容的宏扇区（扇区号 → 宏）。
    ///   - usedSectors: 被各档位按键引用着的扇区（不能乱占用，否则会把别人的宏顶掉）。
    /// - Returns: 可用的扇区号；没有空位时返回 nil。
    public static func allocate(macro: HIDPPOnboardMacro,
                                deviceMacros: [Int: HIDPPOnboardMacro],
                                pendingMacros: [Int: HIDPPOnboardMacro],
                                usedSectors: Set<Int>,
                                range: ClosedRange<Int> = 6...15) -> Int? {
        // 1) 内容完全一样 → 复用（本次已安排的也算：内容一样就写同样的东西，无所谓）
        for sector in range {
            let content = pendingMacros[sector] ?? deviceMacros[sector]
            if let content, content == macro { return sector }
        }
        // 2) 否则取最小空闲扇区（本次已安排的不动，被别的档位引用的也不动）
        for sector in range {
            if pendingMacros[sector] != nil { continue }
            if usedSectors.contains(sector) { continue }
            return sector
        }
        return nil
    }
}
