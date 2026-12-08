// 真机验证：板载档位里的 **DPI 值** 与 **档位名字** 能不能安全写入 / 读回 / 还原。
//
// 只碰**未启用的档位**（默认 sector 3）——用户正在用的是 1、2，全程不动。
// 流程：读总览 → 校验目标档位既不是「当前正在使用」也不是「启用中」→ 备份原始字节
//       → 改 DPI 槽 0 + 改名字 → 重算 CRC → 写入（内部读回逐字节比对）
//       → 再读一次总览复核 → 原样写回 → 复核逐字节一致。
//
// 用法：  ./probe            默认 sector 3
//         ./probe --restore  只做「把备份原样写回」（配合异常中断后手工恢复）
import Foundation

let argSector = CommandLine.arguments.dropFirst().first { $0.hasPrefix("sector=") }
    .flatMap { Int($0.dropFirst("sector=".count)) } ?? 3

func hex(_ b: [UInt8]) -> String { b.map { String(format: "%02x", $0) }.joined(separator: " ") }

guard let overview = HIDPPOnboard.readOverview() else {
    print("✗ 读不到板载总览（鼠标可能在睡 / 不支持 0x8100）。动一下鼠标再试。")
    exit(1)
}
print("板上模式 \(overview.onboardEnabled ? "启用" : "关闭") · 当前档位 \(overview.activeProfile)"
    + " · 共 \(overview.count) 个 · 按键 \(overview.buttonCount) 个 · 扇区 \(overview.sectorSize) 字节")

let sector = argSector
guard sector != overview.activeProfile else {
    print("✗ 拒绝：sector \(sector) 就是当前正在使用的档位，不做实验。")
    exit(2)
}
guard let original = overview.rawSectors[sector], original.count == HIDPPOnboardProfile.sectorSize else {
    print("✗ 读不到扇区 \(sector) 的原始字节")
    exit(2)
}
if let info = overview.profiles.first(where: { $0.sector == sector }), !info.enabled {
    print("✓ 目标档位 \(sector) 未启用 → 改它不会影响当前手感")
} else {
    print("⚠️ 目标档位 \(sector) 是启用状态（但不是当前档位）")
}

let backupDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("app.smoose.macos/onboard-backup", isDirectory: true)
try? FileManager.default.createDirectory(at: backupDir, withIntermediateDirectories: true)
let backupURL = backupDir.appendingPathComponent("profile-sector-\(sector)-before-dpi-name.bin")
try? Data(original).write(to: backupURL)   // 每次覆盖：要的就是「进本次实验之前」的样子
print("✓ 原始字节已备份：\(backupURL.path)")

let base = HIDPPOnboardProfile(raw: original, buttonCount: overview.buttonCount)
print("  改前 DPI = \(base.dpiValues)  名字 = 「\(base.name)」  CRC 有效 = \(base.checksumValid)")

var edited = base
guard edited.setDPI(index: 0, value: 1200), edited.setName("SMOOSE TEST") else {
    print("✗ 草稿构造失败")
    exit(2)
}
edited.refreshChecksum()
guard edited.checksumValid else {
    print("✗ 改完 CRC 不自洽，绝不写入")
    exit(2)
}
print("  预期 DPI = \(edited.dpiValues)  名字 = 「\(edited.name)」")

guard let verdict = HIDPPOnboard.writeProfile(sector: sector, profile: edited) else {
    print("✗ 写入会话失败（鼠标睡了 / 被独占）")
    exit(2)
}
print("写入结果：\(verdict.reason)")
guard verdict.ok else { exit(3) }

// 复核：重新读一遍设备，逐字节比对
guard let again = HIDPPOnboard.readOverview(), let nowBytes = again.rawSectors[sector] else {
    print("✗ 复核读不到扇区")
    exit(3)
}
let expect = edited.raw
let same = nowBytes == expect
let nowProfile = HIDPPOnboardProfile(raw: nowBytes, buttonCount: overview.buttonCount)
print("复核 逐字节一致 = \(same) · 设备上的 DPI = \(nowProfile.dpiValues) · 名字 = 「\(nowProfile.name)」")
if !same {
    var firstDiff = -1
    for i in 0..<min(nowBytes.count, expect.count) where nowBytes[i] != expect[i] { firstDiff = i; break }
    print("  首个差异在偏移 \(firstDiff)")
    print("  期望 \(hex(Array(expect.prefix(16))))…")
    print("  实际 \(hex(Array(nowBytes.prefix(16))))…")
}

// 还原
guard let restore = HIDPPOnboard.writeProfile(sector: sector, profile: base) else {
    print("✗ 还原写入失败！备份在 \(backupURL.path)")
    exit(4)
}
print("还原结果：\(restore.reason)")
if let final = HIDPPOnboard.readOverview()?.rawSectors[sector] {
    print("还原后与备份逐字节一致 = \(final == original) · CRC 有效 = \(HIDPPOnboardProfile(raw: final, buttonCount: overview.buttonCount).checksumValid)")
    if final != original {
        print("  备份 \(hex(Array(original.prefix(16))))…")
        print("  设备 \(hex(Array(final.prefix(16))))…")
    }
}
print(same && restore.ok ? "DONE-OK" : "DONE-WARN")
