import AppKit
import ApplicationServices

// 只读：把 Smoose 的辅助功能树打出来（角色 / 标题 / 描述 / 值），用来核对界面文案与控件。
func attr(_ el: AXUIElement, _ name: String) -> String {
    var v: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success else { return "" }
    return (v as? String) ?? ""
}

let bundle = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "app.smoose.macos"
guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first else {
    print("\(bundle) 未运行")
    exit(1)
}
let root = AXUIElementCreateApplication(app.processIdentifier)

func walk(_ el: AXUIElement, _ depth: Int) {
    if depth > 16 { return }
    let role = attr(el, kAXRoleAttribute)
    let title = attr(el, kAXTitleAttribute)
    let desc = attr(el, kAXDescriptionAttribute)
    let value = attr(el, kAXValueAttribute)
    var line = "[" + role + "]"
    if !title.isEmpty { line += " T=" + title }
    if !desc.isEmpty { line += " D=" + desc }
    if !value.isEmpty { line += " V=" + value }
    print(line)
    var kids: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &kids) == .success,
          let arr = kids as? [AXUIElement] else { return }
    for k in arr { walk(k, depth + 1) }
}
walk(root, 0)
