import Foundation

// 最终落地：把「复制 / 粘贴」做成 G502 X 的**真板载宏**（不依赖任何 App）。
//
// 已坐实（本机 2026-11-30 实测）：G502 X 固件会执行板载宏，宏里的 Ctrl 修饰键也生效
// —— 中键绑打字宏「AB」「135790」都打出字，DPI-shift 绑 Ctrl+C 宏「之前可以的 板载复制/粘贴」。
// 所以：复制 = Ctrl+C 宏、粘贴 = Ctrl+V 宏，绑到用户最早指定的两个键（界面里的「按键7=左倾、按键8=右倾」）。
//
// 底 = **当前设备实时档位**（真机内容、CRC 有效），不依赖磁盘旧文件（那些含测试残留）。
// 精确改常规层：中键(槽2)/DPI-shift(槽4) 从各自**未动的 G-Shift 层**回填出厂值，
// 左倾(槽6)→复制宏、右倾(槽7)→粘贴宏。全程备份 + 读回逐字节校验 + CRC。
// 用法：  ./probe            写入并绑定
//         ./probe --restore  还原中键/DPI-shift/左倾/右倾 回出厂

let restore = CommandLine.arguments.contains("--restore")
let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("app.smoose.macos/onboard-backup", isDirectory: true)
let copySector = 7   // Ctrl+C 宏所在宏扇区
let pasteSector = 8  // Ctrl+V 宏所在宏扇区

func hex(_ bytes: ArraySlice<UInt8>) -> String {
    bytes.map { String(format: "%02x", $0) }.joined(separator: " ")
}
func slotBytes(_ raw: [UInt8], _ index: Int) -> ArraySlice<UInt8> { raw[32 + index * 4 ..< 32 + index * 4 + 4] }
func gslotBytes(_ raw: [UInt8], _ index: Int) -> ArraySlice<UInt8> { raw[96 + index * 4 ..< 96 + index * 4 + 4] }

// 底 = 实时设备档位
guard let live = HIDPPOnboard.readProfileBytes(sector: 1) else {
    print("读不到档位 1（动一下鼠标唤醒后重试）")
    exit(1)
}
let liveProfile = HIDPPOnboardProfile(raw: live, buttonCount: 11)
guard liveProfile.checksumValid else {
    print("当前档位 1 的 CRC 无效（读到脏数据 / 被其它程序串扰），中止不写")
    exit(1)
}

if restore {
    print("── 还原：中键/DPI-shift/左倾/右倾 回出厂（从各自 G-Shift 层回填）──")
    var r = HIDPPOnboardProfile(raw: live, buttonCount: 11)
    for s in [2, 4, 6, 7] { r.setButton(s, action: HIDPPOnboardAction.parse(Array(gslotBytes(live, s)))) }
    r.refreshChecksum()
    let rv = HIDPPOnboard.writeProfile(sector: 1, profile: r) ?? .writeFailed
    print("还原结果：\(rv.reason)")
    if let now = HIDPPOnboard.readProfileBytes(sector: 1) {
        let p = HIDPPOnboardProfile(raw: now, buttonCount: 11)
        print("中键(槽2)=\(p.buttons[2].label)  DPI-shift(槽4)=\(p.buttons[4].label)")
        print("左倾(槽6)=\(p.buttons[6].label)  右倾(槽7)=\(p.buttons[7].label)  CRC有效:\(p.checksumValid)")
    }
    exit(0)
}

print("── 实时底自检（改前）──")
for i in [2, 4, 6, 7] {
    print("  槽\(i) = \(hex(slotBytes(live, i)))  →  \(liveProfile.buttons[i].label)   [GShift=\(hex(gslotBytes(live, i)))]")
}

// 备份当前档位与两个宏扇区
let stamp = "before-copytapaste"
try? Data(live).write(to: dir.appendingPathComponent("profile-sector-1-\(stamp).bin"))
print("当前档位 1 已备份：profile-sector-1-\(stamp).bin")

// 写两个宏扇区
for (sector, ch) in [(copySector, "c"), (pasteSector, "v")] {
    if let ex = HIDPPOnboard.readProfileBytes(sector: sector) {
        try? Data(ex).write(to: dir.appendingPathComponent("macro-sector-\(sector)-\(stamp).bin"))
    }
    let (macro, skipped) = HIDPPOnboardMacro.fromText("^\(ch)")
    let mv = HIDPPOnboard.writeMacro(sector: sector, macro: macro) ?? .writeFailed
    print("写宏扇区 \(sector)：Ctrl+\(ch.uppercased()) → \(macro.items.count) 个动作 → \(mv.reason)")
    if let back = HIDPPOnboard.readProfileBytes(sector: sector), let d = HIDPPOnboardMacro.decode(back) {
        print("  读回：\(d.items.map(\.label).joined(separator: " → "))")
    }
}

// 组新档位：实时底 → 回填出厂的中键/DPI-shift + 改左右倾斜为宏
var edited = HIDPPOnboardProfile(raw: live, buttonCount: 11)
edited.setButton(2, action: HIDPPOnboardAction.parse(Array(gslotBytes(live, 2))))  // 普通中键
edited.setButton(4, action: HIDPPOnboardAction.parse(Array(gslotBytes(live, 4))))  // 按住切 DPI
edited.setButton(6, action: .executeMacro(sector: UInt16(copySector), address: 0))
edited.setButton(7, action: .executeMacro(sector: UInt16(pasteSector), address: 0))
edited.refreshChecksum()
let pv = HIDPPOnboard.writeProfile(sector: 1, profile: edited) ?? .writeFailed
print("写档位 1（左倾=复制宏\(copySector)、右倾=粘贴宏\(pasteSector)）：\(pv.reason)")

// 读回总校验
if let now = HIDPPOnboard.readProfileBytes(sector: 1) {
    let p = HIDPPOnboardProfile(raw: now, buttonCount: 11)
    print("── 读回复核 ──")
    print("  与提交逐字节一致：\(Array(now) == edited.raw)   CRC 有效：\(p.checksumValid)")
    print("  中键(槽2)=\(p.buttons[2].label)  [\(hex(slotBytes(now, 2)))]")
    print("  DPI-shift(槽4)=\(p.buttons[4].label)  [\(hex(slotBytes(now, 4)))]")
    print("  左倾(槽6)=\(p.buttons[6].label)  [\(hex(slotBytes(now, 6)))]")
    print("  右倾(槽7)=\(p.buttons[7].label)  [\(hex(slotBytes(now, 7)))]")
} else {
    print("读不回档位 1")
}

print("")
print("════════════════════════════════════════")
print("  请验证（G HUB 已退、纯板载）：")
print("  1) 选中一段文字 → 滚轮【向左拨】=复制 → 别处 ⌘V 应粘出")
print("  2) 滚轮【向右拨】=直接粘贴")
print("  取舍：左/右倾斜的横向滚动已被占用。")
print("  还原：./probe --restore，或 App「还原备份内容」。")
print("════════════════════════════════════════")
