import Foundation
import Combine

/// 指针配置变更通知。PointerController 原来靠 6 秒轮询才发现配置变了，
/// 现在由持久化路径主动发通知，事件驱动地重新套用。
extension Notification.Name {
    static let smoosePointerConfigChanged = Notification.Name("smoose.pointerConfigChanged")
}

// MARK: - 滚动参数档

struct ScrollProfile: Codable, Equatable {
    var enabled: Bool = true
    var smoothVertical: Bool = true
    var smoothHorizontal: Bool = true
    var reverseVertical: Bool = false
    var reverseHorizontal: Bool = false

    /// 距离倍率：每次滚轮事件最终走多远
    /// ≈4×：接近 Chrome / Safari 的原生行滚动距离；≈1.5×：接近原生 AppKit 控件的行滚动距离
    var speed: Double = 3.2
    var wheelLines: Double = 1.0
    /// 顺滑度 0...1 → 指数插值时间常数
    var smoothness: Double = 0.45
    /// 最小步长（px）：抹平极小 delta，避免「卡住不动」
    var minStep: Double = 6.0
    /// 斜向锁定阈值：较小轴 / 较大轴低于它时丢弃较小轴；0 = 关闭。
    /// 只影响事件分解，不改变总滚动距离。
    var axisLockThreshold: Double = 0.0
    /// 把合成事件标记成触控板滚动（isContinuous=1 + scroll/momentum 相位）。
    /// 消费端（Chrome / Safari / 原生控件）收到后走「触控板像素滚动」路径，
    /// 只认 Smoose 给出的像素量，不再套用自己的行量化/动量二次加工曲线。
    /// 关掉则完全回到「物理滚轮 + 像素增量」的老行为。
    var simulateTrackpad: Bool = true
    /// 按住这些修饰键时跳过接管、原样透传（CGEventFlags 位掩码）
    var bypassModifiers: UInt64 = 0
    /// 按住加速键时把距离倍率再乘上 boostFactor（Mos 的 scroll boost）
    var boostModifiers: UInt64 = 0
    var boostFactor: Double = 2.0

    /// 指数逼近时间常数（秒）。越大尾巴越长越顺滑
    var tau: Double { 0.006 + smoothness * smoothness * 0.26 }

    // 兼容旧配置：缺失 wheelLines 等新字段时用默认值
    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        smoothVertical = try c.decodeIfPresent(Bool.self, forKey: .smoothVertical) ?? true
        smoothHorizontal = try c.decodeIfPresent(Bool.self, forKey: .smoothHorizontal) ?? true
        reverseVertical = try c.decodeIfPresent(Bool.self, forKey: .reverseVertical) ?? false
        reverseHorizontal = try c.decodeIfPresent(Bool.self, forKey: .reverseHorizontal) ?? false
        speed = try c.decodeIfPresent(Double.self, forKey: .speed) ?? 3.2
        wheelLines = try c.decodeIfPresent(Double.self, forKey: .wheelLines) ?? 1.0
        smoothness = try c.decodeIfPresent(Double.self, forKey: .smoothness) ?? 0.45
        minStep = try c.decodeIfPresent(Double.self, forKey: .minStep) ?? 6.0
        axisLockThreshold = try c.decodeIfPresent(Double.self, forKey: .axisLockThreshold) ?? 0.0
        simulateTrackpad = try c.decodeIfPresent(Bool.self, forKey: .simulateTrackpad) ?? true
        bypassModifiers = try c.decodeIfPresent(UInt64.self, forKey: .bypassModifiers) ?? 0
        boostModifiers = try c.decodeIfPresent(UInt64.self, forKey: .boostModifiers) ?? 0
        boostFactor = try c.decodeIfPresent(Double.self, forKey: .boostFactor) ?? 2.0
    }

    static let presets: [String: ScrollProfile] = {
        var crisp = ScrollProfile()
        crisp.smoothness = 0.12
        crisp.minStep = 12
        crisp.speed = 3.0

        var silky = ScrollProfile()
        silky.smoothness = 0.85
        silky.minStep = 3
        silky.speed = 3.6

        var browser = ScrollProfile()
        browser.speed = 4.0
        browser.smoothness = 0.4

        var nativeApp = ScrollProfile()
        nativeApp.speed = 1.6
        nativeApp.smoothness = 0.5

        // 聊天软件（微信 / QQ / Slack / Discord）：这类 App 自带滚动惯性，
        // 全局倍率叠上去会「起飞」，用较低倍率 + 较短尾巴
        var chat = ScrollProfile()
        chat.speed = 0.8
        chat.smoothness = 0.45
        chat.minStep = 2.5

        var bypass = ScrollProfile()
        bypass.enabled = false

        return ["默认": ScrollProfile(),
                "干脆": crisp,
                "丝滑": silky,
                "浏览器": browser,
                "原生 App": nativeApp,
                "聊天软件": chat,
                "跳过此 App": bypass]
    }()

    /// 套用「预设」时保留用户自己配的加速键（修饰键 + 倍率）与「模拟触控板滚动」开关。
