import Foundation
import IOKit
import IOKit.hid

// HID++ 协议层（0x2201 报文编解码与写入判定）已拆到 HIDPPProtocol.swift，
// 那里是平台无关的纯函数；本文件从「硬件 DPI 快捷键切换后的自动同步」起，
// 全是 macOS IOKit 传输层与会话逻辑。harness 的 L 段直接编译协议层，
// L_MUT / L_MUT2 在新文件上做变异，确保抽出去的代码仍在被测路径上。
// MARK: - 硬件 DPI 快捷键切换后的自动同步（2026-11-06）
//
// 为什么是「主动读」而不是「等通知」：Solaar notifications.py 里 0x2201 没有
// DPI 变更分支，DPI 变化只在 ONBOARD_PROFILES(address 0x10) 事件里给出
// resolution_index，报文本身不带 DPI 数值；不少鼠标按 DPI 键根本不发通知。
// 所以唯一可靠的做法是周期性 GET_SENSOR_DPI(0x28) 读设备当前值。
//
// 为什么是「长连接」：接收器休眠后头 2~3 个 HID++ 请求会超时
// （真机 476ms / 489ms / 313ms），预热后每个 GET 约 25ms；每次重新打开都要重付
// 这笔预热成本。所以设置页可见期间保持一条连接，离开页面 / App 自己写入时释放。
//
// 为什么用 None 而不是 SeizeDevice：第一轮探针误判「None 收不到响应」，后来独立
// 进程 15/15 全部读到当前 DPI，证明那只是设备休眠预热，不是打开权限问题。
// None 不独占 HID++ 接口，Logi Options+ / Solaar 可以和 Smoose 并存；
// 只有 App 自己写入/探测时才由那两条链路短暂 seize，且会先停掉同步连接。

public enum HIDPPDPISyncOutcome: Equatable {
    case noChange
    case readFailed
    case ignoredWhileWriting
    case outOfRange(Int)
    case hardwareChanged(Int)
}

public enum HIDPPDPISync {
    /// 预热后单次 GET 约 25ms；300ms 一次既跟手也不让 HID++ 接口一直忙。
    public static let pollInterval: TimeInterval = 0.3
    public static let backoffThreshold = 3
    public static let backoffInterval: TimeInterval = 1.5
    /// 接收器休眠后的头几个请求必超时；不预热会把「刚打开页面」误报成读取失败。
    public static let warmupRequests = 3

    /// 同步决策：刻意区分「读失败 / 越界 / 正在写入 / 真变更」。
    /// 把读失败当成 noChange 会静默吞掉硬件切换，是另一种假绿。
    public static func outcome(baseline: Int, observed: Int?,
                               capability: HIDPPDPIList, writing: Bool)
        -> HIDPPDPISyncOutcome {
        guard !writing else { return .ignoredWhileWriting }
        guard let v = observed, v > 0 else { return .readFailed }
        guard v >= capability.min && v <= capability.max else { return .outOfRange(v) }
        return v == baseline ? .noChange : .hardwareChanged(v)
    }

    /// 硬件切换只更新显示，绝不回写硬件；文案必须把这一点说清楚。
    public static func hardwareStatus(_ dpi: Int) -> String {
        "鼠标快捷键切换 DPI → \(dpi) DPI（已同步显示，未回写硬件）"
    }

    public static func failureStatus(failures: Int, kept: Int) -> String {
        "自动同步读失败（连续 \(failures) 次），保留上次值 \(kept) DPI；可点「刷新」重新探测"
    }

    public static func outOfRangeStatus(_ dpi: Int, min: Int, max: Int) -> String {
        "设备回报 \(dpi) DPI 超出能力范围 \(min)–\(max)，本次同步已忽略"
    }

    public static func badge(watching: Bool) -> String {
        watching ? "自动同步中 · 硬件切档即时跟随"
                 : "自动同步已暂停（回到本页自动恢复）"
    }
}

// MARK: - 同步 HID++ 会话（只在后台串行队列使用，不阻塞主线程）

private final class HIDPPSession {
    let dev: IOHIDDevice
    /// 打开这个设备时用的 options。
    /// IOHIDDeviceClose **必须用与 IOHIDDeviceOpen 相同的 options**：
    /// 之前一律用 None 关闭，独占（Seize）打开的设备就**没被真正释放** ——
    /// 设备一直被占着（别的 App 打不开），IOKit 侧的每 client 分配也不会回收。
    private let openOptions: IOOptionBits
    private let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)
    private var responses: [[UInt8]] = []
    private var ctx: UnsafeMutableRawPointer?

    init(dev: IOHIDDevice, options: IOOptionBits = IOOptionBits(kIOHIDOptionsTypeNone)) {
        self.dev = dev
        self.openOptions = options
        buf.initialize(repeating: 0, count: 64)
        ctx = Unmanaged.passUnretained(self).toOpaque()
    }

    deinit { buf.deallocate() }

    func start() {
        let cb: IOHIDReportCallback = { ctx, _, _, _, _, report, len in
            guard let ctx else { return }
            Unmanaged<HIDPPSession>.fromOpaque(ctx).takeUnretainedValue().responses.append(
                Array(UnsafeBufferPointer(start: report, count: max(0, len))))
        }
        IOHIDDeviceRegisterInputReportCallback(dev, buf, 64, cb, ctx)
        IOHIDDeviceScheduleWithRunLoop(dev, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
    }

    /// 返回命中的完整响应报文（20 字节）；超时重试 tries 次后返回 nil。
    func request(_ subId: UInt8, _ address: UInt8, _ params: [UInt8], tries: Int = 3) -> [UInt8]? {
        for _ in 0..<tries {
            var req: [UInt8] = [0x11, 0x01, subId, address] + params
            if req.count < 20 { req += [UInt8](repeating: 0, count: 20 - req.count) }
            responses = []
            let rc = IOHIDDeviceSetReport(dev, kIOHIDReportTypeOutput, 0x11, &req, req.count)
            guard rc == kIOReturnSuccess else { continue }
            for _ in 0..<3 { CFRunLoopRunInMode(CFRunLoopMode.defaultMode, 0.25, false) }
            if let hit = responses.first(where: {
                $0.count >= 7 && $0[0] == 0x11 && $0[1] == 0x01 && $0[2] == subId && $0[3] == address
            }) { return hit }
        }
        return nil
    }

    /// 自动同步轮询专用：命中即返回，不固定等 0.75s。
    /// 长连接预热后一次 GET 约 25ms；失败才等到 timeout，避免把每次轮询拖成 0.75s。
    func requestOnce(_ subId: UInt8, _ address: UInt8, _ params: [UInt8],
                     timeout: CFTimeInterval) -> [UInt8]? {
        var req: [UInt8] = [0x11, 0x01, subId, address] + params
        if req.count < 20 { req += [UInt8](repeating: 0, count: 20 - req.count) }
        responses = []
        let rc = IOHIDDeviceSetReport(dev, kIOHIDReportTypeOutput, 0x11, &req, req.count)
        guard rc == kIOReturnSuccess else { return nil }
        let deadline = CFAbsoluteTimeGetCurrent() + timeout
        repeat {
            CFRunLoopRunInMode(CFRunLoopMode.defaultMode, 0.02, false)
            if let hit = responses.first(where: {
                $0.count >= 7 && $0[0] == 0x11 && $0[1] == 0x01 && $0[2] == subId && $0[3] == address
            }) { return hit }
        } while CFAbsoluteTimeGetCurrent() < deadline
        return nil
    }

    /// 写入专用：返回 (setReport 是否成功, 设备回显 DPI)。
    func write(_ subId: UInt8, _ address: UInt8, _ params: [UInt8])
        -> (ok: Bool, echo: Int?) {
        var req: [UInt8] = [0x11, 0x01, subId, address] + params
        if req.count < 20 { req += [UInt8](repeating: 0, count: 20 - req.count) }
        responses = []
        let rc = IOHIDDeviceSetReport(dev, kIOHIDReportTypeOutput, 0x11, &req, req.count)
        for _ in 0..<3 { CFRunLoopRunInMode(CFRunLoopMode.defaultMode, 0.25, false) }
        if let hit = responses.first(where: {
            $0.count >= 7 && $0[0] == 0x11 && $0[1] == 0x01 && $0[2] == subId && $0[3] == address
        }) {
            let p = Array(hit[4...])
            if p.count >= 3 { return (rc == kIOReturnSuccess, (Int(p[1]) << 8) | Int(p[2])) }
        }
        return (rc == kIOReturnSuccess, nil)
    }

    func close() {
        IOHIDDeviceUnscheduleFromRunLoop(dev, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDDeviceClose(dev, openOptions)
    }
}

/// 枚举罗技 HID 设备（临时 manager，**用完即关**）。
///
/// 2026-11-30 精简：这段样板以前在文件里抄了 5 遍，其中 2 遍**忘了关 manager**
/// （探测路径与写 DPI 路径），属于真实的资源泄漏 —— 现在只有这一份，漏关不可能再发生。
private func withLogitechHIDDevices<T>(_ body: (Set<IOHIDDevice>) -> T?) -> T? {
    let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    IOHIDManagerSetDeviceMatching(manager, [kIOHIDVendorIDKey: 0x046D] as CFDictionary)
    IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
    defer { IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone)) }
    guard let set = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> else { return nil }
    return body(set)
}

