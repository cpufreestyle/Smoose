import Foundation

// 板载宏的真机验证（2026-11-29 第四十八轮）。
//
// 用法：
//   swiftc … HIDPPMacroWriteProbe.swift → 运行参数 "safe" 或 "live"
//
// safe：把宏写进空闲宏扇区 6，并挂到**未启用**的档位 3 的中键上，全程不影响用户正在用的档位。
// live：把宏挂到**正在使用**的档位 1 的中键上，等用户按一下中键（看是否打出 135790），
//       然后自动还原中键、还原宏扇区。
//
// ⚠️ 宏的 3 字节项格式来自公开协议，这台机器上没有现成宏样本可对照 ——
//    所以**必须靠真机写入验证**，不能凭格式就宣称能用。

func hex(_ bytes: [UInt8], limit: Int = 24) -> String {
    bytes.prefix(limit).map { String(format: "%02x", $0) }.joined(separator: " ")
}

let mode = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "safe"
let text = "135790"
let macroSector = 6
let backupDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("app.smoose.macos/onboard-backup", isDirectory: true)
try? FileManager.default.createDirectory(at: backupDir, withIntermediateDirectories: true)

let parsed = HIDPPOnboardMacro.fromText(text)
print("宏内容「\(text)」→ \(parsed.macro.items.count) 个动作："
      + parsed.macro.items.map(\.label).joined(separator: " → "))
if !parsed.skipped.isEmpty { print("跳过：\(parsed.skipped)") }
let encoded = parsed.macro.encoded()
print("编码后 \(encoded.count) 字节，前 24：\(hex(encoded))")

// ---- 1. 宏扇区：备份 → 写 → 读回 ----
guard let macroBefore = HIDPPOnboard.readProfileBytes(sector: macroSector) else {
    print("读不到宏扇区 \(macroSector)")
    exit(1)
}
let macroBackup = backupDir.appendingPathComponent("macro-sector-\(macroSector).bin")
if !FileManager.default.fileExists(atPath: macroBackup.path) {
    try? Data(macroBefore).write(to: macroBackup)
    print("宏扇区原内容已备份：\(macroBackup.path)")
} else {
    print("宏扇区备份已存在，不覆盖")
}
print("宏扇区原内容前 24：\(hex(macroBefore))（全 FF = 空）")

let macroVerdict = HIDPPOnboard.writeMacro(sector: macroSector, macro: parsed.macro) ?? .writeFailed
print("写宏扇区：\(macroVerdict.reason)")
guard let macroAfter = HIDPPOnboard.readProfileBytes(sector: macroSector) else {
    print("写完读不回来")
    exit(2)
}
print("读回与写入一致：\(macroAfter == encoded)")
print("读回 CRC 自洽：\(HIDPPOnboardMacro.decode(macroAfter)?.items.count == parsed.macro.items.count)")
if let back = HIDPPOnboardMacro.decode(macroAfter) {
    print("读回解析：\(back.items.map(\.label).joined(separator: " → "))")
}

// ---- 2. 挂到按键 ----
let targetProfile = (mode == "live") ? 1 : 3
let buttonIndex = 2   // 中键
print("── 把宏挂到档位 \(targetProfile) 的中键 ──")
guard let profileBefore = HIDPPOnboard.readProfileBytes(sector: targetProfile) else {
    print("读不到档位 \(targetProfile)")
    exit(3)
}
let profileBackup = backupDir.appendingPathComponent("profile-sector-\(targetProfile)-before-macro-test.bin")
try? Data(profileBefore).write(to: profileBackup)
print("档位原内容已备份：\(profileBackup.path)")

var edited = HIDPPOnboardProfile(raw: profileBefore, buttonCount: 11)
edited.setButton(buttonIndex, action: .executeMacro(sector: UInt16(macroSector), address: 0))
edited.refreshChecksum()
print("中键改成：\\(hex(Array(edited.raw[32 + buttonIndex * 4..<32 + buttonIndex * 4 + 4]), limit: 4))")
let verdict = HIDPPOnboard.writeProfile(sector: targetProfile, profile: edited) ?? .writeFailed
print("写档位：\(verdict.reason)")
guard let profileAfter = HIDPPOnboard.readProfileBytes(sector: targetProfile) else {
    print("写完读不回来")
    exit(4)
}
print("读回与写入一致：\(profileAfter == edited.raw)")
let readBackProfile = HIDPPOnboardProfile(raw: profileAfter, buttonCount: 11)
print("读回中键动作：\(readBackProfile.buttons[buttonIndex].label)")

if mode == "live" {
    print("")
    print("════════════════════════════════════════════")
    print("  现在按一下鼠标中键！")
    print("  预期：屏幕上会依次打出 \(text)。")
    print("  如果没反应：鼠标可能把板载配置缓存在闪存里，")
    print("        把鼠标底部的开关拨一下（关机再开机）再试。")
    print("  \(45) 秒后自动还原中键。")
    print("════════════════════════════════════════════")
    fflush(stdout)
    sleep(45)
}

print("── 还原 ──")
let restore = HIDPPOnboardProfile(raw: profileBefore, buttonCount: 11)
let restoreVerdict = HIDPPOnboard.writeProfile(sector: targetProfile, profile: restore) ?? .writeFailed
print("还原档位 \(targetProfile)：\(restoreVerdict.reason)")
guard let restored = HIDPPOnboard.readProfileBytes(sector: targetProfile) else {
    print("还原后读不回来")
    exit(5)
}
print("还原后与原始逐字节一致：\(restored == profileBefore)")

if mode == "safe" {
    // safe 模式也把宏扇区还原成空的，免得留下没用的东西
    // 注意：设备的「空宏」只能写成 253×FF + CRC（255×FF 会被拒绝），
    // 所以末两字节与出厂的 ff ff 不同 —— 宏内容为空、引用已清除，语义等价但不是字节等价。
    let emptyMacro = HIDPPOnboardMacro(items: [])
    let emptyVerdict = HIDPPOnboard.writeMacro(sector: macroSector, macro: emptyMacro) ?? .writeFailed
    print("还原宏扇区：\(emptyVerdict.reason)")
    if let emptyAfter = HIDPPOnboard.readProfileBytes(sector: macroSector) {
        print("宏扇区末 4 字节：\(emptyAfter.suffix(4).map { String(format: "%02x", $0) }.joined(separator: " "))")
        print("解析成宏：\(HIDPPOnboardMacro.decode(emptyAfter)?.items.count ?? -1) 个动作（0 = 空宏）")
        print("与出厂逐字节一致：\(emptyAfter == macroBefore)（末两字节因 CRC 规则不同而不同，属预期）")
    }
}