/// 设置窗口的标签页，必须和 Views.swift 里 SettingsWindow 的 .tag 一一对应。
    /// 预设表只描述曲线参数（倍率 / 顺滑度 / 步长），不描述热键配置。此前点一次
    /// 「浏览器」就把 `prefs.global` 整个换掉，用户在「按住加速」里配好的 ⌘ + 4×
    /// 被静默清回默认值（boostModifiers=0 → 加速整个失效），而且没有任何提示。
    static func preset(named name: String, preservingBoostFrom current: ScrollProfile) -> ScrollProfile? {
        guard var p = presets[name] else { return nil }
        p.boostModifiers = current.boostModifiers
        p.boostFactor = current.boostFactor
        // 斜向锁定是事件过滤策略，不是曲线参数：用户专门调过就不要被预设静默清掉。
        p.axisLockThreshold = current.axisLockThreshold
        // 「模拟触控板相位」是输出方式开关、不是曲线参数：和 boost 同一个理由，
        // 套预设时必须保留，否则特意关掉它的用户点一下预设就被悄悄打开。
        p.simulateTrackpad = current.simulateTrackpad
        // 透传修饰键同样是用户配好的全局策略：预设只负责曲线参数。
        // 漏掉这一句时，用户设了 ⌃ 透传再套「浏览器」，⌃ 会在浏览器里重新触发接管。
        p.bypassModifiers = current.bypassModifiers
        return p
    }

    /// 自带滚动惯性的 App：全局倍率叠上去会「起飞」（用户 2026-10-31 反馈微信里滚轮过快）。
    /// 新建每应用规则时直接套「聊天软件」预设，不用用户自己再去拖滑条。
    static let chatBundleIDs: Set<String> = [
        "com.tencent.xinWeChat",       // 微信
        "com.tencent.qq",              // QQ
        "com.tinyspeck.slackmacgap",   // Slack
        "com.hnc.Discord",             // Discord
        "com.microsoft.teams",         // Teams
        "com.tinyspeck.slackmacgap",
    ]

    static let browserBundleIDs: Set<String> = [
        "com.apple.Safari",
        "com.google.Chrome",
        "com.microsoft.edgemac",
        "org.mozilla.firefox",
        "company.thebrowser.Browser",
        "com.brave.Browser",
    ]

    static let nativeBundleIDs: Set<String> = [
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "com.microsoft.VSCode",
        "com.apple.dt.Xcode",
        "dev.zed.Zed",
    ]

    /// 新建每应用规则时的建议档位。返回 nil = 没有特定建议，调用方回落到「沿用全局」。
    /// 只按 bundle id 做保守分组，不做模糊匹配：识别不出来就诚实回落，避免给未知 App 强改手感。
    static func suggested(forBundleID id: String) -> ScrollProfile? {
        if chatBundleIDs.contains(id) { return presets["聊天软件"] }
        if browserBundleIDs.contains(id) { return presets["浏览器"] }
        if nativeBundleIDs.contains(id) { return presets["原生 App"] }
        return nil
    }

    /// 新增每应用规则时套用的模板：自动识别只提供曲线建议，
    /// 输出方式 / 透传键 / 加速键 / 斜向锁定都沿用用户当前全局配置。
    static func templateForNewApp(bundleID id: String,
                                  presetName: String,
                                  global: ScrollProfile) -> ScrollProfile {
        let base: ScrollProfile
        if presetName == "自动识别" {
            base = suggested(forBundleID: id) ?? global
        } else {
            base = presets[presetName] ?? global
        }
        var result = base
        result.boostModifiers = global.boostModifiers
        result.boostFactor = global.boostFactor
        result.bypassModifiers = global.bypassModifiers
        result.simulateTrackpad = global.simulateTrackpad
        result.axisLockThreshold = global.axisLockThreshold
        return result
    }
}

// MARK: - 鼠标按键动作