/// 只保留 HID++ 控制接口（usage page 0xFF00）—— 板载档位 / DPI / 名字都走它。
private func hidppControlInterfaces(_ set: Set<IOHIDDevice>) -> [IOHIDDevice] {
    set.filter {
        let page = (IOHIDDeviceGetProperty($0, kIOHIDPrimaryUsagePageKey as CFString) as? NSNumber)?.intValue ?? 0
        return page == 0xFF00
    }
}

/// 设置页可见期间保持的一条非独占长连接，专用线程 + 自己的 runloop 轮询当前 DPI。
/// 只读：整个类里没有任何 SET_SENSOR_DPI / 0x38 报文，也不调用 SeizeDevice。
private final class HIDPPWatchSession {
    private let info: HIDPPProbeInfo
    private let onReading: (Int?) -> Void
    private let lock = NSLock()
    private var cancelled = false
    private var finished = false
    private let done = DispatchSemaphore(value: 0)

    init(info: HIDPPProbeInfo, onReading: @escaping (Int?) -> Void) {
        self.info = info
        self.onReading = onReading
    }

    func start() {
        let t = Thread { [weak self] in
            guard let self else { return }
            self.run()
        }
        t.name = "app.smoose.hidpp.dpi-watch"
        t.start()
    }

    private var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    /// 释放 seize 后再返回，否则 App 自己的写入 / 重新探测会拿到 ExclusiveAccess 失败。
    func stop() {
        lock.lock()
        cancelled = true
        let alreadyFinished = finished
        lock.unlock()
        if !alreadyFinished { _ = done.wait(timeout: .now() + 1.5) }
    }

    private func run() {
        defer {
            lock.lock(); finished = true; lock.unlock()
            done.signal()
        }
        guard let set = withLogitechHIDDevices({ $0 }) else {
            onReading(nil); return
        }
        var target: IOHIDDevice?
        for dev in set {
            let page = (IOHIDDeviceGetProperty(dev, kIOHIDPrimaryUsagePageKey as CFString) as? NSNumber)?.intValue ?? 0
            let devPID = UInt16(truncatingIfNeeded:
                (IOHIDDeviceGetProperty(dev, kIOHIDProductIDKey as CFString) as? NSNumber)?.uint64Value ?? 0)
            if page == 0xFF00, devPID == info.pid { target = dev; break }
        }
        guard let dev = target,
              IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess else {
            onReading(nil); return
        }
        let session = HIDPPSession(dev: dev)
        session.start()
        defer { session.close() }

        // 接收器休眠后头 2~3 个请求会超时（真机 476 / 489 / 313ms），
        // 不预热就会把刚打开页面的头几轮误报成「读取失败」。
        for _ in 0..<HIDPPDPISync.warmupRequests {
            if isCancelled { return }
            _ = session.requestOnce(info.featureIndex, HIDPPDPICommand.getSensorDPI,
                                    [UInt8(truncatingIfNeeded: info.sensor)], timeout: 0.4)
        }

        var failures = 0
        while !isCancelled {
            let resp = session.requestOnce(info.featureIndex, HIDPPDPICommand.getSensorDPI,
                                           [UInt8(truncatingIfNeeded: info.sensor)], timeout: 0.25)
            let value = resp.flatMap { HIDPPDPIParser.parseCurrent(Array($0[4...]))?.current }
            onReading(value)
            failures = value == nil ? failures + 1 : 0
            let pause = failures >= HIDPPDPISync.backoffThreshold
                ? HIDPPDPISync.backoffInterval : HIDPPDPISync.pollInterval
            // 分片 sleep，让 stop() 最多 50ms 就能打断（否则要等满 1.5s 退避）。
            let slices = max(1, Int(pause / 0.05))
            for _ in 0..<slices where !isCancelled {
                Thread.sleep(forTimeInterval: pause / Double(slices))
            }
        }
    }
}

// MARK: - 探测结果

struct HIDPPProbeInfo {
    var pid: UInt16
    var featureIndex: UInt8
    var sensor: Int
    var capability: HIDPPDPIList
    var current: Int
    var defaultDPI: Int
}

enum HIDPPProbeOutcome {
    case success(HIDPPProbeInfo)
    case unsupported(String)
    case noResponse(String)
    case noDevice
}

private enum HIDPPProbe {
    /// 在后台线程完整跑一遍探测。自己枚举设备，避免跨线程传 IOHIDDevice。
    static func run() -> HIDPPProbeOutcome {
        guard let set = withLogitechHIDDevices({ $0 }) else { return .noDevice }
        let candidates = hidppControlInterfaces(set)
        guard !candidates.isEmpty else { return .noDevice }

        var sawUnsupported = false
        var sawDevice = false
        var success: HIDPPProbeInfo?
        var names: [UInt32: String] = [:]
        for dev in candidates {
            let pid = UInt16(truncatingIfNeeded:
                (IOHIDDeviceGetProperty(dev, kIOHIDProductIDKey as CFString) as? NSNumber)?.uint64Value ?? 0)
            let locationID = (IOHIDDeviceGetProperty(dev, "LocationID" as CFString) as? NSNumber)?.uint32Value ?? 0
            guard IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeSeizeDevice)) == kIOReturnSuccess else {
                continue
            }
            sawDevice = true
            let s = HIDPPSession(dev: dev, options: IOOptionBits(kIOHIDOptionsTypeSeizeDevice))
            s.start()
            defer { s.close() }

            // 第一个请求同时起「唤醒接收器」的作用：后面的名字读取不必再各自预热。
            // 特性 ID 由常量表推导，不再手写 [0x22, 0x01]（改一处即可，不会漏）。
            let feat = s.request(0x00, HIDPPDPICommand.getFeature,
                                 [UInt8(HIDPPDPICommand.featureID >> 8),
                                  UInt8(HIDPPDPICommand.featureID & 0xFF)])
            // 顺手读真实鼠标型号（0x0005）。用户反馈游戏页只看到 "USB Receiver"，
            // 系统 Product 字段是接收器写死的，真实型号只有这里能拿到。
            if locationID != 0 {
                switch HIDPPNameReader.readName(session: s, awake: true) {
                case .name(let name):
                    names[locationID] = name
                case .unsupported:
                    HIDPPNameCache.shared.markUnsupported(locationID)
                case .transientError, .noResponse, .openFailed:
                    break   // 交给下面的补读循环按节奏重试
                }
            }
            if success != nil { continue }   // 已找到 DPI 能力，这一步只为补齐名字

            guard let feat, feat.count >= 5 else {
                continue
            }
            let index = feat[4]
            if index == 0 { sawUnsupported = true; continue }   // 该接收器明确不支持

            guard let listResp = s.request(index, HIDPPDPICommand.getSensorDPIList, [0x00]),
                  let list = HIDPPDPIParser.parseList(Array(listResp[4...])) else { continue }
            guard let curResp = s.request(index, HIDPPDPICommand.getSensorDPI, [0x00]),
                  let cur = HIDPPDPIParser.parseCurrent(Array(curResp[4...])) else { continue }

            success = HIDPPProbeInfo(pid: pid, featureIndex: index, sensor: list.sensorIndex,
                                     capability: list, current: cur.current,
                                     defaultDPI: cur.defaultValue)
        }
        if !names.isEmpty { HIDPPNameCache.shared.update(names) }
        if let success {
            return .success(success)
        }
        if sawDevice {
            return sawUnsupported
                ? .unsupported("设备不支持 HID++ 0x2201（Adjustable DPI）特性")
                : .noResponse("设备未响应 HID++ 探测（可能处于休眠或接收器未配对）")
        }
        return .noDevice
    }
}

// MARK: - 接收器 → 真实鼠标型号（2026-11-28）
//
// 需求：游戏页「设备参数（硬件实读）」里罗技接收器那一行显示 "USB Receiver"，
// 用户看不出接的是哪只鼠标。真实型号只在接收器的 HID++ 特性 0x0005 里
// （真机实测读出 "G502 X LIGHTSPEE"）。
//
// 为什么在主探测里顺便读：HID++ 接口同时只能有一条连接稳定收报文，
// 而 DPI 探测本来就以 SeizeDevice 独占打开，读完能力再读名字最省事、也不会打架。
// 结果缓存在 HIDPPNameCache，UI 每秒读缓存，绝不每秒去问硬件（会卡主线程）。

extension Notification.Name {
    /// 真实硬件名缓存更新（2026-11-29 第四十六轮）。
    /// 真实型号是异步补读出来的，读到之后指针页设备行要自动换成真型号。
    /// 定义放在这里（而不是 Model.swift）：N 段 harness 只编译 LogitechHIDPP.swift +
    /// HIDPPProtocol.swift，通知名随文件走才不会漏。
    static let smooseHardwareNamesChanged = Notification.Name("smoose.hardwareNamesChanged")
}

