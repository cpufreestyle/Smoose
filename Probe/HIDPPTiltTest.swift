import Foundation

// 倾斜滚轮（左右滚动）自定义实测（2026-11-29 第四十七轮）。
//
// 目的：确认「左右倾斜」到底能不能被改写。
//   · 如果槽位 6 真的就是「左倾」这个动作，改成「无动作」后向左拨滚轮应当**什么都不发生**
//     （向右拨仍应横向滚动）—— 说明横向滚动可以被板载配置接管。
//   · 如果拨了没变化，说明槽位 6/7 是「某个按键被指派为发出倾斜事件」，
//     真正的倾斜是硬件行为、不可改 —— 这是另一种结论，同样有用。
//
// 流程：读档位 1 → 备份 → 把按键 6（左倾）改成「无动作」→ 写入并读回校验
//      → 等用户拨滚轮 → 确认设备没改回 → 原样写回 → 逐字节比对。
//
// ⚠️ 写的是正在使用的档位 1，改动立刻可能生效；测完自动还原。

func hex(_ bytes: [UInt8], limit: Int = 24) -> String {
    bytes.prefix(limit).map { String(format: "%02x", $0) }.joined(separator: " ")
}

let sector = 1
let tiltIndex = 6      // 按键 7 = 左倾（0x01），按键 8 = 右倾（0x02）

print("── 读取档位 \(sector) ──")
guard let original = HIDPPOnboard.readProfileBytes(sector: sector) else {
    print("读不到扇区")
    exit(1)
}
let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("app.smoose.macos/onboard-backup", isDirectory: true)
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let backupFile = dir.appendingPathComponent("profile-sector-\(sector)-before-tilt-test.bin")
try? Data(original).write(to: backupFile)
print("原始已备份：\(backupFile.path)")
let before = Array(original[32 + tiltIndex * 4..<32 + tiltIndex * 4 + 4])
print("原左倾字节：\(hex(before, limit: 4))")
print("原右倾字节：\(hex(Array(original[32 + 7 * 4..<32 + 7 * 4 + 4]), limit: 4))（本次不改，作为对照）")

var edited = HIDPPOnboardProfile(raw: original, buttonCount: 11)
edited.setButton(tiltIndex, action: .deviceFunction(0x00))   // 无动作
edited.refreshChecksum()
print("左倾改成：设备功能 0x00（无动作）→ \(hex(Array(edited.raw[32 + tiltIndex * 4..<32 + tiltIndex * 4 + 4]), limit: 4))")

print("── 写入 ──")
let verdict = HIDPPOnboard.writeProfile(sector: sector, profile: edited) ?? .writeFailed
print("写入结果：\(verdict.reason)")
guard let afterWrite = HIDPPOnboard.readProfileBytes(sector: sector) else {
    print("写完读不回来")
    exit(2)
}
print("读回与预期一致：\(afterWrite == edited.raw)")
print("读回 CRC 自洽：\(HIDPPOnboardProfile(raw: afterWrite, buttonCount: 11).checksumValid)")

print("")
print("════════════════════════════════════════════")
print("  现在把滚轮**向左拨一下**（再向右拨一下做对照）！")
print("  预期（若槽位 6 就是左倾）：")
print("    向左拨 = 什么都不发生（横向滚动消失）")
print("    向右拨 = 仍然横向滚动（槽位 7 没改，是对照组）")
print("  如果两个方向都没变化 → 倾斜是硬件行为，板载配置改不动。")
print("  \(40) 秒后自动还原原始配置。")
print("════════════════════════════════════════════")
fflush(stdout)

sleep(40)

print("── 40 秒后：确认设备没有把内容改回去 ──")
if let later = HIDPPOnboard.readProfileBytes(sector: sector) {
    print("当前内容仍是我们写入的：\(later == edited.raw)")
    print("当前 CRC 自洽：\(HIDPPOnboardProfile(raw: later, buttonCount: 11).checksumValid)")
} else {
    print("读不回来")
}

print("── 还原原始内容 ──")
let restore = HIDPPOnboardProfile(raw: original, buttonCount: 11)
let restoreVerdict = HIDPPOnboard.writeProfile(sector: sector, profile: restore) ?? .writeFailed
print("还原结果：\(restoreVerdict.reason)")
guard let afterRestore = HIDPPOnboard.readProfileBytes(sector: sector) else {
    print("还原后读不回来")
    exit(3)
}
print("还原后与原始逐字节一致：\(afterRestore == original)")
print("最终 CRC 自洽：\(HIDPPOnboardProfile(raw: afterRestore, buttonCount: 11).checksumValid)")