enum ButtonAction: String, Codable, CaseIterable, Identifiable {
    case none
    case missionControl
    case launchpad
    case appSwitcher
    case showDesktop
    case back
    case forward
    case spaceLeft
    case spaceRight
    case screenshot
    case copy
    case paste
    case appExpose

    var id: String { rawValue }

    var label: String {
        switch self {
        case .none: return "不执行操作"
        case .missionControl: return "调度中心 Mission Control"
        case .launchpad: return "启动台 Launchpad"
        case .appSwitcher: return "切换应用 ⌘⇥"
        case .showDesktop: return "显示桌面"
        case .back: return "浏览器后退 ⌘["
        case .forward: return "浏览器前进 ⌘]"
        case .spaceLeft: return "左移一个桌面"
        case .spaceRight: return "右移一个桌面"
        case .screenshot: return "截图面板 ⇧⌘5"
        case .copy: return "复制 ⌘C"
        case .paste: return "粘贴 ⌘V"
        case .appExpose: return "App Exposé ⌃↓"
        }
    }
}

/// 滚轮**倾斜**手势的判定（纯逻辑，便于离线断言）。
///
/// 背景：真机实测（G502 X，2026-11-30）**板载档位里的倾斜两格不接受任何自定义动作**
/// —— 直设快捷键没反应、宏引用也没反应，固件对倾斜走的是写死的「横向滚动」那条路。
/// 所以「左倾 = 复制、右倾 = 粘贴」只能在**主机侧**做：Smoose 认水平滚轮事件的方向。
///
/// 判定要点：
///  · 触控板的横向滑动**不是**倾斜 → 连续设备（`continuous`）一律不算；
///  · 水平量为 0（纯竖直滚动）不算；
///  · 方向：**本机实测「向左拨」产生的是正的 `rawX`**（用户实测：设成左=复制时，
///    拨左却出了粘贴）—— 所以 `rawX > 0` = 向左拨，`rawX < 0` = 向右拨。
///    这跟系统「自然滚动」方向一致，界面里也写了「方向反了就把两个下拉框对调」。
enum TiltGesture {
    /// 一次水平滚轮事件 → 要执行的动作；不是倾斜或没配置动作时返回 nil。
    static func action(rawX: Double,
                       continuous: Bool,
                       left: ButtonAction,
                       right: ButtonAction) -> ButtonAction? {
        guard !continuous, rawX != 0 else { return nil }
        let action = rawX > 0 ? left : right
        return action == .none ? nil : action
    }
}

// MARK: - 持久化结构

/// 单台设备的滚动类型判定（v1.5.0）。
///
/// `.auto` 表示交给「设备能力分类 → 事件启发式」两层自动判定；
/// 另外两档是用户对误判设备的手动纠正，只作用于该设备键，不影响其它设备。
enum DeviceVerdict: String, Codable, CaseIterable {
    case auto
    case touchSurface
    case wheelMouse

    var label: String {
        switch self {
        case .auto: return "自动"
        case .touchSurface: return "触控板"
        case .wheelMouse: return "滚轮鼠标"
        }
    }
}

struct StoredState: Codable {
    var masterEnabled: Bool = true
    var ignoreTrackpad: Bool = true
    /// 设备键 → 用户指定判定；缺键等价于 `.auto`。
    var deviceVerdicts: [String: DeviceVerdict] = [:]
    var global: ScrollProfile = ScrollProfile()
    var apps: [String: ScrollProfile] = [:]
    var launchAtLogin: Bool = false
    var bindings: [String: String] = [:]
    var swapBackForward: Bool = false
    var triggerOnMouseUp: Bool = false
    var appBindings: [String: [String: String]] = [:]

    /// 滚轮**倾斜**手势要执行的动作（主机侧执行，需要 Smoose 在跑）。
    ///
    /// 为什么只能主机侧：真机实测（G502 X，2026-11-30）**板载档位里的倾斜两格不接受任何
    /// 自定义动作** —— 直设快捷键（`80 02`）没反应、宏引用也没反应，固件对倾斜走的是
    /// 写死的「横向滚动」那条路，不查动作槽（改它只会把横向滚动弄丢）。
    /// 所以「左倾 = 复制、右倾 = 粘贴」只能在主机侧实现：Smoose 认水平滚轮事件的方向。
    var tiltLeftAction: String = ButtonAction.none.rawValue
    var tiltRightAction: String = ButtonAction.none.rawValue

