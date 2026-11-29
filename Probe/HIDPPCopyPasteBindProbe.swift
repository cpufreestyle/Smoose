import Foundation

// 把「按键 7 = 复制、按键 8 = 粘贴」写进 G502 X 的板载档位（2026-11-30 第五十三轮）。
//
// 做法与 App 里完全一致：读档位 1（当前启用的档位）→ 备份 → 改两个按键的动作 →
// 重算 CRC → 写入 → 读回逐字节校验。
// 只改**常规层**，G-Shift 层原样保留。

func hex(_ bytes: [UInt8], limit: Int = 16) -> String {
    bytes.prefix(limit).map { String(format: "%02x", $0) }.joined(separator: " ")
}

let sector = 1
let copyAction = HIDPPOnboardAction.modifierKey(modifiers: 0x01, key: 0x06)   // Ctrl+C
let pasteAction = HIDPPOnboardAction.modifierKey(modifiers: 0x01, key: 0x19)  // Ctrl+V

print("── 读取档位 \(sector) ──")
guard let original = HIDPPOnboard.readProfileBytes(sector: sector) else {
    print("读不到扇区（鼠标没醒？）")
    exit(1)
}
let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("app.smoose.macos/onboard-backup", isDirectory: true)
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let backup = dir.appendingPathComponent("profile-sector-\(sector)-before-copy-paste.bin")
if !FileManager.default.fileExists(atPath: backup.path) {
    try? Data(original).write(to: backup)
    print("原内容已备份：\(backup.path)")
} else {
    print("备份已存在，不覆盖：\(backup.path)")
}

var edited = HIDPPOnboardProfile(raw: original, buttonCount: 11)
edited.setButton(6, action: copyAction)    // 按键 7
edited.setButton(7, action: pasteAction)   // 按键 8
edited.refreshChecksum()
print("按键 7 → \(copyAction.label)  \(hex(Array(edited.raw[32 + 6 * 4..<32 + 6 * 4 + 4])))")
print("按键 8 → \(pasteAction.label)  \(hex(Array(edited.raw[32 + 7 * 4..<32 + 7 * 4 + 4])))")

print("── 写入 ──")
let verdict = HIDPPOnboard.writeProfile(sector: sector, profile: edited) ?? .writeFailed
print("写入结果：\(verdict.reason)")
guard let after = HIDPPOnboard.readProfileBytes(sector: sector) else {
    print("写完读不回来")
    exit(2)
}
print("读回与预期一致：\(after == edited.raw)")
let back = HIDPPOnboardProfile(raw: after, buttonCount: 11)
print("读回 CRC 自洽：\(back.checksumValid)")
print("读回按键 7：\(back.buttons[6].label)  \(hex(Array(after[32 + 6 * 4..<32 + 6 * 4 + 4])))")
print("读回按键 8：\(back.buttons[7].label)  \(hex(Array(after[32 + 7 * 4..<32 + 7 * 4 + 4])))")
print("G-Shift 层保持不变：按键7=\(back.gbuttons[6].label)、按键8=\(back.gbuttons[7].label)")