/// 接收器真实型号缓存：key = locationID（与鼠标服务共用），value = 型号。
/// 读失败只“不更新”，绝不覆盖已经读到的好数据；拔光设备才清空。
final class HIDPPNameCache {
    static let shared = HIDPPNameCache()
    private let lock = NSLock()
    private var storage: [UInt32: String] = [:]
    /// 明确不支持 HID++ 0x0005 的接收器：再读也不会有名字，**不要**为它空转重试。
    private var unsupported: Set<UInt32> = []

    var names: [UInt32: String] {
        lock.lock(); defer { lock.unlock() }
        return storage
    }

    /// 已被确认「不支持 0x0005」的接收器位置
    var unsupportedLocations: Set<UInt32> {
        lock.lock(); defer { lock.unlock() }
        return unsupported
    }

    func update(_ fresh: [UInt32: String]) {
        guard !fresh.isEmpty else { return }
        lock.lock()
        for (k, v) in fresh {
            storage[k] = v
            unsupported.remove(k)     // 读到了就不算「不支持」了
        }
        lock.unlock()
        // 通知界面：真实型号可能是异步补读出来的（第四十六轮）。
        // 指针页设备行靠这个通知换成真型号，不用等用户重开设置。
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .smooseHardwareNamesChanged, object: nil)
        }
    }

    /// 记录「这个接收器不支持 0x0005」（真机：PID 0xC548 的接口返回 feature index = 0）
    func markUnsupported(_ locationID: UInt32) {
        lock.lock()
        unsupported.insert(locationID)
        lock.unlock()
    }

    func clear() {
        lock.lock(); storage.removeAll(); unsupported.removeAll(); lock.unlock()
    }
}

enum HIDPPNameReader {
    /// 在一条已经打开的会话上读一次真实型号。
    /// `awake` = true 表示这条会话刚发过别的请求，接收器已经被唤醒，可跳过预热。
    ///
    /// 2026-11-28 真机补充：接收器偶发回 HID++ 错误帧 `10 01 8F 00 08 08 00`
    /// （0x8F = error，末字节 0x08 = Resource Error，常见于 G HUB / Logi Options+
    /// 或上一个会话刚释放、接收器内部资源尚未复位）。这类响应**不是**「不支持」，
    /// 隔几秒重试通常能拿到名字；所以这里最多连试 `transientRetries` 次，
    /// 每次间隔 `transientRetryPause`。
    ///
    /// 2026-11-29：返回值从 `String?` 改成 `HIDPPNameReadResult`，
    /// 让上层能区分「明确不支持」（别再试）与「暂时读不到」（值得稍后再试）。
    fileprivate static func readName(session: HIDPPSession, awake: Bool = false) -> HIDPPNameReadResult {
        let transientRetries = 3
        let transientRetryPause: UInt32 = 1_200_000   // 1.2s，微秒
        var sawTransientError = false
        if !awake {
            for _ in 0..<HIDPPDPISync.warmupRequests {
                _ = session.requestOnce(0x00, HIDPPDeviceName.getFeature, [0x00, 0x05], timeout: 0.35)
            }
        }
        for attempt in 0..<transientRetries {
            guard let feat = session.requestOnce(0x00, HIDPPDeviceName.getFeature,
                                                 [0x00, 0x05], timeout: 0.4) else {
                continue   // 完全无响应 = 休眠，重试没意义，直接退出
            }
            // 错误帧（devIdx 变 0x8F / error flag）：短暂等待后重试，不算失败到底。
            if HIDPPDeviceName.isErrorFrame(feat) {
                sawTransientError = true
                if attempt + 1 < transientRetries {
                    usleep(transientRetryPause)
                    continue
                }
                break
            }
            guard let index = HIDPPDeviceName.featureIndex(feat) else {
                continue   // 报文不合法：当作没响应，等下一轮
            }
            guard index > 0 else {
                return .unsupported   // 明确返回 0 = 不支持，不重试
            }
            _ = session.requestOnce(index, HIDPPDeviceName.getDeviceNameCount, [], timeout: 0.3)
            guard let resp = session.requestOnce(index, HIDPPDeviceName.getDeviceName,
                                                 [0x00], timeout: 0.4) else { continue }
            if let name = HIDPPDeviceName.parse(resp), !HIDPPDeviceName.isGenericName(name) {
                return .name(name)
            }
            // 名字为空 / 串包：重试一次，仍失败就放弃
            if attempt + 1 >= transientRetries { break }
            usleep(transientRetryPause)
        }
        return sawTransientError ? .transientError : .noResponse
    }

    /// 独立补齐缺失的名字（拔插后 / 首次探测时接收器还在睡）。
    /// 用非独占打开，和 App 自己的 DPI 同步长连接可以并存。
    /// 读不到就返回空字典 —— 绝不编造名字。
    ///
    /// 2026-11-29：逐个设备分类后归并（`HIDPPNameBatch.merge`），额外返回：
    ///  · `names`     —— 读到的真实型号
    ///  · `retryable` —— 是否还有「值得再试」的接收器（暂时读不到 / 错误帧 / 打不开）
    /// 明确不支持 0x0005 的接收器会被记进缓存，之后不再为它空转。
    static func readHardwareNames() -> (names: [UInt32: String], retryable: Bool) {
        guard let set = withLogitechHIDDevices({ $0 }) else { return ([:], false) }

        var results: [(locationID: UInt32, result: HIDPPNameReadResult)] = []
        for dev in hidppControlInterfaces(set) {
            let locationID = (IOHIDDeviceGetProperty(dev, "LocationID" as CFString) as? NSNumber)?.uint32Value ?? 0
            guard locationID != 0 else { continue }
            // 设备打不开（被别的进程独占 / 临时 IOKit 错误）也是「暂时读不到」，
            // 不能一 `continue` 就当没事 —— 那会让补读循环提前收工。
            guard IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess else {
                results.append((locationID, .openFailed))
                continue
            }
            let session = HIDPPSession(dev: dev)
            session.start()
            defer { session.close() }
            results.append((locationID, readName(session: session)))
        }
        let merged = HIDPPNameBatch.merge(results)
        for loc in merged.unsupported { HIDPPNameCache.shared.markUnsupported(loc) }
        return (merged.names, merged.retryable)
    }
}


private enum HIDPPWrite {
    /// 在后台线程执行「写入 → 回显 → 读回」，返回纯函数判定结果。
    static func run(pid: UInt16, featureIndex: UInt8, sensor: Int, target: Int)
        -> (verdict: HIDPPDPIWriteVerdict, current: Int?) {
        guard let set = withLogitechHIDDevices({ $0 }) else {
            return (.setReportFailed, nil)
        }
        for dev in hidppControlInterfaces(set) {
            let devPID = UInt16(truncatingIfNeeded:
                (IOHIDDeviceGetProperty(dev, kIOHIDProductIDKey as CFString) as? NSNumber)?.uint64Value ?? 0)
            guard devPID == pid,
                  IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeSeizeDevice)) == kIOReturnSuccess else { continue }
            let s = HIDPPSession(dev: dev, options: IOOptionBits(kIOHIDOptionsTypeSeizeDevice))
            s.start()
            defer { s.close() }

            let req = HIDPPDPIParser.setRequest(featureIndex: featureIndex, sensor: sensor, dpi: target)
            // setRequest 前 4 字节是 reportID/devIdx/subId/address，后面才是 parameters
            let params = Array(req[4...])
            let w = s.write(featureIndex, HIDPPDPICommand.setSensorDPI, params)
            var readBack: Int?
            if let curResp = s.request(featureIndex, HIDPPDPICommand.getSensorDPI, [UInt8(truncatingIfNeeded: sensor)]) {
                readBack = HIDPPDPIParser.parseCurrent(Array(curResp[4...]))?.current
            }
            return (HIDPPDPIWrite.verdict(setReportOK: w.ok, echo: w.echo,
                                          readBack: readBack, target: target), readBack)
        }
        return (.setReportFailed, nil)
    }
}

// MARK: - 对外控制器

public enum DPIProbeState: Equatable {
    case idle
    case probing
    case ready(HIDPPDPIList, current: Int, defaultDPI: Int)
    case unsupported(String)
    case failed(String)

    public var capability: HIDPPDPIList? {
        if case .ready(let l, _, _) = self { return l }
        return nil
    }
}

public final class LogitechHIDPP: ObservableObject {
    public static let shared = LogitechHIDPP()

    public struct LogiDevice: Identifiable, Equatable {
        public let id: String
        public let name: String
        public let isReceiver: Bool
        /// 0 / 空 = 尚未读到真实值，绝不填假档位
        public var currentDPI: Int = 0
        public var supportedDPIs: [Int] = []
    }

    @Published public private(set) var isConnected: Bool = false
    @Published public private(set) var devices: [LogiDevice] = []
    @Published public private(set) var statusMessage: String = "未连接罗技设备"
    @Published public private(set) var probeState: DPIProbeState = .idle
    @Published public private(set) var selectableDPIs: [Int] = []
    @Published public private(set) var currentDPI: Int = 0
    @Published public private(set) var isWatching: Bool = false
    @Published public private(set) var syncStatus: String = HIDPPDPISync.badge(watching: false)