    // 指针（LinearMouse 那一半）
    var pointerAccelManaged: Bool = false
    var pointerAccelerationValue: Double = 0
    /// 旧存档兼容字段：内建触控板实测不接受加速度写入，2026-11-06 起
    /// 不再有任何 UI 或写入逻辑使用它，仅为旧 JSON 能继续解码而保留。
    var pointerIncludeBuiltIn: Bool = false
    var pointerSpeedManaged: Bool = false
    var pointerSpeedFactor: Double = 1.0
    /// 快速移动鼠标时放大光标图标
    var cursorZoomEnabled: Bool = false
    /// 每天自动检查一次更新（用户仍可随时手动检查）
    var autoCheckUpdates: Bool = true

    // 兼容旧版配置：缺失的键取默认值，避免新增字段后旧 JSON 解码失败丢配置
    init(masterEnabled: Bool = true, ignoreTrackpad: Bool = true, global: ScrollProfile = ScrollProfile(),
         apps: [String: ScrollProfile] = [:], launchAtLogin: Bool = false, bindings: [String: String] = [:],
         pointerAccelManaged: Bool = false, pointerAccelerationValue: Double = 0,
         pointerIncludeBuiltIn: Bool = false, pointerSpeedManaged: Bool = false,
        pointerSpeedFactor: Double = 1.0, cursorZoomEnabled: Bool = false,
        autoCheckUpdates: Bool = true,
         swapBackForward: Bool = false,
         triggerOnMouseUp: Bool = false, appBindings: [String: [String: String]] = [:],
         deviceVerdicts: [String: DeviceVerdict] = [:],
         tiltLeftAction: String = ButtonAction.none.rawValue,
         tiltRightAction: String = ButtonAction.none.rawValue) {
        self.masterEnabled = masterEnabled
        self.ignoreTrackpad = ignoreTrackpad
        self.deviceVerdicts = deviceVerdicts
        self.global = global
        self.apps = apps
        self.launchAtLogin = launchAtLogin
        self.bindings = bindings
        self.pointerAccelManaged = pointerAccelManaged
        self.pointerAccelerationValue = pointerAccelerationValue
        self.pointerIncludeBuiltIn = pointerIncludeBuiltIn
        self.pointerSpeedManaged = pointerSpeedManaged
        self.pointerSpeedFactor = pointerSpeedFactor
        self.cursorZoomEnabled = cursorZoomEnabled
        self.autoCheckUpdates = autoCheckUpdates
        self.swapBackForward = swapBackForward
        self.triggerOnMouseUp = triggerOnMouseUp
        self.appBindings = appBindings
        self.tiltLeftAction = tiltLeftAction
        self.tiltRightAction = tiltRightAction
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init()
        masterEnabled = try c.decodeIfPresent(Bool.self, forKey: .masterEnabled) ?? true
        ignoreTrackpad = try c.decodeIfPresent(Bool.self, forKey: .ignoreTrackpad) ?? true
        deviceVerdicts = try c.decodeIfPresent([String: DeviceVerdict].self, forKey: .deviceVerdicts) ?? [:]
        global = try c.decodeIfPresent(ScrollProfile.self, forKey: .global) ?? ScrollProfile()
        apps = try c.decodeIfPresent([String: ScrollProfile].self, forKey: .apps) ?? [:]
        launchAtLogin = try c.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? false
        bindings = try c.decodeIfPresent([String: String].self, forKey: .bindings) ?? [:]
        pointerAccelManaged = try c.decodeIfPresent(Bool.self, forKey: .pointerAccelManaged) ?? false
        pointerAccelerationValue = try c.decodeIfPresent(Double.self, forKey: .pointerAccelerationValue) ?? 0
        pointerIncludeBuiltIn = try c.decodeIfPresent(Bool.self, forKey: .pointerIncludeBuiltIn) ?? false
        pointerSpeedManaged = try c.decodeIfPresent(Bool.self, forKey: .pointerSpeedManaged) ?? false
        pointerSpeedFactor = try c.decodeIfPresent(Double.self, forKey: .pointerSpeedFactor) ?? 1.0
        cursorZoomEnabled = try c.decodeIfPresent(Bool.self, forKey: .cursorZoomEnabled) ?? false
        autoCheckUpdates = try c.decodeIfPresent(Bool.self, forKey: .autoCheckUpdates) ?? true
        swapBackForward = try c.decodeIfPresent(Bool.self, forKey: .swapBackForward) ?? false
        triggerOnMouseUp = try c.decodeIfPresent(Bool.self, forKey: .triggerOnMouseUp) ?? false
        appBindings = try c.decodeIfPresent([String: [String: String]].self, forKey: .appBindings) ?? [:]
        tiltLeftAction = try c.decodeIfPresent(String.self, forKey: .tiltLeftAction) ?? ButtonAction.none.rawValue
        tiltRightAction = try c.decodeIfPresent(String.self, forKey: .tiltRightAction) ?? ButtonAction.none.rawValue
    }

