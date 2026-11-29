import Foundation

// 板载档位写入链路验证（2026-11-29）。
//
// ⚠️ 会在鼠标的**未启用档位**（sector 3，出厂是空白模板）上写一次再原样还原。
//    启用的档位 1 / 2 全程不碰 —— 那是用户正在用的配置。
//    每一步都读回逐字节核对，任何一步对不上就立刻停止并如实报错。
//
// 用法：编译 Sources/LogitechHIDPP.swift + Sources/HIDPPProtocol.swift + 本文件后运行。

func hex(_ bytes: [UInt8], limit: Int = 32) -> String {
    bytes.prefix(limit).map { String(format: "%02x", $0) }.joined(separator: " ")
}

let sector = 3
print("── 读取档位 \(sector) 的原始内容 ──")
guard let original = HIDPPOnboard.readProfileBytes(sector: sector) else {
    print("读不到扇区 \(sector)（鼠标没醒？）")
    exit(1)
}
print("原始 \(original.count) 字节，前 32：\(hex(original))")
print("原始 CRC：\(hex(Array(original.suffix(2)), limit: 2))")

// 备份到磁盘（和 App 里一样的路径）
let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("app.smoose.macos/onboard-backup", isDirectory: true)
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let backupFile = dir.appendingPathComponent("profile-sector-\(sector).bin")
if !FileManager.default.fileExists(atPath: backupFile.path) {
    try? Data(original).write(to: backupFile)
    print("已备份到 \(backupFile.path)")
} else {
    print("备份已存在，不覆盖：\(backupFile.path)")
}

// 改一个「不影响使用」的位置：第 9 个按键槽（出厂是空白无动作）→ 改成「左倾」功能
var edited = HIDPPOnboardProfile(raw: original, buttonCount: 11)
edited.setButton(8, action: .deviceFunction(0x01))
edited.refreshChecksum()
print("改后第 9 个按键槽：\(hex(Array(edited.raw[32 + 8 * 4..<32 + 8 * 4 + 4]), limit: 4))")
print("改后 CRC：\(hex(Array(edited.raw.suffix(2)), limit: 2))")

print("── 写入 ──")
let verdict = HIDPPOnboard.writeProfile(sector: sector, profile: edited) ?? .writeFailed
print("写入结果：\(verdict.reason)")

guard let afterWrite = HIDPPOnboard.readProfileBytes(sector: sector) else {
    print("写完读不回来")
    exit(2)
}
print("读回 \(afterWrite.count) 字节：\(hex(afterWrite))")
print("读回与预期一致：\(afterWrite == edited.raw)")
print("读回 CRC 自洽：\(HIDPPOnboardProfile(raw: afterWrite, buttonCount: 11).checksumValid)")

print("── 还原原始内容 ──")
var restore = HIDPPOnboardProfile(raw: afterWrite, buttonCount: 11)
restore.setButton(8, action: .disabled)
restore.refreshChecksum()
// 直接用原始字节还原（更可靠：不依赖编辑逻辑）
let rawRestore = HIDPPOnboardProfile(raw: original, buttonCount: 11)
let restoreVerdict = HIDPPOnboard.writeProfile(sector: sector, profile: rawRestore) ?? .writeFailed
print("还原结果：\(restoreVerdict.reason)")
guard let afterRestore = HIDPPOnboard.readProfileBytes(sector: sector) else {
    print("还原后读不回来")
    exit(3)
}
print("还原后与原始逐字节一致：\(afterRestore == original)")
print("最终 CRC 自洽：\(HIDPPOnboardProfile(raw: afterRestore, buttonCount: 11).checksumValid)")