    private var hidManager: IOHIDManager?
    /// 设备插拔回调（IOHIDManager 事件驱动，替代原来的 5 秒全量轮询）。
    private var matchCallback: IOHIDDeviceCallback?
    private var removalCallback: IOHIDDeviceCallback?
    private let queue = DispatchQueue(label: "app.smoose.hidpp", qos: .userInitiated)
    private var probing = false
    private var probeGeneration = 0
    private var probeInfo: HIDPPProbeInfo?
    /// 当前探测到的 DPI 能力（0x2201）。板载 DPI 编辑**必须**拿它校验：
    /// 读不到就拒绝写入 —— 板载是写进闪存的，不像输入框可以撤销。
    public var dpiCapability: HIDPPDPIList? { probeInfo?.capability }

    // 自动同步：窗口 + 本页都可见才开连接。刻意**不看 App 是否前台**——
    // 硬件 DPI 快捷键恰恰是在 Smoose 不是前台时按的，失活就停等于永远同步不上。
    // 连接用 None 非独占打开，不会挡住 Logi Options+ / Solaar。
    private var windowVisible = false
    private var dpiPageVisible = false
    private var isWriting = false
    /// 正在后台补读真实型号：期间要让出连接，读完再恢复 DPI 同步。
    private var isReadingNames = false
    /// 补读的重试节奏（快速 6 次 → 慢速 30 次 × 60 秒）。
    private var nameRetry = HIDPPNameRetry()
    /// 已经排了下一次补读，避免定时器与插拔回调叠出并发读。
    private var nameRefreshScheduled = false
    private var watchSession: HIDPPWatchSession?
    private var syncGeneration = 0
    private var syncFailures = 0

    private static let logitechVendorID = 0x046D

    public init() { setupManager() }

    private func setupManager() {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let match: [String: Any] = [kIOHIDVendorIDKey: Self.logitechVendorID]
        IOHIDManagerSetDeviceMatching(manager, match as CFDictionary)
        IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        self.hidManager = manager

        scan()
        let box = Unmanaged.passRetained(self).toOpaque()
        // IOHIDDeviceCallback 是 4 参 (context, result, device, sender)。
        matchCallback = { ctx, _, _, _ in
            guard let ctx else { return }
            Unmanaged<LogitechHIDPP>.fromOpaque(ctx).takeUnretainedValue().scan()
        }
        removalCallback = { ctx, _, _, _ in
            guard let ctx else { return }
            Unmanaged<LogitechHIDPP>.fromOpaque(ctx).takeUnretainedValue().scan()
        }
        IOHIDManagerRegisterDeviceMatchingCallback(manager, matchCallback!, box)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, removalCallback!, box)
    }

    public func scan() {
        guard let manager = hidManager,
              let set = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>, !set.isEmpty else {
            DispatchQueue.main.async {
                self.isConnected = false
                self.devices = []
                self.probeInfo = nil
                self.probeState = .idle
                self.selectableDPIs = []
                self.currentDPI = 0
                self.statusMessage = "未发现罗技外设"
                // 罗技设备全拔了：接收器型号缓存也一并清掉，免得对插到同一 USB 口的新鼠标撒谎。
                HIDPPNameCache.shared.clear()
                self.nameRetry.reset()
                self.nameRefreshScheduled = false
                self.updateWatch()   // 设备拔了就立刻释放 seize
            }
            return
        }

        var foundDevices: [LogiDevice] = []
        var hasReceiver = false
        for dev in set {
            let prod = (IOHIDDeviceGetProperty(dev, kIOHIDProductKey as CFString) as? String) ?? "Logitech Device"
            let page = (IOHIDDeviceGetProperty(dev, kIOHIDPrimaryUsagePageKey as CFString) as? NSNumber)?.intValue ?? 0
            if page == 0xFF00 { hasReceiver = true }
            let item = LogiDevice(id: "\(dev.hashValue)", name: prod,
                                  isReceiver: prod.localizedCaseInsensitiveContains("Receiver"))
            if !foundDevices.contains(where: { $0.name == prod }) { foundDevices.append(item) }
        }

        DispatchQueue.main.async {
            self.devices = foundDevices
            self.isConnected = !foundDevices.isEmpty
            // 插拔过就重置补读节奏，新接收器才有机会再读名字。
            self.nameRetry.reset()
            // 不再凭 usagePage 就宣称「支持 HID++ 2.0」——是否支持由真实探测决定。
            self.statusMessage = hasReceiver
                ? "发现罗技 USB Receiver，正在探测 HID++ DPI 能力…"
                : "已连接罗技设备，正在探测 HID++ DPI 能力…"
            self.probeIfNeeded()
        }
    }

    /// 手动刷新入口（UI「刷新」按钮）。
    public func refresh() {
        probeGeneration += 1      // 作废仍在跑的旧探测，避免旧结果覆盖新状态
        probing = false
        probeInfo = nil
        probeState = .idle
        // 重新探测要自己 seize 设备，必须先释放同步长连接，否则 ExclusiveAccess 失败。
        updateWatch()
        scan()
        probeIfNeeded()
    }

    private func probeIfNeeded() {
        guard isConnected, !probing, probeInfo == nil else { return }
        probing = true
        probeGeneration += 1
        let generation = probeGeneration
        probeState = .probing
        statusMessage = "正在向设备查询 HID++ DPI 能力…"
        queue.async { [weak self] in
            let outcome = HIDPPProbe.run()
            DispatchQueue.main.async {
                guard let self, generation == self.probeGeneration else { return }
                self.probing = false
                self.apply(outcome)
            }
        }
    }

    private func apply(_ outcome: HIDPPProbeOutcome) {
        switch outcome {
        case .success(let info):
            probeInfo = info
            adoptCurrentDPI(info.current, info: info)
            statusMessage = "HID++ 0x2201 已探测：\(info.capability.min)–\(info.capability.max) DPI"
                + "（步进 \(info.capability.step ?? 0)），当前 \(info.current) DPI"
        case .unsupported(let why):
            probeInfo = nil
            probeState = .unsupported(why)
            selectableDPIs = []
            currentDPI = 0
            statusMessage = why + "；不显示档位，也不下发写入"
        case .noResponse(let why):
            probeInfo = nil
            probeState = .failed(why)
            selectableDPIs = []
            currentDPI = 0
            statusMessage = why + "；可点「刷新」重试"
        case .noDevice:
            probeInfo = nil
            probeState = .idle
            selectableDPIs = []
            currentDPI = 0
            statusMessage = "未发现 HID++ 接口（0xFF00）"
        }
        // 探测成功且页面可见 → 起同步；探测失败 → 释放已有连接。
        updateWatch()
        // 名字可能因为接收器刚醒 / 刚插拔还没读到，补一轮。
        refreshMissingNamesIfNeeded()
    }

    // MARK: - 真实型号补齐

    /// 当前还缺名字的接收器数量（按 0xFF00 控制接口的 LocationID 统计）。
    /// 只看控制接口：只有它才对应一只真实的无线鼠标。
    /// 已被确认「不支持 0x0005」的接收器不计入 —— 再读也不会有名字。
    private func missingNameReceiverCount() -> Int {
        guard let manager = hidManager,
              let set = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> else { return 0 }
        let cached = HIDPPNameCache.shared.names
        let unsupported = HIDPPNameCache.shared.unsupportedLocations
        var missing = 0
        for dev in set {
            let page = (IOHIDDeviceGetProperty(dev, kIOHIDPrimaryUsagePageKey as CFString) as? NSNumber)?.intValue ?? 0
            guard page == 0xFF00 else { continue }
            let loc = (IOHIDDeviceGetProperty(dev, "LocationID" as CFString) as? NSNumber)?.uint32Value ?? 0
            guard loc != 0 else { continue }
            if unsupported.contains(loc) { continue }
            if cached[loc] == nil { missing += 1 }
        }
        return missing
    }

    /// 有接收器还没读到名字时，后台补一轮；读不到就按节奏重试：
    /// 快速阶段每 3 秒一次、最多 6 次；仍失败转入慢速阶段，每 60 秒一次、最多 30 次（30 分钟），
    /// 覆盖「接收器从 HID++ Resource Error 自行恢复」这一真机现象（第四十四轮实测）。
    /// 明确不支持 0x0005 的接收器不再重试（记进缓存）。
    /// 读的时候先让出 DPI 长连接（与写入同一套门禁），避免两条会话互抢报文。
    private func refreshMissingNamesIfNeeded() {
        guard !isReadingNames, !nameRefreshScheduled else { return }
        guard missingNameReceiverCount() > 0 else {
            nameRetry.reset()
            return
        }
        nameRefreshScheduled = true
        isReadingNames = true
        updateWatch()
        queue.async { [weak self] in
            let result = HIDPPNameReader.readHardwareNames()
            DispatchQueue.main.async {
                guard let self else { return }
                HIDPPNameCache.shared.update(result.names)
                self.isReadingNames = false
                self.nameRefreshScheduled = false
                self.updateWatch()
                guard result.names.isEmpty else {
                    self.nameRetry.reset()     // 读到了，下一轮从头再来
                    return
                }
                // 全是「明确不支持」的接收器 → 没什么可等，放弃。
                guard result.retryable else { return }
                guard let delay = self.nameRetry.nextDelay() else { return }   // 预算用完，放弃
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    self?.refreshMissingNamesIfNeeded()
                }
            }
        }
    }

    /// 只有通过真实探测拿到能力才允许写入；写入后必须读回确认。
    public func setDPI(_ targetDPI: Int) {
        guard let info = probeInfo else {
            statusMessage = "未探测到 HID++ DPI 能力，拒绝下发写入"
            return
        }
        guard targetDPI >= info.capability.min && targetDPI <= info.capability.max else {
            statusMessage = "目标 DPI 超出设备回报范围 \(info.capability.min)–\(info.capability.max)"
            return
        }
        // 写入要自己 seize 设备：先释放同步长连接，否则 ExclusiveAccess 直接失败。
        isWriting = true
        updateWatch()
        statusMessage = "正在写入 \(targetDPI) DPI…"
        queue.async { [weak self] in
            let result = HIDPPWrite.run(pid: info.pid, featureIndex: info.featureIndex,
                                        sensor: info.sensor, target: targetDPI)
            DispatchQueue.main.async {
                guard let self else { return }
                self.isWriting = false
                if result.verdict.ok {
                    self.adoptCurrentDPI(targetDPI, info: info)
                    self.statusMessage = "已应用硬件 DPI: \(targetDPI)（读回确认）"
                } else {
                    // 失败绝不更新 currentDPI，也不说「已应用」。
                    self.statusMessage = "写入失败：\(result.verdict.reason)"
                }
                self.syncFailures = 0
                self.updateWatch()   // 写入结束后恢复同步
            }
        }
    }

    // MARK: - 硬件 DPI 自动同步（对外只有「开/关可见性」，没有下发写入的入口）

    public func setSettingsVisible(_ visible: Bool) {
        windowVisible = visible
        updateWatch()
    }

    public func setDPIPageVisible(_ visible: Bool) {
        dpiPageVisible = visible
        updateWatch()
    }

    /// 门禁：设置窗口可见 + 指针页可见 + 没有正在写入 + 已拿到能力。
    /// 不含「App 是否前台」：用户按鼠标 DPI 键时 Smoose 通常不是前台。
    /// 条件不成立立刻关掉连接，让 App 自己的写入/探测能拿到独占访问。
    private func updateWatch() {
        let want = windowVisible && dpiPageVisible && !isWriting && !isReadingNames && probeInfo != nil
        if want {
            guard watchSession == nil, let info = probeInfo else { return }
            syncGeneration += 1
            let generation = syncGeneration
            let session = HIDPPWatchSession(info: info) { [weak self] reading in
                DispatchQueue.main.async { [weak self] in
                    guard let self, generation == self.syncGeneration else { return }
                    self.handleSyncReading(reading)
                }
            }
            watchSession = session
            isWatching = true
            syncStatus = HIDPPDPISync.badge(watching: true)
            syncFailures = 0
            session.start()
        } else if let session = watchSession {
            syncGeneration += 1        // 作废在途回调，避免旧会话覆盖新状态
            watchSession = nil
            isWatching = false
            syncStatus = HIDPPDPISync.badge(watching: false)
            session.stop()
        }
    }

    /// 只更新「显示状态」，绝不调用 setDPI / 下发 0x38 报文。
    private func handleSyncReading(_ reading: Int?) {
        guard let info = probeInfo else { return }
        let outcome = HIDPPDPISync.outcome(baseline: currentDPI, observed: reading,
                                           capability: info.capability, writing: isWriting)
        switch outcome {
        case .hardwareChanged(let dpi):
            adoptCurrentDPI(dpi, info: info)
            syncFailures = 0
            statusMessage = HIDPPDPISync.hardwareStatus(dpi)
        case .readFailed:
            syncFailures += 1
            if syncFailures >= HIDPPDPISync.backoffThreshold {
                statusMessage = HIDPPDPISync.failureStatus(failures: syncFailures, kept: currentDPI)
            }
        case .outOfRange(let dpi):
            statusMessage = HIDPPDPISync.outOfRangeStatus(dpi, min: info.capability.min,
                                                          max: info.capability.max)
        case .noChange:
            syncFailures = 0
        case .ignoredWhileWriting:
            break
        }
    }

    /// 统一维护 currentDPI / probeState / 可选档位 / 设备列表，避免几处状态不同步。
    /// 当前值不在设备具体档位里时 selectableDPIs 会把它加进去，Picker 选中项才有效。
    private func adoptCurrentDPI(_ dpi: Int, info: HIDPPProbeInfo) {
        currentDPI = dpi
        probeState = .ready(info.capability, current: dpi, defaultDPI: info.defaultDPI)
        selectableDPIs = HIDPPDPIParser.selectableDPIs(info.capability, current: dpi)
        for i in 0..<devices.count {
            devices[i].currentDPI = dpi
            devices[i].supportedDPIs = selectableDPIs
        }
    }
}