    /// 按键绑定解析：per-app 覆盖 > global。返回 nil 表示该 App 没有覆盖、走全局。
    func bindings(for bundleID: String?) -> [String: String] {
        if let id = bundleID, let custom = appBindings[id], !custom.isEmpty { return custom }
        return bindings
    }

    func profile(for bundleID: String?) -> ScrollProfile? {
        guard masterEnabled else { return nil }
        let p: ScrollProfile
        if let id = bundleID, let custom = apps[id] {
            p = custom
        } else {
            p = global
        }
        return p.enabled ? p : nil
    }
}

// MARK: - 全局偏好

/// 设置窗口的导航状态：让菜单栏面板能一键跳到「每应用」并聚焦当前 App
final class NavState: ObservableObject {
    static let shared = NavState()
    /// 见 SettingsTab；这里存 rawValue 是为了和 TabView 的 .tag 直接对上
    @Published var selectedTab: Int = 0
    /// 需要聚焦（自动展开 + 高亮）的 bundle id
    @Published var focusAppID: String?
}

/// 设置窗口的标签页，必须和 Views.swift 里 SettingsWindow 的 .tag 一一对应。

/// 存在的理由：URL `smoose://settings?tab=game` 能直达某一页。
/// 预览、远程诊断、复现「用户点不到某页」都得靠它 —— 之前切页只能靠手点，
/// 而 SwiftUI 托管视图的辅助树拿不到，AppleScript 点 tab 不可靠。
enum SettingsTab: Int, CaseIterable {
    case scroll = 0
    case pointer = 1
    case apps = 2
    case keys = 3
    case game = 4
    case about = 5

    var name: String {
        switch self {
        case .scroll: return "scroll"
        case .pointer: return "pointer"
        case .apps: return "apps"
        case .keys: return "keys"
        case .game: return "game"
        case .about: return "about"
        }
    }

    /// 从 URL query 里解析标签页。纯函数（不碰 UI），harness 直接断言。
    /// 认 `tab=game` 与 `tab=4` 两种写法；认不出来返回 nil，调用方保持当前页。
    /// 不抛错、不崩溃：URL 是外部输入，写错只当没写。
    static func fromURL(_ url: String) -> SettingsTab? {
        guard let r = url.range(of: "tab=") else { return nil }
        let tail = url[r.upperBound...]
        let name = String(tail.prefix { $0 != "&" && $0 != "#" && !$0.isWhitespace }).lowercased()
        if name.isEmpty { return nil }
        if let n = Int(name), let t = SettingsTab(rawValue: n) { return t }
        return allCases.first { $0.name == name }
    }
}

// MARK: - 滚动配置签名（2026-11-12：无关开关不再重置滚动状态机）

/// ScrollEngine.apply(_:) 会在 lock 下重置相位状态机、亚像素累积与
/// triggerOnMouseUp 的半边按钮态，还要和 CGEvent tap 线程抢同一把锁。
/// 只把它真正读取的字段收进签名：其余字段（光标放大、自动更新、HID 加速度…）
/// 变化时不该付这个代价。字段全集来自 ScrollEngine.swift 的 config.* 读取点
/// 与 StoredState.profile(for:)/bindings(for:)：
///   masterEnabled / global / apps / bindings / appBindings /
///   ignoreTrackpad / swapBackForward / triggerOnMouseUp /
///   pointerSpeedManaged / pointerSpeedFactor / deviceVerdicts /
///   tiltLeftAction / tiltRightAction（滚轮倾斜手势 → 动作）
/// ⚠️ 不能复用 pointerSig：那只含 3 个 HID 加速度字段，ScrollEngine 一个都不读；
///    拿它当门控会让滚动曲线、倍率与按键绑定整体静默失效。
struct ScrollConfigSnapshot: Equatable {
    let masterEnabled: Bool
    let ignoreTrackpad: Bool
    /// 设备级判定被 `handleWheel` 逐事件读取，改一台设备的判定必须重新 apply。
    let deviceVerdicts: [String: DeviceVerdict]
    let global: ScrollProfile
    let apps: [String: ScrollProfile]
    let bindings: [String: String]
    let swapBackForward: Bool
    let triggerOnMouseUp: Bool
    let appBindings: [String: [String: String]]
    let pointerSpeedManaged: Bool
    let pointerSpeedFactor: Double
    /// 滚轮倾斜手势 → 动作（`handleWheel` 逐事件读取，改了必须重新 apply，
    /// 否则要等下次启动才生效）。
    let tiltLeftAction: String
    let tiltRightAction: String
}

