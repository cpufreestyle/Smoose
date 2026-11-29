import Foundation

// 中键自定义实测（2026-11-29 第四十七轮）。
//
// 流程：读档位 1（当前启用中的档位）→ 备份 → 把「中键」改成「媒体键 播放/暂停」
//      → 写入并读回校验 → 等待用户按一下中键 → 确认设备没把我们的内容改回去
//      → 原样写回原始字节 → 读回逐字节比对。
//
// ⚠️ 写的是**正在使用**的档位 1，所以改动立刻生效；测完自动还原。
// ⚠️ 鼠标可能把板载配置缓存在闪存里、只有断电重开才应用 —— 那样按中键会「没反应」，
//    这时把鼠标底部的开关拨一下即可。

func hex(_ bytes: [UInt8], limit: Int = 24) -> String {
    bytes.prefix(limit).map { String(format: "%02x", $0) }.joined(separator: " ")
}

let sector = 1
let buttonIndex = 2   // 按键 3 = 中键
let testAction = HIDPPOnboardAction.consumerKey(0x00CD)   // 媒体键 播放/暂停

print("── 读取档位 \(sector) ──")
guard let original = HIDPPOnboard.readProfileBytes(sector: sector) else {
    print("读不到扇区")
    exit(1)
}
let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("app.smoose.macos/onboard-backup", isDirectory: true)
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let backupFile = dir.appendingPathComponent("profile-sector-\(sector)-before-middle-test.bin")
try? Data(original).write(to: backupFile)
print("原始已备份：\(backupFile.path)")
print("原中键字节：\(hex(Array(original[32 + buttonIndex * 4..<32 + buttonIndex * 4 + 4]), limit: 4))")

var edited = HIDPPOnboardProfile(raw: original, buttonCount: 11)
edited.setButton(buttonIndex, action: testAction)
edited.refreshChecksum()
print("改成：\(testAction.label) → \(hex(Array(edited.raw[32 + buttonIndex * 4..<32 + buttonIndex * 4 + 4]), limit: 4))")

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
print("  现在按一下鼠标中键！")
print("  预期：不再弹出「中键点击」（浏览器里不再新开标签页），")
print("        而是发出「播放/暂停」媒体键（音乐 App / YouTube 里会有反应）。")
print("  如果完全没反应：鼠标可能把配置缓存在闪存里，")
print("        把鼠标底部的开关拨一下（关机再开机）就会生效。")
print("  \(40) 秒后自动还原原始配置。")
print("════════════════════════════════════════════")
fflush(stdout)

sleep(40)

print("── 40 秒后：确认设备没有把我们的内容改回去 ──")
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