// MARK: - 板载内存档位（Onboard Profiles，特性 0x8100）
//
// 2026-11-29 真机取证见 Sources/HIDPPProtocol.swift 顶部注释。
// 这里只做「怎么把报文发出去」，内容的解析/序列化都在协议层（纯逻辑，可离线断言）。
//
// 报文要点：
//   · 特性下标要用 FEATURE_SET（0x0001）的 fn 0x10 枚举拿 —— root 报文头都一样，
//     迟到的旧响应会被误认成新响应（探针踩过）；带特性下标的报文不会认错。
//   · devIdx 固定 0x01：接收器的 0xFF00 接口上，devIdx=0 是接收器本体、devIdx=1 是配对的鼠标。
//     板载内存存在鼠标里，所以一律走 devIdx=1。
//   · 写扇区三步：fn 0x60（开写，带扇区号与长度）→ fn 0x70（写 16 字节一块）→ fn 0x80（提交）。
//   · 写完必须读回逐字节比对 —— 写硬件没有「看起来成功了」。
enum HIDPPOnboard {
    static let featureID: UInt16 = 0x8100

    /// 一个档位的摘要（界面用）。
    struct ProfileSummary: Identifiable, Equatable {
        var id: Int { sector }
        let sector: Int
        let enabled: Bool
        let name: String
        let dpiValues: [Int]
        let reportRateIndex: UInt8
        let buttons: [HIDPPOnboardAction]
        let gbuttons: [HIDPPOnboardAction]
    }

    /// 板载内存总览。
    struct Overview: Equatable {
        let onboardEnabled: Bool
        let activeProfile: Int
        let count: Int
        let buttonCount: Int
        let gbuttonCount: Int
        let sectorSize: Int
        let profiles: [ProfileSummary]
        /// 各档位的原始扇区字节（sector → 255 字节）。
        /// 总览里已经把扇区读出来了，界面直接用这份底稿，
        /// 不要再为每个档位重开一次会话重读一遍（慢，而且白白多开 5 次 IOHID 会话）。
        let rawSectors: [Int: [UInt8]]
    }

    enum WriteVerdict: Equatable {
        case verified
        case unsupported
        case writeFailed
        case readBackMismatch
        case checksumInvalid

        var ok: Bool { self == .verified }

        var reason: String {
            switch self {
            case .verified: return "写入并读回校验通过"
            case .unsupported: return "该鼠标不支持板载档位（0x8100）"
            case .writeFailed: return "设备没有接受写入"
            case .readBackMismatch: return "读回内容与写入不一致"
            case .checksumInvalid: return "读回的 CRC 校验不通过"
            }
        }
    }

    /// 找到「配对的鼠标」那条 HID++ 通道并执行一段操作。
    /// 全程非独占打开（与 App 自己的 DPI 长连接可以并存）。
    fileprivate static func withMouseSession<T>(_ body: (HIDPPSession, IOHIDDevice) -> T?) -> T? {
        guard let set = withLogitechHIDDevices({ $0 }) else { return nil }
        for dev in hidppControlInterfaces(set) {
            guard IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess else { continue }
            let session = HIDPPSession(dev: dev)
            session.start()
            defer { session.close() }
            // 鼠标睡着时不会应答：先暖醒它（与名字补读同一套路）。
            for _ in 0..<4 {
                _ = session.requestOnce(0x00, 0x00, [0x00, 0x05], timeout: 0.3)
                usleep(120_000)
            }
            if let result = body(session, dev) { return result }
        }
        return nil
    }

    /// 用 FEATURE_SET 枚举出指定特性的下标（特性不存在返回 nil）。
    ///
    /// 根报文（getFeature）会认错迟到的旧响应，所以这里不靠它判断，
    /// 而是靠后续**带特性下标**的枚举结果是否合理来判断：拿到一个能枚举出
    /// 合理特性表的下标才算数。
    fileprivate static func featureIndex(of featureID: UInt16, session: HIDPPSession) -> UInt8? {
        for _ in 0..<5 {
            guard let fsResp = session.requestOnce(0x00, 0x00, [0x00, 0x01], timeout: 0.4),
                  fsResp.count >= 5 else { usleep(200_000); continue }
            let fsIndex = fsResp[4]
            guard fsIndex > 0 else { usleep(200_000); continue }
            guard let countResp = session.requestOnce(fsIndex, 0x00, [], timeout: 0.4),
                  countResp.count >= 5 else { usleep(200_000); continue }
            let count = Int(countResp[4])
            guard count > 0, count < 64 else { usleep(200_000); continue }
            var found: UInt8?
            for i in 0..<count {
                guard let r = session.requestOnce(fsIndex, 0x10, [UInt8(i)], timeout: 0.4),
                      r.count >= 6 else { continue }
                let id = (UInt16(r[4]) << 8) | UInt16(r[5])
                if id == featureID { found = UInt8(i); break }
            }
            if let found { return found }
            usleep(200_000)
        }
        return nil
    }