extension StoredState {
    var scrollConfigSnapshot: ScrollConfigSnapshot {
        ScrollConfigSnapshot(masterEnabled: masterEnabled,
                             ignoreTrackpad: ignoreTrackpad,
                             deviceVerdicts: deviceVerdicts,
                             global: global,
                             apps: apps,
                             bindings: bindings,
                             swapBackForward: swapBackForward,
                             triggerOnMouseUp: triggerOnMouseUp,
                             appBindings: appBindings,
                              pointerSpeedManaged: pointerSpeedManaged,
                              pointerSpeedFactor: pointerSpeedFactor,
                              tiltLeftAction: tiltLeftAction,
                              tiltRightAction: tiltRightAction)
    }
}

enum ScrollReapplyPolicy {
    /// 首次（previous == nil）必须 apply：启动时 config 还没有值。
    static func needsApply(previous: ScrollConfigSnapshot?, next: ScrollConfigSnapshot) -> Bool {
        guard let previous else { return true }
        return previous != next
    }
}

final class Preferences: ObservableObject {
    static let shared = Preferences()

    @Published var masterEnabled: Bool = true
    @Published var ignoreTrackpad: Bool = true
    /// 设备键 → 用户指定判定（v1.5.0）。缺键 = `.auto`。
    @Published var deviceVerdicts: [String: DeviceVerdict] = [:]
    @Published var global: ScrollProfile = ScrollProfile()
    @Published var apps: [String: ScrollProfile] = [:]
    @Published var launchAtLogin: Bool = false
    @Published var bindings: [String: String] = [:]
    @Published var pointerAccelManaged: Bool = false
    @Published var pointerAccelerationValue: Double = 0
    /// 兼容位，不再绑定任何控件、也不参与设备筛选（见 StoredState 同名注释）。
    @Published var pointerIncludeBuiltIn: Bool = false
    @Published var pointerSpeedManaged: Bool = false
    @Published var pointerSpeedFactor: Double = 1.0
    /// 快速移动鼠标时放大光标（系统「摇动鼠标指针以定位」）
    @Published var cursorZoomEnabled: Bool = false
    /// 自动检查更新（默认开；关掉后只有手动「检查更新」会联网）
    @Published var autoCheckUpdates: Bool = true
    @Published var swapBackForward: Bool = false
    @Published var triggerOnMouseUp: Bool = false
    @Published var appBindings: [String: [String: String]] = [:]
    /// 滚轮倾斜手势 → 动作（主机侧；板载倾斜槽实测不支持自定义动作，只能这么做）。
    @Published var tiltLeftAction: ButtonAction = .none
    @Published var tiltRightAction: ButtonAction = .none

    private static let key = "smoose.state"
    private var saver: AnyCancellable?

