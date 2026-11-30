import Foundation

// 只读：读板载档位 1，打印关键槽位与 CRC（不写任何东西）。
let sectors = CommandLine.arguments.dropFirst().compactMap { Int($0) }
let targets = sectors.isEmpty ? [1] : sectors

for s in targets {
    guard let raw = HIDPPOnboard.readProfileBytes(sector: s) else {
        print("扇区 \(s)：读不到（动一下鼠标唤醒后重试）")
        continue
    }
    let p = HIDPPOnboardProfile(raw: raw, buttonCount: 11)
    print("扇区 \(s)：CRC有效=\(p.checksumValid) 可信=\(HIDPPOnboardSectorTrust.isPlausible(raw))")
    for i in 0..<11 {
        let off = 32 + i * 4
        let hex = raw[off..<off + 4].map { String(format: "%02x", $0) }.joined(separator: " ")
        print("  槽\(i) = \(hex)  →  \(p.buttons[i].label)")
    }
}