    /// 读板载内存总览（档位列表 + 每个档位的按键动作）。
    static func readOverview() -> Overview? {
        withMouseSession { session, _ in
            guard let feature = featureIndex(of: featureID, session: session) else { return nil }
            guard let info = session.requestOnce(feature, 0x00, [], timeout: 0.5),
                  info.count >= 14 else { return nil }
            let body = Array(info.dropFirst(4))
            let count = Int(body[3])
            let buttons = Int(body[5])
            let sectorSize = (Int(body[7]) << 8) | Int(body[8])
            let shift = body[9]
            let gbuttons = (shift & 0x3) == 0x2 ? buttons : 0
            let enabled = session.requestOnce(feature, 0x20, [], timeout: 0.4).map { $0.count >= 5 ? $0[4] == 0x01 : false } ?? false
            let activeRaw = session.requestOnce(feature, 0x40, [], timeout: 0.4)
            let active = activeRaw.flatMap { $0.count >= 6 ? (Int($0[4]) << 8) | Int($0[5]) : nil } ?? 0
            // profile 头：fn 0x50，参数 [page, 0, 0, offset]，offset 每条 +4 字节
            var headers: [(sector: Int, enabled: Bool)] = []
            var page: UInt8 = 0x00
            var chunk = session.requestOnce(feature, 0x50, [0x00, 0x00, 0x00, 0x00], timeout: 0.5)
            if let c = chunk, c.count >= 8 {
                let head = Array(c.dropFirst(4).prefix(4))
                if head == [0x00, 0x00, 0x00, 0x00] || head == [0xFF, 0xFF, 0xFF, 0xFF] {
                    page = 0x01
                    chunk = session.requestOnce(feature, 0x50, [0x01, 0x00, 0x00, 0x00], timeout: 0.5)
                }
            }
            var offset = 0
            var guardCount = 0
            while let c = chunk, c.count >= 7, guardCount < 32 {
                let b = Array(c.dropFirst(4))
                if b[0] == 0xFF && b[1] == 0xFF { break }
                guardCount += 1
                headers.append((sector: (Int(b[0]) << 8) | Int(b[1]), enabled: b[2] == 0x01))
                offset += 4
                chunk = session.requestOnce(feature, 0x50, [page, 0x00, 0x00, UInt8(offset & 0xFF)], timeout: 0.5)
            }
            var summaries: [ProfileSummary] = []
            var rawSectors: [Int: [UInt8]] = [:]
            for header in headers {
                guard let bytes = readSector(session: session, feature: feature,
                                            sector: header.sector, size: sectorSize),
                      bytes.count == sectorSize else { continue }
                rawSectors[header.sector] = bytes
                let profile = HIDPPOnboardProfile(raw: bytes, buttonCount: buttons)
                summaries.append(ProfileSummary(
                    sector: header.sector,
                    enabled: header.enabled,
                    name: profile.name,
                    dpiValues: profile.dpiValues,
                    reportRateIndex: profile.reportRateIndex,
                    buttons: profile.buttons,
                    gbuttons: profile.gbuttons))
            }
            return Overview(onboardEnabled: enabled,
                            activeProfile: active,
                            count: count,
                            buttonCount: buttons,
                            gbuttonCount: gbuttons,
                            sectorSize: sectorSize,
                            profiles: summaries,
                            rawSectors: rawSectors)
        }
    }

    /// 读一个扇区的原始字节。
    fileprivate static func readSector(session: HIDPPSession, feature: UInt8, sector: Int, size: Int) -> [UInt8]? {
        var bytes: [UInt8] = []
        var offset = 0
        while offset < size - 15 {
            guard let chunk = session.requestOnce(feature, 0x50,
                                                  [UInt8((sector >> 8) & 0xFF), UInt8(sector & 0xFF),
                                                   UInt8((offset >> 8) & 0xFF), UInt8(offset & 0xFF)],
                                                  timeout: 0.5) else { return nil }
            let body = Array(chunk.dropFirst(4))
            guard !body.isEmpty else { return nil }
            bytes += body
            offset += 16
        }
        guard let chunk = session.requestOnce(feature, 0x50,
                                              [UInt8((sector >> 8) & 0xFF), UInt8(sector & 0xFF),
                                               UInt8(((size - 16) >> 8) & 0xFF), UInt8((size - 16) & 0xFF)],
                                              timeout: 0.5) else { return nil }
        let body = Array(chunk.dropFirst(4))
        bytes += body.dropFirst(16 + offset - size)
        // 读回来的内容必须通过可信性校验（CRC 自洽或是空扇区）才返回：
        // 非独占通道会被 G HUB / Logi Options+ 的并发读取串扰，
        // 拿脏数据去显示、或写回鼠标都是事故（第四十七轮实测踩到）。
        guard HIDPPOnboardSectorTrust.isPlausible(bytes) else { return nil }
        return bytes
    }

    /// 写一个扇区，并读回逐字节校验。
    fileprivate static func writeSector(session: HIDPPSession, feature: UInt8,
                            sector: Int, bytes: [UInt8]) -> WriteVerdict {
        guard !bytes.isEmpty else { return .writeFailed }
        let len = bytes.count
        let begin = session.requestOnce(feature, 0x60,
                                        [UInt8((sector >> 8) & 0xFF), UInt8(sector & 0xFF),
                                         0x00, 0x00, UInt8((len >> 8) & 0xFF), UInt8(len & 0xFF)],
                                        timeout: 0.5)
        guard let begin, begin.count >= 5 else { return .writeFailed }
        var offset = 0
        while offset < len - 1 {
            let chunk = Array(bytes[offset..<min(offset + 16, len)])
            guard session.requestOnce(feature, 0x70, chunk, timeout: 0.5) != nil else { return .writeFailed }
            offset += 16
        }
        guard session.requestOnce(feature, 0x80, [], timeout: 0.5) != nil else { return .writeFailed }
        guard let readBack = readSector(session: session, feature: feature, sector: sector, size: len),
              readBack.count == len else { return .readBackMismatch }
        if readBack != bytes { return .readBackMismatch }
        let profile = HIDPPOnboardProfile(raw: readBack, buttonCount: 16)
        return profile.checksumValid ? .verified : .checksumInvalid
    }

    /// 对外入口：把一个档位的新内容写进设备并读回校验。
    static func writeProfile(sector: Int, profile: HIDPPOnboardProfile) -> WriteVerdict? {
        var payload = profile
        payload.refreshChecksum()
        let bytes = payload.raw
        return withMouseSession { (session, _) -> WriteVerdict? in
            guard let feature = featureIndex(of: featureID, session: session) else { return .unsupported }
            return writeSector(session: session, feature: feature, sector: sector, bytes: bytes)
        }
    }

    /// 写一个**宏扇区**（6..15）并读回校验。
    /// 宏扇区与档位扇区用同一套三步写，只是内容格式不同（宏是 3 字节项序列）。
    static func writeMacro(sector: Int, macro: HIDPPOnboardMacro) -> WriteVerdict? {
        let bytes = macro.encoded()
        return withMouseSession { (session, _) -> WriteVerdict? in
            guard let feature = featureIndex(of: featureID, session: session) else { return .unsupported }
            return writeSector(session: session, feature: feature, sector: sector, bytes: bytes)
        }
    }

    /// 对外入口：读某个扇区的原始字节（界面编辑时先取原始内容再改）。
    static func readProfileBytes(sector: Int) -> [UInt8]? {
        withMouseSession { session, _ in
            guard let feature = featureIndex(of: featureID, session: session) else { return nil }
            return readSector(session: session, feature: feature, sector: sector, size: HIDPPOnboardProfile.sectorSize)
        }
    }
}

// MARK: - 板载档位编辑（界面模型）
//
// 写入硬件的三条纪律（这一段是本轮最重要的约束，别绕过）：
//   ① 写之前先把该扇区的**原始字节**备份到磁盘，用户随时能还原；
//   ② 写完必须读回逐字节比对 + CRC 校验，不一致就如实报错（没有「看起来成功了」）；
//   ③ 任何写入都必须由用户显式点「写入到鼠标」触发，不自动下发。
enum HIDPPOnboardLayer: Int, CaseIterable, Identifiable {
    case normal = 0
    case gshift = 1
    var id: Int { rawValue }
    var label: String { self == .normal ? "常规层" : "G-Shift 层" }
}

final class OnboardProfilesModel: ObservableObject {
    static let shared = OnboardProfilesModel()