    init() {
        load()
        saver = objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.persist() }
        }
    }

    var stored: StoredState {
        StoredState(masterEnabled: masterEnabled,
                    ignoreTrackpad: ignoreTrackpad,
                    global: global,
                    apps: apps,
                    launchAtLogin: launchAtLogin,
                    bindings: bindings,
                    pointerAccelManaged: pointerAccelManaged,
                    pointerAccelerationValue: pointerAccelerationValue,
                    pointerIncludeBuiltIn: pointerIncludeBuiltIn,
                    pointerSpeedManaged: pointerSpeedManaged,
                    pointerSpeedFactor: pointerSpeedFactor,
                    cursorZoomEnabled: cursorZoomEnabled,
                    autoCheckUpdates: autoCheckUpdates,
                    swapBackForward: swapBackForward,
                    triggerOnMouseUp: triggerOnMouseUp,
                    appBindings: appBindings,
                    deviceVerdicts: deviceVerdicts,
                    tiltLeftAction: tiltLeftAction.rawValue,
                    tiltRightAction: tiltRightAction.rawValue)
    }

    func load() {
        guard let data = UserDefaults.standard.data(forKey: Self.key),
              let s = try? JSONDecoder().decode(StoredState.self, from: data) else { return }
        masterEnabled = s.masterEnabled
        ignoreTrackpad = s.ignoreTrackpad
        deviceVerdicts = s.deviceVerdicts
        global = s.global
        apps = s.apps
        launchAtLogin = s.launchAtLogin
        bindings = s.bindings
        pointerAccelManaged = s.pointerAccelManaged
        pointerAccelerationValue = s.pointerAccelerationValue
        pointerIncludeBuiltIn = s.pointerIncludeBuiltIn
        pointerSpeedManaged = s.pointerSpeedManaged
        pointerSpeedFactor = s.pointerSpeedFactor
        cursorZoomEnabled = s.cursorZoomEnabled
        autoCheckUpdates = s.autoCheckUpdates
        swapBackForward = s.swapBackForward
        triggerOnMouseUp = s.triggerOnMouseUp
        appBindings = s.appBindings
        tiltLeftAction = ButtonAction(rawValue: s.tiltLeftAction) ?? .none
        tiltRightAction = ButtonAction(rawValue: s.tiltRightAction) ?? .none
    }

    func persist() {
        let s = stored
        // 只有滚动引擎真正读取的字段变了才 apply：拨「摇动放大光标」这类无关开关
        // 不该抢 tap 线程的锁、重置相位状态机、清掉亚像素累积与半边按钮态。
        // 落盘和下面的指针通知路径照常执行，一个字段都不能少存。
        let scrollSig = s.scrollConfigSnapshot
        if ScrollReapplyPolicy.needsApply(previous: lastAppliedScrollConfig, next: scrollSig) {
            lastAppliedScrollConfig = scrollSig
            ScrollEngine.shared.apply(s)
        }
        PointerController.shared.apply(force: false)
        // 指针配置真的变了 → 通知 PointerController 立刻重新枚举并套用，
        // 不再等它的兜底轮询（用户拖滑条时要马上看到回读值变化）。
        let pointerSig = "\(s.pointerAccelManaged)|\(s.pointerAccelerationValue)|\(s.pointerIncludeBuiltIn)"
        if pointerSig != lastPersistedPointerSignature {
            lastPersistedPointerSignature = pointerSig
            NotificationCenter.default.post(name: .smoosePointerConfigChanged, object: nil)
        }
        guard let data = try? JSONEncoder().encode(s) else { return }
        UserDefaults.standard.set(data, forKey: Self.key)
    }

    /// 上一次落盘的指针配置签名，用于判断「这次 persist 是否真的改了指针相关字段」
    private var lastPersistedPointerSignature: String?

    /// 上一次真正交给 ScrollEngine 的配置快照。与上面的指针签名互不相干：
    /// 前者门控 HID 通知，后者门控滚动引擎 apply，两者字段集完全不同。
    private var lastAppliedScrollConfig: ScrollConfigSnapshot?

    func resetGlobal() {
        global = ScrollProfile()
    }
}

// MARK: - 易用性：系统状态与诊断

/// 首屏状态条使用的只读快照。所有字段都由调用方注入，便于离线断言。
struct HealthSnapshot: Equatable {
    var version: String = ""
    var trusted: Bool = false
    var tapRunning: Bool = false
    var masterEnabled: Bool = true
    var activeAppName: String?
    var activeAppBundle: String?
    var activeAppHasRule: Bool = false
    var pointerDeviceCount: Int = 0
    var lastSource: String?
    var echoGuardCount: Int64 = 0
}

enum HealthLevel: String, Equatable {
    case ok
    case warn
    case fail
}

struct HealthItem: Identifiable, Equatable {
    var title: String
    var value: String
    var level: HealthLevel
    var id: String { title }
}

enum HealthStatus {
    /// 四项状态严格按「权限 → 接管 → 设备 → 当前 App」排列。
    /// 状态条点击哪一项，就跳到对应的修复页面。
    static func items(_ s: HealthSnapshot) -> [HealthItem] {
        let permission = HealthItem(
            title: "辅助功能",
            value: s.trusted ? "已授权" : "未授权",
            level: s.trusted ? .ok : .fail)

        let takeoverValue: String
        let takeoverLevel: HealthLevel
        if !s.masterEnabled {
            takeoverValue = "已暂停"
            takeoverLevel = .warn
        } else if !s.trusted {
            takeoverValue = "等待授权"
            takeoverLevel = .fail
        } else if !s.tapRunning {
            takeoverValue = "等待事件 tap"
            takeoverLevel = .warn
        } else {
            takeoverValue = "已接管"
            takeoverLevel = .ok
        }
        let takeover = HealthItem(title: "滚动接管", value: takeoverValue, level: takeoverLevel)

        let device = HealthItem(
            title: "设备",
            value: s.pointerDeviceCount > 0 ? "\(s.pointerDeviceCount) 台指针设备" : "暂未发现",
            level: s.pointerDeviceCount > 0 ? .ok : .warn)

        let appValue: String
        let appLevel: HealthLevel
        if let name = s.activeAppName, !name.isEmpty {
            appValue = s.activeAppHasRule ? "\(name) 已单独配置" : "\(name) 沿用全局"
            appLevel = s.activeAppHasRule ? .ok : .warn
        } else {
            appValue = "前台应用未知"
            appLevel = .warn
        }
        let app = HealthItem(title: "当前 App", value: appValue, level: appLevel)
        return [permission, takeover, device, app]
    }

    static func report(_ s: HealthSnapshot) -> String {
        let app = s.activeAppName ?? "未知"
        let bundle = s.activeAppBundle ?? "未知"
        let source = s.lastSource ?? "尚未观测到滚动"
        let tap = s.tapRunning ? "running" : "stopped"
        return """
        Smoose 诊断报告
        版本: \(s.version)
        辅助功能: \(s.trusted ? "已授权" : "未授权")
        滚动接管: \(s.masterEnabled ? "开启" : "暂停")
        事件 tap: \(tap)
        当前 App: \(app) (\(bundle))
        当前 App 专属规则: \(s.activeAppHasRule ? "有" : "无")
        指针设备: \(s.pointerDeviceCount) 台
        最近滚动来源: \(source)
        回环拦截计数: \(s.echoGuardCount)
        """
    }
}

// MARK: - 开机自启时的启动表现（2026-12-08 第六十一轮）

/// 冷启动时**是否立刻弹出设置窗口**。
///
/// 背景：登录项（`SMAppService`）自启和「用户双击图标」在 IOKit/LaunchServices 层面
/// 区分不出可靠信号 —— 第四十轮曾试过 `NSApp.isActive`，纯 AppKit 入口下恒 false，
/// 结果窗口反而永远打不开。所以这里用两个**可解释的代理信号**：
///
///  1. `systemUptime`（距开机秒数）小于阈值 ⇒ 判定为登录自启 → 静默进菜单栏；
///  2. 但「距上次用户在菜单里点退出」很近时，说明是他自己关掉了又重开 → 照常弹窗。
///
/// 判错是**可自救**的：App 已经在运行时，双击图标走 `kAEReopen`（'rapp'）监听
/// （`registerReopenEntry`），窗口一定弹出来 —— 这条路径本函数管不着，也不该管。
enum LaunchPresentation {
    /// 距开机多少秒内启动算「登录项自启」。给足余量：FileVault + 慢启动也可能 2 分钟。
    static let loginWindowSeconds = 180.0
    /// 用户主动退出后多少秒内再启动，算「他自己重开」而不是自启。
    static let manualRelaunchSeconds = 600.0

    /// - Parameters:
    ///   - systemUptime: 距开机秒数（`ProcessInfo.processInfo.systemUptime`）
    ///   - secondsSinceUserQuit: 距上次「菜单里点退出」的秒数；nil = 从未记录
    /// - Returns: 冷启动是否要打开设置窗口
    static func opensWindowOnLaunch(systemUptime: Double,
                                    secondsSinceUserQuit: Double?) -> Bool {
        if let sinceQuit = secondsSinceUserQuit, sinceQuit >= 0,
           sinceQuit < manualRelaunchSeconds {
            return true   // 刚被用户自己退出过 → 这是手动重开
        }
        return systemUptime >= loginWindowSeconds
    }
}

/// 「用户主动退出」的时间戳存取。
///
/// ⚠️ 只在**用户从菜单点「退出」**时写。不能放进 `applicationWillTerminate` ——
/// 关机 / 注销也会触发它，那样每次开机都会被误判成「用户刚重开」，弹窗照旧。
enum LaunchIntentStore {
    static let lastUserQuitKey = "smoose.lastUserQuitAt"

    static func markUserQuit(now: TimeInterval = Date().timeIntervalSince1970,
                             defaults: UserDefaults = .standard) {
        defaults.set(now, forKey: lastUserQuitKey)
    }

    /// 距上次主动退出的秒数；从未记录（或值不合理）返回 nil。
    static func secondsSinceUserQuit(now: TimeInterval = Date().timeIntervalSince1970,
                                     defaults: UserDefaults = .standard) -> Double? {
        let stored = defaults.double(forKey: lastUserQuitKey)
        guard stored > 0 else { return nil }
        return now - stored
    }
}