    @Published private(set) var overview: HIDPPOnboard.Overview?
    @Published private(set) var draft: HIDPPOnboardProfile?
    @Published private(set) var statusText = "尚未读取板载档位"
    @Published private(set) var busy = false
    /// 编辑哪一层：常规层 / G-Shift 层
    @Published var layer: HIDPPOnboardLayer = .normal {
        didSet { refreshDraft() }
    }
    @Published private(set) var selectedSector: Int = 0

    private var drafts: [Int: HIDPPOnboardProfile] = [:]
    /// 从设备读到的原始字节（用来判断「改了但还没写进去」）。
    private var originals: [Int: [UInt8]] = [:]
    /// 当前档位里「改了但还没写进鼠标」的改动数量（按键 + DPI 档位 + 名字）。
    @Published private(set) var pendingChangeCount = 0
    /// 只在「草稿换了来源」时自增：切档位 / 重新读取 / 写回后刷新。
    /// 界面用它决定何时重新灌输入框的值 —— 直接监听草稿内容会把用户**正在输入**的文本覆盖掉。
    @Published private(set) var draftGeneration = 0

    /// 读取板载内存（后台线程，不卡界面）。
    func load() {
        guard !busy else { return }
        busy = true
        statusText = "正在读取板载档位…"
        DispatchQueue.global(qos: .userInitiated).async {
            let result = HIDPPOnboard.readOverview()
            DispatchQueue.main.async {
                self.busy = false
                guard let overview = result else {
                    self.statusText = "读不到板载档位（鼠标可能没醒，或不支持 0x8100）"
                    return
                }
                self.overview = overview
                self.statusText = "板上模式：\(overview.onboardEnabled ? "启用（鼠标按板载配置走）" : "关闭（由主机控制）")"
                    + " · 当前档位 \(overview.activeProfile) · 共 \(overview.count) 个"
                // 把每个档位的原始字节取回来做编辑底稿（写回时只改动的字节）。
                var loaded: [Int: HIDPPOnboardProfile] = [:]
                self.originals.removeAll()      // 先清掉旧档位的原始字节，别把新读的在下面冲掉
                for profile in overview.profiles {
                    // 总览里已经把扇区读出来了，直接用；读不到才单独再读一次。
                    let bytes = overview.rawSectors[profile.sector]
                        ?? HIDPPOnboard.readProfileBytes(sector: profile.sector)
                    if let bytes {
                        loaded[profile.sector] = HIDPPOnboardProfile(raw: bytes,
                                                                    buttonCount: overview.buttonCount)
                        self.originals[profile.sector] = bytes
                    }
                }
                self.drafts = loaded
                if !overview.profiles.contains(where: { $0.sector == self.selectedSector }),
                   let first = overview.profiles.first {
                    self.selectedSector = first.sector
                }
                self.refreshDraft()
                // 把「被档位引用到的宏扇区」内容读进缓存：分配新宏时能复用内容相同的那个
                // （宏区只有 10 个扇区且全设备共享，不能一个动作占一个）。
                self.refreshKnownMacros()
                // 重新读取 = 放弃未写入的改动，待写入计数必须跟着归零
                // （以前这里不重算，「重新读取板载档位」之后橙色提示还挂着 —— 2026-11-30 真机复现）。
                self.refreshPending()
            }
        }
    }

    /// 切换正在编辑的档位。
    func select(sector: Int) {
        selectedSector = sector
        refreshDraft()
    }

    /// 当前档位某个按键的动作（读底稿，底稿缺失时回退到总览里的摘要）。
    func action(forButton index: Int) -> HIDPPOnboardAction? {
        if let draft {
            return layer == .normal ? (draft.buttons.indices.contains(index) ? draft.buttons[index] : nil)
                                  : (draft.gbuttons.indices.contains(index) ? draft.gbuttons[index] : nil)
        }
        guard let overview, let profile = overview.profiles.first(where: { $0.sector == selectedSector }) else { return nil }
        return layer == .normal ? (profile.buttons.indices.contains(index) ? profile.buttons[index] : nil)
                              : (profile.gbuttons.indices.contains(index) ? profile.gbuttons[index] : nil)
    }

    /// 板载档位编辑器窗口是否打开（入口按钮与编辑器共用这一份状态）。
    @Published var showEditor = false
    /// 复制的按键动作（「复制这个动作 → 粘贴到另一个按键」，2026-11-29 第四十九轮）。
    @Published private(set) var copiedAction: HIDPPOnboardAction?
    @Published private(set) var copyNote: String = ""

    /// 复制某个按键当前的动作。
    func copyAction(fromButton index: Int) {
        guard let action = action(forButton: index) else {
            copyNote = "这个按键还没有动作"
            return
        }
        copiedAction = action
        copyNote = "已复制：\(action.label)"
    }

    /// 把复制的动作贴到某个按键（只改底稿，不写硬件）。
    func pasteAction(toButton index: Int) {
        guard let copied = copiedAction else {
            copyNote = "还没复制过动作"
            return
        }
        setAction(copied, forButton: index)
        copyNote = "已粘贴：\(copied.label)"
    }

    /// 用户输入的宏内容（例如 "135790"）。
    @Published var macroText: String = ""
    /// 待写入的宏（写盘用）：扇区号 → 宏内容。
    ///
    /// 2026-11-30 修正：这里以前是**单个**（`pendingMacro`），
    /// 于是「给两个按键分别挂宏」时第二个会把第一个顶掉 —— 第一个宏**永远不会被写进设备**。
    private var pendingMacros: [Int: HIDPPOnboardMacro] = [:]
    /// 已知内容的宏扇区（扇区号 → 宏）：从设备读过的 + 本次改过的。
    /// 分配扇区时用它**复用**内容相同的宏（宏区只有 6..15 共 10 个，是全设备共享的）。
    private var knownMacros: [Int: HIDPPOnboardMacro] = [:]
    /// 上一次解析宏的结果（用于界面提示认不出的字符）。
    /// setter 公开：视图层的剪贴板按钮也要写它。
    @Published var macroNote: String = ""

    /// 把「宏输入框」里的内容变成宏，并挂到某个按键上（只改底稿，不写硬件）。
    /// - Returns: 是否成功（认不出的字符会写进 macroNote）。
    @discardableResult
    func assignMacro(toButton index: Int) -> Bool {
        let text = macroText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            macroNote = "先在上面填要按的键，例如 135790"
            return false
        }
        let parsed = HIDPPOnboardMacro.fromText(text)
        guard !parsed.macro.items.isEmpty else {
            macroNote = "没认出可用的按键"
            return false
        }
        var note = "宏：\(parsed.macro.items.count) 个动作"
        if !parsed.skipped.isEmpty {
            note += "（跳过认不出的字符：\(String(parsed.skipped))）"
        }
        macroNote = note
        return assign(macro: parsed.macro, toButton: index, note: note)
    }

    /// 把一个**板载宏型系统快捷键**（复制 / 粘贴 / 剪切 …）挂到某个按键上。
    ///
    /// 为什么不用直设快捷键（`80 02`）：真机实测（G502 X）直设的那条路**固件不执行**
    /// （写得进、读得回、按了没反应）；做成宏固件才执行。
    @discardableResult
    func assignShortcut(toButton index: Int, modifiers: UInt8, key: UInt8, label: String) -> Bool {
        let macro = HIDPPOnboardMacro.shortcut(modifiers: modifiers, key: key)
        return assign(macro: macro, toButton: index, note: "快捷键：\(label)")
    }

    /// 把一个宏挂到某个按键：分配（或复用）宏扇区 → 记录待写入 → 改底稿。
    private func assign(macro: HIDPPOnboardMacro, toButton index: Int, note: String) -> Bool {
        // 倾斜（左/右拨滚轮）这两格实测**不接受自定义动作**：
        // 改了不会生效，只会把横向滚动弄丢 —— 直接拦下来，别让用户白忙。
        if let current = action(forButton: index), current.isTiltFunction {
            macroNote = "这一格是滚轮倾斜（左/右拨），实测不支持自定义动作 —— 改了只会丢掉横向滚动"
            return false
        }
        guard let sector = allocateMacroSector(for: macro) else {
            macroNote = "宏区（扇区 6–15）已被现有宏占满，没有空位了"
            return false
        }
        pendingMacros[sector] = macro
        knownMacros[sector] = macro
        setAction(.executeMacro(sector: UInt16(sector), address: 0), forButton: index)
        macroNote = note + " → 已挂到扇区 \(sector)（写盘时连宏一起写进鼠标）"
        return true
    }

    /// 给一个宏挑扇区：内容相同就复用，否则找空闲的（纯逻辑在 HIDPPOnboardMacroAllocator）。
    private func allocateMacroSector(for macro: HIDPPOnboardMacro) -> Int? {
        var used = Set<Int>()
        for profile in overview?.profiles ?? [] {
            for action in profile.buttons + profile.gbuttons {
                if case .macro(_, let sector, _) = action { used.insert(Int(sector)) }
            }
        }
        if let draft {
            for action in draft.buttons + draft.gbuttons {
                if case .macro(_, let sector, _) = action { used.insert(Int(sector)) }
            }
        }
        return HIDPPOnboardMacroAllocator.allocate(macro: macro,
                                                   deviceMacros: knownMacros,
                                                   pendingMacros: pendingMacros,
                                                   usedSectors: used)
    }

    /// 改一个按键的动作（只改底稿，不写硬件）。
    func setAction(_ action: HIDPPOnboardAction, forButton index: Int) {
        let current = drafts[selectedSector] ?? draft
        guard var value = current else { return }
        if layer == .normal { value.setButton(index, action: action) }
        else { value.setGButton(index, action: action) }
        drafts[selectedSector] = value
        draft = value
        refreshPending()
    }

    /// 改草稿里第 index 个 DPI 档位。**先校验再写草稿**，非法值直接返回原因，
    /// 让界面能当场说明，而不是等「写入到鼠标」时才失败。
    /// - Returns: nil = 已接受；非 nil = 被拒绝的原因。
    @discardableResult
    func setDraftDPI(_ value: Int, at index: Int) -> String? {
        guard var current = drafts[selectedSector] ?? draft else {
            return "还没读到板载档位"
        }
        switch HIDPPOnboardProfile.judgeDPI(value, capability: LogitechHIDPP.shared.dpiCapability) {
        case .reject(let why):
            return why
        case .write(let v):
            guard current.setDPI(index: index, value: v) else { return "DPI 槽位 \(index + 1) 不存在" }
            drafts[selectedSector] = current
            draft = current
            refreshPending()
            return nil
        }
    }

    /// 改草稿里的档位名字。同样先校验。
    /// - Returns: nil = 已接受；非 nil = 拒绝原因。
    @discardableResult
    func setDraftName(_ text: String) -> String? {
        guard var current = drafts[selectedSector] ?? draft else { return "还没读到板载档位" }
        switch HIDPPOnboardProfile.judgeName(text) {
        case .reject(let why):
            return why
        case .write(let name):
            guard current.setName(name) else { return "扇区太短，写不下名字区" }
            drafts[selectedSector] = current
            draft = current
            refreshPending()
            return nil
        }
    }

    /// 重算「改了但还没写进鼠标」的按键数，并把提示写进状态行。
    ///
    /// 这一条是 2026-11-29 用户反馈「复制不成功」时补的：
    /// 复制 / 粘贴 / 改为**只改界面草稿**，必须再点「写入到鼠标」才真的写进设备；
    /// 之前界面毫无提示，用户以为已经生效（设备里其实一个字节都没变）。
    private func refreshPending() {
        var count = 0
        if let edited = drafts[selectedSector], let original = originals[selectedSector] {
            let before = HIDPPOnboardProfile(raw: original, buttonCount: edited.buttonCount)
            for index in 0..<max(edited.buttons.count, before.buttons.count) {
                let a = index < edited.buttons.count ? edited.buttons[index] : nil
                let b = index < before.buttons.count ? before.buttons[index] : nil
                if a != b { count += 1 }
            }
            for index in 0..<max(edited.gbuttons.count, before.gbuttons.count) {
                let a = index < edited.gbuttons.count ? edited.gbuttons[index] : nil
                let b = index < before.gbuttons.count ? before.gbuttons[index] : nil
                if a != b { count += 1 }
            }
            // DPI 档位与名字也在同一个扇区里，必须一起算进「还没写进鼠标」，
            // 否则会重犯 2026-11-29 那个「改了却没写」的误会。
            for slot in 0..<HIDPPOnboardProfile.dpiSlotCount
            where edited.dpi(at: slot) != before.dpi(at: slot) { count += 1 }
            if edited.name != before.name { count += 1 }
        }
        pendingChangeCount = count
        if count > 0 {
            statusText = "有 \(count) 处改动**还没写进鼠标** —— 点「写入到鼠标」才会生效"
        } else if let overview {
            statusText = "板上模式：\(overview.onboardEnabled ? "启用（鼠标按板载配置走）" : "关闭（由主机控制）")"
                + " · 当前档位 \(overview.activeProfile) · 共 \(overview.count) 个"
        }
    }

    /// 读出「被档位引用到的宏扇区」内容（用于复用 + 界面显示）。
    private func refreshKnownMacros() {
        var referenced = Set<Int>()
        for profile in overview?.profiles ?? [] {
            for action in profile.buttons + profile.gbuttons {
                if case .macro(_, let sector, _) = action { referenced.insert(Int(sector)) }
            }
        }
        if let draft {
            for action in draft.buttons + draft.gbuttons {
                if case .macro(_, let sector, _) = action { referenced.insert(Int(sector)) }
            }
        }
        for sector in referenced {
            if knownMacros[sector] != nil { continue }
            guard let raw = HIDPPOnboard.readProfileBytes(sector: sector) else { continue }
            if let macro = HIDPPOnboardMacro.decode(raw) { knownMacros[sector] = macro }
        }
    }

    /// 某个档位有没有备份文件（写过一次才有）。
    func hasBackup(sector: Int) -> Bool {
        FileManager.default.fileExists(atPath: backupURL(sector: sector).path)
    }

    /// 从备份文件还原（写坏了在 App 里就能退回去）。
    func restoreFromBackup(sector: Int) {
        guard !busy else { return }
        let url = backupURL(sector: sector)
        guard let data = try? Data(contentsOf: url),
              data.count == HIDPPOnboardProfile.sectorSize else {
            statusText = "没有可用的备份（\(url.lastPathComponent)）"
            return
        }
        busy = true
        statusText = "正在从备份还原档位 \(sector)…"
        DispatchQueue.global(qos: .userInitiated).async {
            let profile = HIDPPOnboardProfile(raw: [UInt8](data), buttonCount: 11)
            let verdict = HIDPPOnboard.writeProfile(sector: sector, profile: profile) ?? .writeFailed
            let readBack = HIDPPOnboard.readProfileBytes(sector: sector)
            DispatchQueue.main.async {
                self.busy = false
                self.statusText = verdict.ok ? "已从备份还原：\(verdict.reason)" : "还原失败：\(verdict.reason)"
                if verdict.ok, let readBack {
                    let count = self.overview?.buttonCount ?? 11
                    self.drafts[sector] = HIDPPOnboardProfile(raw: readBack, buttonCount: count)
                    self.draft = self.drafts[sector]
                    self.originals[sector] = readBack
                    self.pendingMacros.removeAll()
                    self.pendingChangeCount = 0
                }
            }
        }
    }

    private func backupURL(sector: Int) -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("app.smoose.macos/onboard-backup", isDirectory: true)
            .appendingPathComponent("profile-sector-\(sector).bin")
    }

    /// 写回设备：备份 → 写入 → 读回校验。
    func save() {
        guard !busy else { return }
        guard var value = drafts[selectedSector] else {
            statusText = "没有可写入的档位内容"
            return
        }
        let sector = selectedSector
        busy = true
        statusText = "正在写入档位 \(sector)…"
        let macros = pendingMacros
        DispatchQueue.global(qos: .userInitiated).async {
            self.backup(sector: sector, bytes: value.raw)
            // 宏扇区要先写好（它们是独立扇区），再写引用它们的档位扇区。
            for (macroSector, macro) in macros.sorted(by: { $0.key < $1.key }) {
                // 写宏之前先把该扇区原始内容备份（纪律：写硬件前必须留退路）
                if let old = HIDPPOnboard.readProfileBytes(sector: macroSector) {
                    self.backupMacro(sector: macroSector, bytes: old)
                }
                let macroVerdict = HIDPPOnboard.writeMacro(sector: macroSector, macro: macro) ?? .writeFailed
                if !macroVerdict.ok {
                    DispatchQueue.main.async {
                        self.busy = false
                        self.statusText = "写宏失败（扇区 \(macroSector)）：\(macroVerdict.reason)"
                    }
                    return
                }
            }
            value.refreshChecksum()
            let verdict = HIDPPOnboard.writeProfile(sector: sector, profile: value) ?? .writeFailed
            let readBack = HIDPPOnboard.readProfileBytes(sector: sector)
            DispatchQueue.main.async {
                self.busy = false
                self.statusText = verdict.reason
                if verdict.ok, let readBack {
                    let count = self.overview?.buttonCount ?? 11
                    self.drafts[sector] = HIDPPOnboardProfile(raw: readBack, buttonCount: count)
                    self.draft = self.drafts[sector]
                    self.pendingMacros.removeAll()
                }
            }
        }
    }

    private func refreshDraft() {
        draft = drafts[selectedSector]
        draftGeneration += 1
    }

    /// 备份原始字节：写到 App 的支持目录（只写一次同名文件，不覆盖）。
    private func backup(sector: Int, bytes: [UInt8]) {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("app.smoose.macos/onboard-backup", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("profile-sector-\(sector).bin")
        if !FileManager.default.fileExists(atPath: file.path) {
            try? Data(bytes).write(to: file)
        }
    }

    /// 备份宏扇区的原始字节（宏扇区也会被覆盖，同样要留退路）。
    private func backupMacro(sector: Int, bytes: [UInt8]) {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("app.smoose.macos/onboard-backup", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("macro-sector-\(sector).bin")
        if !FileManager.default.fileExists(atPath: file.path) {
            try? Data(bytes).write(to: file)
        }
    }
}
