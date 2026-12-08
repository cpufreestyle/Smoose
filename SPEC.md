# Smoose SPEC — 功能规格与验证契约

> 面向维护者：每个功能给出「契约」（用户可感知行为）与「断言」（harness / 手工可验证证据）。
> 改引擎 / 队列 / 持久化代码后运行 ./run_tests.sh，全部 PASS 才算完成。

## 布局

| 路径 | 职责 |
| --- | --- |
| Sources/ScrollAxis.swift | 单轴插值状态机（纯逻辑，可离线编译） |
| Sources/ScrollEngine.swift | HID 拦截（滚轮/侧键/鼠标移动）、帧驱动投递、指针速度倍率 |
| Sources/PointerController.swift | 指针加速度读写（IOHIDServiceClient） |
| Sources/Actions.swift | 侧键动作执行（合成键/打开 App） |
| Sources/Model.swift | StoredState 配置模型（UserDefaults smoose.state） |
| Sources/UpdateModel.swift | 自动更新纯逻辑：SemVer 比较 + 版本清单解析（可离线编译） |
| Sources/Updater.swift | 自动更新运行时：拉版本源 / 下载 / 解压 / 替换 / 重启 |
| Sources/Views.swift | 所有 SwiftUI 界面 |
| Sources/HelpText.swift | 悬停解释文案表（HelpKey → 文案）+ `smooseHelp` 统一入口 |
| Sources/App.swift | @main：tap 安装 / 前台监听 / Onboarding |
| Tests/InterpTest.swift | 插值离线测试（需复制成 main.swift 编译） |
| Probe/main.swift | 指针加速度读写探针（写后还原，安全） |
| Probe/AXHelpProbe.swift | 悬停解释真机探针：从 WindowServer 读回每个控件的 AXHelp（见 §36） |
| run_tests.sh | 一键 harness（见 §7） |
| build.sh | swiftc 构建 + 证书签名 + icns 打包 |

## 1. 滚动平滑（核心）

**契约**：滚轮鼠标滚动被重建为连续曲线；最终滚动距离精确等于 Σ(原始格 × 倍率)；滚一半停下，页面停在半路不跳变。

**断言（harness §A）**：
- A1 单格 1×：总投递 == 预期总距离（误差 0）
- A2 连续 20 格 / 3 帧间隔：总量守恒
- A3 疯狂 60 格 / 每帧：总量守恒，单帧投递 ≤ 512
- A4 反向 + 非平滑轴：总量守恒，无符号反转错误
- A5 τ 公式：tau = 0.006 + smoothness² × 0.26
- A6 lag 防失控：单轴 lag > 1600px 截断

## 2. 距离倍率 / 最小步长

**契约**：speed = 0.2…8.0；minStep 以下微推被放大到至少 minStep。

**断言**：A7 speed=2.4 单格 → 24px 精确；A8 minStep 放大首位 ≥ (minStep × speed) 整数部分。

## 3. 双轴 / 反向 / 忽略触控板

**契约**：垂直/水平独立平滑与反转；连续滚动事件（field 88/99/123 任一非零）在 ignoreTrackpad=true 时整事件透传。

v1.5.0 起这条判定加了设备维度（见 §42）：`ignoreTrackpad` 只承担「没有设备级结论时的默认值」，
归属到设备后由 `DeviceScrollPolicy` 三层判定接管；归属失败时行为与上述契约逐字等价。

**断言（手工 M1）**：触控板双指滚动；观察 tap 无合成事件。

## 4. 每应用配置

**契约**：apps[bundleID] = profile 覆盖全局；预设一键套用。

两条「配了却静默失效」的修复（2026-11-01，用户实测反馈）：

1. **套用预设不得清掉加速键**：点「浏览器 / 干脆 / 丝滑」等预设时，只覆盖曲线参数
   （speed / smoothness / minStep），用户自己在「按住加速」里配好的修饰键与倍率必须原样保留。
   旧行为是 `prefs.global = p` 整体替换，`boostModifiers` 被清回 0 → 加速功能失效且无任何提示。
   例外：「跳过此 App」预设的 `enabled=false` 必须保留（不能被保留逻辑顺手打开）。
2. **新建每应用规则按白名单给建议档**：微信 / QQ / Slack / Discord / Teams（`ScrollProfile.chatBundleIDs`）
   这类自带滚动惯性的 App，新建规则时直接套「聊天软件」预设（speed 0.8），
   其余 App 没有建议档、回落「沿用全局」——不被强行改手感。

**断言（harness §B）**：profile(for:) 命中 app 配置；masterEnabled=false 返回 nil。

**断言（harness §S18-S24）**：`ScrollProfile.preset(named:preservingBoostFrom:)` 保留
boostModifiers/boostFactor 且覆盖 speed；「跳过此 App」仍 enabled=false；未知预设名返回 nil；
五个聊天 bundle id 全部命中「聊天软件」预设；Safari / VSCode 无建议档；
聊天预设倍率必须低于全局默认（防「建议档反而更快」）。

## 5. 侧键绑定

**契约**：按钮 3（中）/4（后侧）/5（前侧）绑定 ButtonAction；按下吞原击键，合成动作。

动作表（以 Sources/Model.swift 为准）：missionControl / launchpad / appSwitcher(⌘⇥) / showDesktop / back(⌘[) / forward(⌘]) / spaceLeft(^←) / spaceRight(^→) / screenshot(⇧⌘5) / copy(⌘C) / paste(⌘V) / none

**断言（harness §C）**：ButtonAction.allCases.count == 12；label 非空。新增 case 步骤：Model 加 case+label → Actions 加分支 → 本表加行 → harness 计数更新。

## 6. 指针控制（加速度 / 速度）

**契约**：
- 加速度：pointerAccelManaged=true 时外接鼠标 HID 键写为 value × 65536（IOFixed）；关闭时绝对不碰设备。
- 速度倍率：pointerSpeedManaged=true 时 mouseMoved delta × factor(0.2…4)，亚像素余量累积；拖拽事件不处理（保选区精度）。
- 设置热更新立即生效。
- 签名：build.sh 用 Apple Development 证书（DR 绑定证书非 cdhash），重编译部署后 TCC 授权保持。证书名变化时改 build.sh 标识串。

**断言**：
- D1（--device）：合成 mouseMoved(+5,+3) 在 0.5/2.0/关闭三档下 delta 变换正确。
- D2（手工）：合成滚轮 → 一串 userData 魔法值合成事件，指数衰减，总像素 = 原始 × 倍率，无回环。
- D3（手工）：Probe 3 次写入回读 ok=true，还原基线。

## 7. 一键 harness：./run_tests.sh

| 步骤 | 验证 | 失败含义 |
| --- | --- | --- |
| A | ScrollAxis + InterpTest 离线编译运行 | 插值 / 距离守恒坏了 |
| B | profile(for:) 命中逻辑离线断言 | 每应用 / 总开关坏了 |
| C | ButtonAction 计数与 label 完整性 | 按键动作枚举被改动 |
| D | 自动更新决策（SemVer / 清单解析 / 系统门槛）离线断言 | 版本比较或 GitHub 清单解析坏了 |
| D（--device） | 速度倍率合成事件 | 引擎 tap / 热更新坏了 |
| E | ./build.sh 构建通过 | 编译回归 |
| F | ./scripts/release.sh 产出端独立复核 | 发布出来的包装不上 / bundle id 漂移 |
| G | 编译**真实** `Sources/UpdateModel.swift` 反 drift | harness 副本与真源码漂移 |
| G2 | 文本守卫 `Sources/Updater.swift` 的 `httpMessage` 分支 | 副本更新了、真源码没更新 |
| G3 | 文本守卫 `Sources/Updater.swift` 的 `relaunch` 退出路径 | `NSApp` 隐式解包崩溃回归 |
| F2 | `release.sh` 参数解析 + `gh` 路径解析 | `--repo owner/name` / Homebrew gh 路径回归 |
| H | 编译真实 `Sources/` 断言自动更新安全加固 | https 强制 / Team ID / sha256 / 拒 ad-hoc 回归 |
| H26–H28 | `Updater.replaceApp(at:target:)` 回滚契约 | 替换成功 / 验签失败回滚 / 新包缺失回滚 |
| H29–H30 | 签名身份 Authority 变化检测 | 提取证书 CN / ad-hoc 为空 / 提示重新授权 |
| S18–S24 | 编译**真实** `Sources/Model.swift`：预设保留加速键 / 聊天 App 建议档 | 套预设清掉 boost、白名单漏 App、建议档反而更快 |
| S25–S27 | 文本守卫 `Views.swift` ↔ `ScrollBoost.maxScale` 同源 | 滑条写死上限、引擎上限被改成 0 / NaN |
| S28–S29 | 编译真 `Sources/ScrollAxis.swift` 验键位冲突判定 + Views 接线 | 加速键与透传键同键时无提示 |
| S30 | 文本守卫 `LogitechHIDPP` 事件驱动 | 回到 5 秒轮询、漏注册 removal、Unmanaged 引用泄漏 |
| S31 | 文本守卫 `PointerController` / `Model.swift` 配置通知 | 通知没真发、签名没判空、轮询太长(>10s)或退化成全量枚举、漏插拔回调、读数没进签名 |
| S32 | 编译真 `Sources/Updater.swift` 验 `dismiss()` 不丢已安装更新 | 守卫被删、守卫顺序错、busy 守卫被拿掉 |
| S33–S34 | 文本守卫菜单栏 / 关于页更新出口 | 菜单栏不显示下载/安装/待重启、加回「稍后再说」、关于页出口被挤掉 |
| S35–S39 | 游戏页出口 / 合成事件相位 / 点击刹车 / 接线守卫 | 相位常量漂移、收尾帧丢失、UI 与引擎脱节 |
| **I**（2026-11-06） | 编译真 `PointerController.swift` 验加速度签名对 **HID 参数读数漂移**敏感（14 项） | 系统把 `HIDMouseAcceleration` 重置回默认后永久短路（静置后起步发黏） |
| **T**（2026-11-09） | 编译真 `Sources/HelpText.swift` 查文案表 + `tw_guard` 查 `Views.swift` 接线（47 键 / 40 处挂载）+ 三趟变异 | 键没文案、两句重复、加了键忘了接线、摘掉挂载没人报（详见 §36） |

用法：
    ./run_tests.sh                                        # 普通终端，离线，PASS=109 FAIL=0
    SMOOSE_SWIFT_EXTRA=-disable-sandbox ./run_tests.sh    # 受限环境（CI / agent 沙箱，Swift 宏需子进程）

> ⚠️ **`--device` 的真实边界（2026-10-27 实测确认，勿再重复尝试）**：`--device` 段当前
> **不在 `run_tests.sh` 里实现**，SPEC 早期把它列为 D 段真机断言，但没有任何可执行断言。
> 原因是 macOS 在 CLI / harness 上下文里把这条路全堵了，逐条实测过：
>
> | 方案 | 实测结果 |
> | --- | --- |
> | CLI 进程装 `CGEventTap` + 合成事件 post 到 `.cghidEventTap` / `.cgSessionEventTap` / `.cgAnnotatedSessionEventTap` | tap 创建后 `tapIsEnabled` 立刻变 `false`，轮询 re-enable 也救不回；注入的 scrollWheel / mouseMoved **0 命中**。即便 `AXIsProcessTrustedWithOptions` 返回 true 也不管用 |
> | `lldb -p <pid>` attach 进已授权的 Smoose，Swift 表达式调 `handlePointerMove` | 能 attach，但产物 strip 过调试符号，`image lookup -s handlePointerMove` 空，`expr -l swift` 报 `cannot find 'ScrollEngine' in scope` |
> | `DYLD_INSERT_LIBRARIES` 注入断言 dylib 到 app 副本（bundle id 与真机一致以复用 TCC 授权） | app 副本起不来（`sandbox_extension_issue_file_to_process`）；换到合法路径后进程能起，但 `@_cdecl` 构造器不被触发、加 `__attribute__((constructor))` shim 后进程起不来。符号与 app 自身 `Sources/` 重复定义 |
>
> 结论：**指针速度改写这条链路目前没有可自动化的真机断言载体**。改 `handlePointerMove`
> 之后只能人工验证：开「指针速度倍率」→ 移动鼠标 → 手感是否随倍率变化。
> 相关源码逻辑由 H 段之外的编译期断言覆盖不到，请勿在 harness 里放一个假绿的 `--device`。

## 8. 配置注入与现场恢复

StoredState 注入用 <data> 包装 JSON（不是 <string>），defaults import 整份 plist；改完须重启 Smoose。
现场还原：关闭 pointerAccelManaged 后跑 Probe 一次可把加速度写回系统值；动 smoose.state 前先 defaults export 备份。

## 9. 未来功能落位规则

新功能必须同时落到：
1. SPEC.md 加「契约 + 断言」节
2. 可离线测的逻辑放纯逻辑文件（ScrollAxis 模式），配进 harness 某节
3. 真机 / 授权断言放 harness 的 --device 节
4. HANDOFF.md §8 勾掉对应项并更新「项目状态」表


## 10. 侧键高级绑定（2026-10-13 从 myMouseMagic 复刻）

**契约**：
- 交换后/前侧键：全局开关 `swapBackForward`，开启后 button 4 的事件按 button 5 处理（反之亦然）。
- 触发时机：`triggerOnMouseUp=false`（默认）按下触发；`true` 抬起触发。
- 每应用侧键覆盖：`appBindings[bundleID][buttonNumber] = actionRawValue`；留空的 App 走全局 `bindings`。
- 新动作 App Exposé：合成 ⌃↓（keycode 125 + maskControl）。

**断言（harness §C 扩展）**：
- C1 `ButtonAction.allCases.count == 13`（新增 appExpose）。
- C2 `StoredState.bindings(for:)` 纯逻辑测试：appBindings 有该 App 时覆盖 global；无时回退 global。
- C3 （手工 D3，--device）合成侧键 4/5 按下，观察键盘 tap 收到 ⌘C(8)/⌘V(9) 合成事件。

## 11. 滚轮行数（2026-10-14）

**契约**：`wheelLines` (0.2…5.0, 默认 1.0) 每格滚轮的行数缩放，只作用于离散滚轮事件（field 88/99/123 全零）；触控板 / Magic Mouse 的连续滚动不受影响。与距离倍率（speed）相乘生效：最终像素 = 原始格 × wheelLines × speed。

**断言**：
- E1（离线引擎日志，已验证）：注入 wheelLines=0.3，引擎内 `lineScale=0.3` 生效（rawY=10 → scaledY=3）。
- E2（手工）：真机浏览器滚动对比 0.5× vs 2× 的行距离（可感知差异明显）。
- E3：默认 1.0 时行为与改动前完全一致（回归安全）。

## 12. 跟手性优化（2026-10-14，反编译 BetterTouchTool 后移植）

契约：
- 自适应 tau：ScrollAxis.advance 里 lag 超过 24px 时按 24/lag 比例压缩时间常数（下限 baseTau 的 0.4 倍），快速甩动时越甩越跟手，消除「停住等追上」的顿挫。距离守恒不受影响（只改逼近速度不改目标）。
- 最小步长只对离散滚轮生效：prepare(continuous:) 为 true 时跳过 minStep 放大，触控板轻扫保留亚像素细节。

断言：
- F1（harness A 节）：距离守恒全过，自适应 tau 不改变最终投递总量。
- F2（离线）：lag 24px 时 tau 不变；lag 800px 时约 0.55 倍；lag 1600px 以上 0.4 倍封底。
- F3（手工）：真机连续快滚 20 格，确认尾段不停顿、总距离守恒。

## 13. 每应用滚轮调校（2026-10-14）

契约：
- 微信等聊天软件自带滚动惯性，全局倍率叠上去会过快。新增「聊天软件」预设：speed 0.8 / smoothness 0.45 / minStep 2.5。
- 每应用配置通过 apps[bundleID] 覆盖全局；bundle id 为 com.tencent.xinWeChat（微信）、com.tencent.qq（QQ）。

断言（真机已验）：
- G1 微信前台 → 引擎解析 speed=0.80（per-app 覆盖生效）。
- G2 其他 App 前台 → 引擎解析 speed=全局值（fallback 正常，Safari 实测 1.50）。
- G3 harness A/B/C/E 全过（预设新增不影响距离守恒与枚举计数）。

## 14. 反编译 myMouseMagic 深度复刻（2026-10-16）

契约：
- **抬起触发配对抑制**：`triggerOnMouseUp=true` 时 DOWN 被吞掉并记入 suppressedButtons；UP 到来时只有配对的那次才执行动作并被吞掉。孤立的 UP（无配对 DOWN）不触发、不吞。避免残留半边事件触发系统默认行为（myMouseMagic MouseEventService 的 suppressedButtons 模式）。
- **权限双向监测**：信任轮询常驻。授权被系统撤销时主动停 tap（Revoked 分支）；恢复授权后自动重建（Granted 分支）。之前只在「未授权→授权」单向恢复。
- **按键测试面板**：按键页新增「按键测试」区块，实时显示按下的鼠标按键编号。双监听：local monitor 捕获本 App 前台事件，global monitor 捕获其他 App 前台事件（myMouseMagic ButtonsSettingsViewController 的 localMonitor + globalMonitor 模式）。
- **单实例保护**：启动时检测同 bundleID 的其他进程，发现重复实例弹窗提醒后退出（myMouseMagic AppDelegate 的 alreadyRunning 模式）。防止 open -n 双启动导致双 event tap 冲突。
- **退出确认**：菜单栏面板退出按钮加二次确认弹窗，防止误触（myMouseMagic 的 quitConfirm 模式）。

断言（已验证）：
- H1 合成 button 3 / 4 事件 CGEventPostToPid 后，AX 树显示「检测到按键 3」「检测到按键 4」（真机验证通过）。
- H2 权限撤销后 System Events 收回信任 → 1 秒内 tap 停止；恢复信任 → 1 秒内 tap 重建（代码逻辑审查，未做真机撤销测试）。
- H3 harness A/B/C/E 全过（2026-10-16 PASS=4 FAIL=0）。
- H4 open -n 双启动：第二实例弹「已在运行」后自动终止，只剩一个进程（真机验证通过，2026-10-16）。

来源：rea-decompiler 反编译 myMouseMagic.app（com.biomsoft.myMouseMagic v1.0，Mach-O universal 866KB），报告位于 /tmp/rea-mmm/re-myMouseMagic.md。

## 15. 设置窗口多屏定位修复（2026-10-18）

契约：
- **现象**：用户报告「界面打不开」。实际是设置窗口能打开，但被还原到了左侧副屏（-1152,-1079 1152x2048 竖屏），主屏上看不到任何窗口。
- **根因**：SwiftUI `Settings` 场景把窗口位置持久化到 UserDefaults 的 `NSWindow Frame com_apple_SwiftUI_Settings_window`，其末尾四元组记录上次所在的屏幕。一旦该值是副屏，之后每次打开都还原到副屏。这不是崩溃，也不是代码缺陷，是 macOS 多屏窗口位置记忆的固有行为。
- **修复**：扩展现有的 5 秒 healTimer（原本只守护 status item），增加设置窗口位置检查——对每个可见的带标题栏窗口，若其中心点不在主屏 frame 内，则移动到主屏可见区域居中。与 status item 的自愈逻辑同源，不依赖任何委托回调。
- **设计取舍**：菜单栏图标本就固定在主屏（多屏/幽灵屏环境的既有决策），设置窗口跟随主屏是一致的。代价是用户无法把设置窗口留在副屏——下次 heal 会被移回。

断言（已验证）：
- I1 将 `NSWindow Frame com_apple_SwiftUI_Settings_window` 手工写为副屏坐标（`-781 533 560 600 -1152 13 1152 2018`），重启并 `open smoose://settings` 后，窗口落在主屏 (597,278)，`kCGWindowListOptionOnScreenOnly` 计数为 1。
- I2 App 重新持久化的 frame 变为 `476 202 560 600 0 0 1512 949`，末尾 `0 0 1512 949` 即主屏，证明位置已被纠正并记住。
- I3 harness A/B/C/E 全过（2026-10-18 PASS=4 FAIL=0）。

备注：排查过程中曾误判为 MichaelClip 的问题并做了大量无效改动，实际对象一直是 Smoose。教训：用户说「打不开」而未指明 App 时，应先确认目标进程与窗口状态再动手。

## 16. 指针 tab 图标符号名修正（2026-10-18）

契约：
- **现象**：用户报告「看不到图标」，截图显示 tab 栏「指针」只有文字没有图标。
- **根因**：tab 标签用了 `systemImage: "arrow.cursor"`，这不是 SF Symbols 的有效名称（有效名是 `cursorarrow`，内容区图标用的就是它）。无效符号名时图标退化为残缺/不渲染。
- **修复**：`Label("指针", systemImage: "arrow.cursor")` → `Label("指针", systemImage: "cursorarrow")`。同时核查了全部 9 处符号名，其余均有效。

断言（已验证）：
- J1 同状态对比（指针 tab 选中）截图：修复前图标是左边缘的残缺图形，修复后是完整居中的实心箭头。
- J2 内容区「指针卡片」的 `cursorarrow` 图标以 accent 蓝正常渲染（蓝色像素簇 + 箭头形状确认）。
- J3 tab 栏 5 个 tab 的图标全部渲染（粗渲染可见 5 个图标簇）。
- J4 harness A/B/C/E 全过（2026-10-18 PASS=4 FAIL=0）。

## 17. 桌面图标启动无反馈修复（2026-10-18）

契约：
- **现象**：用户报告「窗口只能显示状态栏打开 桌面无法显示」。桌面是指向 /Applications/Smoose.app 的别名，双击后 App 启动但屏幕无任何窗口。
- **根因**：Smoose 是 `LSUIElement = true` 的菜单栏 App，启动后只装 status item，不开窗口；且未实现 `applicationShouldHandleReopen`，双击别名（已运行时）只触发激活，不弹窗口。
- **修复**：
  1. 新增 `applicationShouldHandleReopen` → 打开设置窗口（App 已运行时双击别名/Dock 图标）。
  2. 冷启动后延迟 0.8s 检查 `NSApp.isActive`：被激活（用户双击）才开窗口；未激活（登录项启动）不开，避免每次登录弹窗。

断言（已验证）：
- K1 冷启动 `open ~/Desktop/Smoose`（桌面别名）→ 设置窗口出现在主屏 (597,278)，onscreen=1。
- K2 App 已运行时 `open` 别名 → 窗口保持 focused/main，onscreen=1。
- K3 harness A/B/C/E 全过（2026-10-18 PASS=4 FAIL=0）。
- K4 登录启动不开窗：由 `NSApp.isActive` 门禁保证（代码逻辑，未做注销登录实测）。

## 18. 桌面双击启动无窗口修复（2026-10-18，纯 AppKit 化）

契约：
- **现象**：用户报告「窗口只能显示状态栏打开 桌面无法显示」「桌面双击 Smoose 弹不出」。桌面别名指向 /Applications/Smoose.app，双击后 App 启动但无窗口。
- **根因链**（四个问题叠加）：
  1. `.accessory` 激活策略（LSUIElement）下 App 无法被 LaunchServices 激活，`open` 已运行实例完全空操作（不发 reopen、不触发任何回调）。
  2. SwiftUI `Settings` 场景的窗口一关即销毁，`showSettingsWindow:` 再也重开不了（URL scheme 也失效）。
  3. `.regular` 策略下 SwiftUI `Settings` 场景会在启动时自动弹出空窗口（900x450、EmptyView）。
  4. 未实现 `applicationShouldTerminateAfterLastWindowClosed`，关窗后 App 退出。
- **修复**：
  1. 激活策略 `.accessory` 改为 `.regular`，并在 didFinishLaunching 手动 activate。
  2. 去掉 SwiftUI App 协议，改用纯 AppKit 入口（Sources/main.swift），彻底消除 Settings 场景自动弹窗。
  3. 设置窗口改为 AppDelegate 手动管理（NSWindow + NSHostingView），windowShouldClose 返回 false 并 orderOut —— 关闭只隐藏不销毁，可反复重开。
  4. applicationShouldTerminateAfterLastWindowClosed 返回 false。
  5. 冷启动总是打开设置窗口。

断言（已验证）：
- L1 冷启动 open ~/Desktop/Smoose 后仅一个窗口 Smoose 560x548，无空 Settings 窗口。
- L2 隐藏窗口后 open ~/Desktop/Smoose，PID 不变（reopen 非重启），窗口重新出现，App 成为前台。
- L3 关窗后 App 存活。
- L4 harness A/B/C/E 全过（2026-10-18 PASS=4 FAIL=0）。

已知取舍：
- App 现在有 Dock 图标（.regular 的必然结果）。若希望恢复无 Dock 图标的纯菜单栏形态，需放弃「桌面双击弹窗」这一需求，二者不可兼得。
- 登录时启动也会弹设置窗口。如需区分，可在 main.swift 检测登录项启动来源。

## 19. 指针起步慢补偿（2026-10-18）

契约：
- **现象**：用户报告「鼠标刚移动时候会很慢 后面正常」——典型的指针加速曲线症状。
- **诊断**：只读探针实测鼠标 `HIDMouseAcceleration = 0.0`，即 Smoose 的写入已生效（严格线性）。但慢启动依旧，证明 macOS 在 HID 参数之上还有一层自己的指针加速曲线，`HIDMouseAcceleration=0` 关不掉它（macOS 27.0.1 实测）。
- **修复**：在 `handlePointerMove` 增加线性化补偿——当 `pointerAccelManaged` 开启时，对幅度 < 8px 的小幅移动按 `1 + (8 - mag) * 0.22` 放大（1px → 2.54×，4px → 1.88×，8px → 1×），大幅移动不干预以免后程过快。与用户速度倍率相乘。
- **效率考虑**：只有小幅移动走「改写+重投递」路径，大幅移动仍直接透传，不为全量鼠标事件增加延迟。

断言（已验证）：
- M1 只读探针确认 `HIDMouseAcceleration = 0.0`（Smoose 写入生效）。
- M2 harness A/B/C/E 全过（2026-10-18 PASS=4 FAIL=0）。
- M3 部署二进制与构建产物 md5 一致，冷启动窗口正常。
- M4 补偿强度是单个常量（0.22），不适配时改这一个数字即可，无需改结构。

未验证项：
- 补偿后的实际手感需用户真机确认（无法程序化模拟指针移动的主观感受）。


## 19 修正. 指针线性化的正确做法（2026-10-18）

调补偿依然不对。用户反馈「要么关闭要么别变大」后找到真根因。

**真根因**：事件在 cghidEventTap 拦截后又从 cghidEventTap 重投递，macOS 会把这个事件再过一遍指针加速曲线。所以无论怎么调补偿系数都不对：放小了起步依然肉（被曲线压回去），放大了低速窜一大截（被曲线二次放大）。

**修复**：改为 event.post(tap: .cgSessionEventTap) —— 从 session 层投递，绕过加速曲线。delta 是多少，光标就动多少，这才是真正的线性。同时删掉所有补偿系数。

**机制验证**：独立程序向 session 层投递 delta=(40,0) 的 mouseMoved，实测光标 X 轴精确移动 40.0px（与 delta 完全一致，加速曲线未参与）。

**代价**：接管加速度时每个 mouseMoved 都要走改写+重投递路径（原来可直接透传）。开销很小，但存在。

**备注**：真正的线性感受还取决于系统跟踪速度。若觉得整体慢，调高该值即可，Smoose 不应自己再叠一层缩放。

## 20. 光标放大开关（2026-10-18）

契约：
- **需求**：加一个「快速移动鼠标时鼠标图标面积变大」的开关。
- **定位**：这是 macOS 自带功能「摇动鼠标指针以定位」（系统设置 → 辅助功能 → 显示），描述为「快速来回移动鼠标指针以放大」。Smoose 只提供入口，不自己实现放大逻辑。
- **偏好键**：`.GlobalPreferences` 的 `CGDisableCursorLocationMagnification`。键名带 Disable，语义反转：
  - 功能开 → 键 = false（0）
  - 功能关 → 键 = true（1）
- **映射确认方式**：GUI 实测——点击系统设置复选框前后各读一次键值，确认 勾选↔0、不勾↔1。
- **同步方向**：启动时以系统状态为准（用户可能在系统设置里改过），Smoose 的开关不覆盖系统；用户拨动 Smoose 开关时才写入系统。

断言（已验证）：
- N1 独立程序复现控制器读写逻辑：apply(true)→键 0/systemEnabled true，apply(false)→键 1/systemEnabled false，往返一致。
- N2 启动后系统键保持原值 1（未被 Smoose 覆盖）。
- N3 harness A/B/C/E 全过（2026-10-18 PASS=4 FAIL=0）。

实现：
- `Sources/CursorZoom.swift`：读写系统偏好键（含键缺失时按系统默认开启的处理）。
- `Model.swift`：新增 `cursorZoomEnabled` 持久化字段。
- `Views.swift` PointerTab 新增「光标放大」Section + Toggle，onChange 时写入系统。
- `App.swift` 启动时 `syncCursorZoomFromSystem()` 以系统状态校准 UI。

## 20 修正. UserDefaults.standard 写 .GlobalPreferences 不落盘（2026-10-18）

**坑**：首版用 `UserDefaults.standard.set` 写 `CGDisableCursorLocationMagnification`，用户反馈「开关关闭没效果」。

**实测证据**（macOS 27.0.1）：
- Swift 进程 `UserDefaults.standard.set(false, ...)` 后进程内读回 0
- 但 `defaults read .GlobalPreferences CGDisableCursorLocationMagnification` 仍为 1
- `plutil -p ~/Library/Preferences/.GlobalPreferences.plist` 直接读文件也是旧值
- 等 3 秒后依然不变 —— 写入从未落盘，系统永远收不到变更

**修复**：改用 `UserDefaults(suiteName: ".GlobalPreferences")`。实测该方式的写入立即落盘，`defaults read` 能读到。

**结论**：在现行 macOS 上，`UserDefaults.standard` 对 `.GlobalPreferences` 域**只读不写**（读能读到旧值，写只进进程缓存）。凡是要改系统级全局偏好的功能，必须用 `UserDefaults(suiteName: ".GlobalPreferences")` 或 `CFPreferencesSetValue` 显式指定域。

## 20 修正 2. CGAssociateMouseAndMouseCursorPosition 会造成 Dock 粘滞（2026-10-19）

**现象**：用户反馈「在程序坞中，鼠标会被程序的图标粘住」。排查发现是上一版为了强制光标放大开关生效，在 `CursorZoomController.apply` 里调用了 `CGAssociateMouseAndMouseCursorPosition(0)`。

**原因**：该调用会把鼠标和光标解绑，系统随后把 Dock 图标当成悬停/拖拽目标，表现为「粘住」。关闭光标放大后用户实测「光标不放大，也会粘住」，证明副作用独立于光标放大本身。

**修复**：从 `CursorZoomController.apply` 移除该调用。开关只写偏好键，接受系统可能要重启 Smoose / 注销后才完全生效。

**禁止**：不要再往这个开关里加 `CGAssociateMouseAndMouseCursorPosition`。

## 20 修正 3. Dock 图标粘住的真正根因（2026-10-19）

**现象链**：用户报告「在程序坞中，鼠标会被程序的图标粘住」，且关闭光标放大后仍复现。

**两个叠加原因**：
1. 上一版在 `CursorZoomController.apply` 里调用了 `CGAssociateMouseAndMouseCursorPosition(0)`，把鼠标与光标解绑，造成 Dock 把图标误判为拖拽目标（已移除，见修正 2）。
2. `ScrollEngine.handlePointerMove` 在 `pointerAccelManaged=true` 时也会吞掉 `mouseMoved` 事件、改写 delta 后从 session 层重新合成投递。合成事件在部分 UI（尤其是 Dock）里表现为异常输入，图标会被「粘住」。

**修复**：
- `handlePointerMove` 只在真的需要改速度时才改写事件；`pointerAccelManaged` 不再作为改写条件。
- 改写后不再吞事件重建，而是原地改 delta 后 `Unmanaged.passUnretained(event)` 放行。
- 加速度接管继续由 `PointerController` 在 IOHID 层完成（写 0），与这里互不干扰。

**验证**：`run_tests.sh` PASS=4 FAIL=0；构建通过；已重新部署并启动。用户需手动确认 Dock 是否还会粘住。

## 20 修正 4. Dock 放大失效（2026-10-19）

**现象**：上一版修复「Dock 粘住」时，把 `handlePointerMove` 改成了只在 `pointerSpeedManaged` 时改写事件，并把 `pointerAccelManaged` 从改写条件里去掉。结果接管加速度时（硬件加速度写 0），Dock 的 hover 放大失效。

**根因**：`handlePointerMove` 在 `pointerAccelManaged=true` 时仍然吞掉 `mouseMoved` 事件、改写 delta 后从 session 层重新合成投递。合成事件在 Dock 里不再触发 hover 放大动画。

**修复**：
- `handlePointerMove` 增加 Dock / Finder 前台白名单：这两个 App 前台时**不改写任何鼠标移动事件**，原样放行，保证 Dock 的 hover 放大和 Finder 拖拽反馈正常。
- 其他 App 前台时，继续只在 `pointerSpeedManaged` 且 factor != 1 时改写，改写后原地放行（不吞事件重建）。

**验证**：
- `run_tests.sh` PASS=4 FAIL=0
- 合成鼠标事件移到 Dock 图标上，Smoose 图标正确放大（截图确认）
- 构建、签名、部署通过

## 21. 自动更新（2026-10-22 · 同日二次修订）

### 契约

- **检查频率**：`autoCheckUpdates=true`（默认）时每 24 小时静默检查一次，启动后 5 秒触发首次检查；关闭后只在用户点「检查更新」时联网。
- **失败重试间隔 1 小时**（`Updater.retryInterval`）：失败时也写 `lastCheck` 时间戳，若仍按 24h 节奏，启动时断一次网会让接下来 24 小时都不再静默检查（2026-10-22 实测缺陷）。`checkIfNeeded()` 读 `smoose.update.lastCheckFailed` 标记决定用哪个间隔。
- **版本源**：默认 `https://api.github.com/repos/cpufreestyle/Smoose/releases/latest`；用户可在「关于 → 自动更新」覆盖为任意自建 JSON / GitHub Releases API 地址（存 `UserDefaults` key `smoose.update.feed`，**不进 StoredState**，避免发布配置和手感配置混在一起）。
- **默认版本源当前状态（2026-10-22，已打通）**：仓库 `https://github.com/cpufreestyle/Smoose` 已创建为 public，已发 v1.1.0 与 v1.2.0 两个 Release，asset 为 `Smoose-<version>.zip`（`content_type: application/zip`）。默认源对用户**真实可用**：实测 `GET /releases/latest` 返回 200，`UpdateManifest` 解出 `version=1.2.0` + `browser_download_url`，`decide` 对旧版报 `available`；安装包 HTTP 200 可下载。**仓库必须 public**——App 的版本源请求不带认证，private 仓库 API 会返 404，自动更新直接失效。
- **开箱可用的替代路径**：用户也可在「关于 → 自动更新」填自建 JSON 版本源（形状见下），不依赖 GitHub。
- **版本源形状**：同时吃两种格式（`Sources/UpdateModel.swift: UpdateManifest`）：
  1. 自建 JSON：`{"version":"1.1.0","url":"https://.../Smoose.zip","notes":"...","minSystem":"14.0"}`
  2. GitHub Releases API：`{"tag_name":"v1.1.0","assets":[{"name":"Smoose.zip","browser_download_url":"..."}],"body":"..."}`
- **只有新版才提示**：`SemVer` 比较，`1.2.10 > 1.2.9`、`1.10.0 > 1.9.9`；`1.0 == 1.0.0 == v1.0`；预发布版 < 正式版；`+build` 元数据不参与比较。
- **系统门槛**：清单带 `minSystem` 且当前 macOS 更低时，明确提示「需要 macOS X 或更高」，不进入下载流程（而不是下载一个装不上的包）。
- **安装包地址**：只有以 `.zip/.dmg/.tar.gz` 结尾、或 `content_type` 是 `application/zip` / `application/x-zip-compressed` / `application/x-apple-diskimage` 这类归档 MIME 的 URL / asset 才会被当成下载地址。GitHub Releases 的 `content_type` 就是无后缀 MIME，只匹配后缀会漏掉它。**GitHub 的 `url` 字段是 API 地址不是下载地址**，必须从 `assets[].browser_download_url` 里取。
- **安装**：发现新版本后先停在「发现新版本 vX + 下载并安装 / 暂不更新」（`Updater.Phase.updateFound`），用户点了「下载并安装」才走下载 → `/usr/bin/unzip` 解压 → 递归找 `Smoose.app` → 替换 `/Applications/Smoose.app` → `NSWorkspace.openApplication(createsNewApplicationInstance:)` 起新进程后退出旧的。旧版先搬到临时目录，替换失败会搬回去。**检查链路绝不能直接跳到「立即重启」**——那会重启到同一个旧版本（2026-10-22 缺陷，`downloadAndInstall()` 曾经没有任何 UI 入口）。
- **失败必须给可操作原因**：地址无效 / 无法连接 / HTTP 4xx / 清单无法解析 / 缺安装包地址 / 系统版本不够，各自独立文案。
- **不重复打扰**：静默检查（定时、启动）失败不弹窗、不写状态，只有用户手动点「检查更新」才显示错误。
- **静默检查也必须置位 phase**：发现新版本时无论 `interactive` 与否都推到 `Phase.updateFound`，菜单栏面板顶部因此有横幅，用户点开图标就能处理。只在 `interactive=true` 时置位的话，不主动打开「关于」页的用户永远看不到新版，自动更新退化成手动更新（2026-10-22 缺陷）。
- **跳过此版本**：`skipVersion(_:)` 把版本号写进 `UserDefaults` key `smoose.update.skipped`（数组）。被跳过的版本静默检查不再提示；手动检查时显示 `Phase.skipped(v)` 明确告知「已跳过」，而不是什么都不说。
- **下载进度是真实增量**：用 `URLSessionDownloadDelegate` 而不是 completion-handler，否则百分比一直停在 0% 然后突然跳完（2026-10-22 缺陷）。
- **安装过程在后台队列**：解压 + 拷贝丢到 `DispatchQueue.global(qos: .userInitiated)`，主线程不卡，「正在安装」界面保持响应。
- **安装前校验 bundle id**：版本源是用户可填的任意地址，替换 `/Applications/Smoose.app` 前必须读新 App 的 `CFBundleIdentifier`，不等于 `app.smoose.macos` 就中止（`UpdateInstallError.wrongBundle`），防止一个不相关的 App 覆盖掉用户的正版。
- **更新链路是远程代码执行入口，必须验身份（2026-10-26 P0，2026-10-27 补 harness）**：App 持有辅助功能权限，所以「更新」等同于把任意代码放进高权限位置。四道关缺一不可：
  1. **强制 HTTPS**：`Updater.validatedURL(_:)` 只放行 `https`；`http` 仅限回环（`localhost` / `127.0.0.1` / `::1`，供自建源自测）。**版本源地址与下载地址都过这一关**。明文 http 的响应可被链路上任何人改写 = 一次劫持即 RCE。IPv6 回环要先把 `URLComponents.host` 的方括号剥掉再比（2026-10-27 实测：不剥则 `[::1]` 永远匹配不上，承诺的放行失效）。
  2. **SHA-256 校验**：`UpdateManifest.sha256`（也认 `sha256_sum` / `digest`），版本源给了就验、没给就跳过（不阻断既有流程）。流式计算，不把整个包读进内存。
  3. **codesign 完整性**：`codesign --verify --deep --strict`。
  4. **发布者身份**：比对 `codesign --display --verbose=4` 输出的 `TeamIdentifier` 与 `Updater.expectedTeamIdentifier`（默认 `6U2DQJ6Z2N`，可用 Info.plist 的 `SmooseUpdateTeamID` 覆盖）。ad-hoc 签名能过完整性校验但拿不到 Team ID，必须拒。拷贝落盘到 `/Applications` 之后**再验一次**，失败回滚原版——不留「旧版没了、新版不可信」的半截状态。
  ⚠️ **Team ID 不是证书名括号里那串**：本机签名身份是 `Apple Development: qm0819@hotmail.com (5F66DDWD6H)`，但 `codesign` 报告的 `TeamIdentifier=6U2DQJ6Z2N`。照抄证书名会让每次更新都被拒（2026-10-26 实测踩到）。
  ⚠️ **bundle id 不是身份校验**：它只是 Info.plist 里的字符串，谁都能写，只能挡住「下错包」，挡不住攻击者。
- **发布端必须同标准自检**：`scripts/release.sh` 打出包后除 bundle id / zip 布局外，还要确认拿得到 `TeamIdentifier`——ad-hoc 直接 `exit 1`，避免产出「用户永远装不上」的包；并额外产出 `dist/Smoose-<ver>.json`（含 sha256），可直接自托管当版本源。
- **构建签名三级回退**（2026-10-27）：`SMOOSE_SIGN_ID` 环境变量 → 自动探测本机钥匙串里的 Apple Development 证书 → ad-hoc 并明确警告。只认环境变量会让默认路径坏掉：不 export 就产出 ad-hoc 包，被上面的发布端自检拒绝（2026-10-27 实测 F stage 直接红）。
- **重启自己不能崩**：`relaunch()` 里退出旧进程必须写 `if let app = NSApp { app.terminate(nil) } else { exit(0) }`。`NSApp` 是隐式解包的全局 optional，在探针 / 单元测试 / 无 NSApplication 的上下文里是 nil，直接 `NSApp.terminate(nil)` 会 `Fatal error: Unexpectedly found nil`（2026-10-22 端到端实测崩在这行）。
- **发布端必须真签名**：测试用的「假新版」不能靠 `plutil` 改 Info.plist 生成——那会让 `_CodeSignature` 与 Info.plist 不符，`codesign --verify` 报 `invalid Info.plist`，装上去 LaunchServices 直接拒绝启动（`Launch failed`）。必须改版本号后重跑 `build.sh` 重新签名。

### 断言（harness §D，已验证）

- D1 版本比较：`1.0.0 == 1.0`、`v2.0 == 2.0.0`、`1.2.10 > 1.2.9`、`1.10.0 > 1.9.9`、`2.0.0 > 2.0.0-beta.1`、`1.0.0-alpha < 1.0.0-beta`、`1.2.3+build9 == 1.2.3`；`abc` / `1.x.3` 解析失败返回 nil。
- D2 决策：新版 → `available`；同版本 / 旧版本 → `upToDate`；`minSystem` 高于当前系统 → `systemTooOld`；相等 → 放行；GitHub `tag_name` + `assets` 形状 → `available`；`{"message":"Not Found"}` 和非 JSON → `malformed`。
- D3 安装包地址抽取：`url` 指向 `api.github.com/...` 时不当作下载地址，改从 `assets` 取 `.zip`。
- D4 安装包地址抽取（`installURL(json:)` 独立断言，与 `Manifest.init(from:)` 同源）：自建 JSON 的 `.zip` URL 直接采用；GitHub `assets[].name` 带 `.zip` 后缀时采用；**GitHub `assets[].content_type` 是 `application/zip` 这种无后缀 MIME 时也要能认出来**（2026-10-22 真实缺陷：此前只匹配后缀，导致所有 GitHub 用户「看得到新版、下载不到安装包」）；`url` 是 API 地址或清单里没有安装包时返回 nil。
- D5（--device）：真机点「检查更新」→ 状态文案；点「下载并安装」→ ProgressView 走完 → 「立即重启」→ 新版本号生效。
- D6 静默检查也要置位 phase（`silentPhase(current:json:skipped:)`，2026-10-22 缺陷回归）：新版 → `updateFound`；同版本 / 旧版本 → `idle`；版本在跳过集合里 → `skipped`；跳过的不是这个版本 → 照常 `updateFound`。
- D6b 跳过集合：`skipped: ["1.2.0"]` 时 v1.2.0 → `skipped`；`skipped: ["1.3.0"]` 时 v1.2.0 → `updateFound`（只跳命中的那个，不连坐）。
- D7 状态机闭环：`Phase` 覆盖 `idle / checking / updateFound / downloading / installing / readyToRelaunch / skipped / failed`，`isBusy` 只对 `checking / downloading / installing` 为真；`downloadAndInstall()` 在 `updateFound` 和 `skipped` 下都不被 `isBusy` 挡住（离线断言）。
- D8 2026-10-22 harness `PASS=5 FAIL=0`（A 插值 / B profile / C ButtonAction / D 自动更新决策 / E 构建签名）。
- D9 Asset 的 snake_case 键映射（2026-10-22 真实缺陷回归）：GitHub 发 `browser_download_url` / `content_type`，而 `Asset` 若没有 `CodingKeys`，合成解码按属性名 camelCase 查找，`name` 因为两种拼写相同仍能解出，于是「发现了新版但 `url=nil`」——用户看得到新版却永远下载不到安装包（真机「关于」页表现为「版本源没有提供安装包地址」）。D9 snake_case URL / D9b 仅 MIME / D9c 仅 `.zip` 后缀 / D9d 非归档 asset 忽略。
- D9e `name` 兜底只在它本身是合法版本号时才生效：`{"name":"Smoose 1.5.0"}` 这种 GitHub release 标题 `SemVer` 解析不出来，必须判 `malformed` 而不是瞎猜一个版本号；`{"name":"1.5.0"}` 才走 `.available("1.5.0")`。（2026-10-22：这条断言原本写反了，与真源码行为相反，且一直被下面的 FIFO 假绿掩盖。）
- **D11 harness 段数演进（快照，非当前值）**：2026-10-27 第七轮为 `PASS=11 FAIL=0`（A / B / C / D / E / G / G2 / G3 / F / F2 / H）；随后 G2b（D16，11→12）、G2c（D17，12→13）相继加入。D17 当时是 `PASS=13 FAIL=0`（十三段 A B C D E G G2 G2b G2c G3 F F2 H）；此后持续增加，**当前值为 2026-11-06 的 `PASS=27 FAIL=0`**（含 I 段 14 项）。上面各节的 `PASS=4` / `PASS=5` / `PASS=11` / `PASS=13` / `PASS=26` 都是当日快照，别当成现值。
- **D16 upToDate 必须有可见反馈（2026-10-29，用户实测反馈「检测更新没有成功」）**：检查成功且已是最新时，
  `Updater.check` 必须把 `phase` 置为 `.upToDate(当前版本号)` 而不是 `.idle`，`UpdateStatusView` 必须显示
  「已是最新版本 v<当前版本>」。此前 `.idle` 映射 `EmptyView`，用户点「检查更新」后除时间戳外零反馈，
  把「没有新版」误读成「检查失败」。反 drift：harness G2b 文本守卫（Phase case、置位语句、Views 分支三处都要在）。
  当前 `PASS=12 FAIL=0`（新增 G2b 后 11→12）。
- **D17 限流与弱网韧性（2026-10-29 优化轮）**：三项契约，harness G2c 文本守卫（8 项）守住。
  1. **ETag 条件请求**：检查更新带 `If-None-Match`（ETag 存 `smoose.update.etag`），且**必须**
     `cachePolicy = .reloadIgnoringLocalCacheData` —— 实测默认 cachePolicy 下 URL 缓存把 304 在内部展开成
     200，分支永远进不去。命中 304 时复用 `smoose.update.lastGoodBody` 缓存体走同一 `applyDecision`。
     动机：GitHub API 未认证限流 60 次/h/IP。304 已实测（独立探针 + 真机两轮静默检查）。
  2. **断点续传**：下载失败时保存 `resumeData`（`smoose.update.resumeData`），下次 `downloadTask(withResumeData:)`
     续传；成功后清除。下载超时 `timeoutIntervalForRequest = 120`（此前 60s 在慢网络下截断出 732KB 残包的教训）。
  3. **`pointerRemX/Y` 数据竞争收尾**：`handlePointerMove` 的 rem 累积全程持锁（早退分支先 unlock），
     §7 挂了很久的「轻微竞争」已修。G2c-8 断言「unlock 之后不得再访问 rem」，变异验证可抓回归。
  4. **`profile(for:)` 帧循环缓存**：滚动/帧循环热路径读 `cachedProfile`（120Hz 下每秒几百次字典查找 → 0），
     缓存只在 `apply()`（配置变更）与 `setActiveApp()`（App 切换）两个低频失效点重建。
     G2c-10 断言重建点恰好两处、G2c-11 断言热路径不得直接查字典。
  当前 `PASS=13 FAIL=0`（新增 G2c 后 12→13）。
- **H 安全加固断言（2026-10-27 新增，直接编译真实 `Sources/`）**：10-26 加的安全加固原先一条断言都没有（`run_tests.sh` 还停在 10-23），H 把它们固化成可执行断言，现为 **25 项**——HTTPS 强制 11 项（H1-H11，含 IPv6 回环、`127.0.0.1.evil.com` / `localhost.evil.com` 前缀子域伪装）、默认 Team ID（H12）、sha256 与系统 `shasum` 逐字节对齐（H13）、manifest 三种 sha256 键名与空串/空白处理（H14-H19）、**H20/H21/H22 按拒因 case 断言**（ad-hoc 重签 → `notSigned`；签名后被篡改 → `signatureInvalid`；官方包 → 必须通过，防一律拒绝）、**H23/H24 前置自检**（Mach-O 首字节必须是 `0xCF`/`0xCA`；Mach-O 自身 `Signature=adhoc`）、**H25 teamMismatch**。
  - ⚠️ **H20 单独拿出来仍是弱断言**：文本 Mach-O 与「Mach-O 缺失」两种假包都会返回 `notSigned`，与真 Mach-O 的 ad-hoc 包**拒因完全相同、无从区分**。H20 的效力依赖 H23/H24 守前置，**三者是一组，拆开删等于把假绿放回来**。反向验证：三种假包场景下 H23 全红、H24 红两种。（2026-10-27 第四轮实测，明细见 HANDOFF §6.1c。）
  - 为此 `UpdateInstallError` 从 `private` 放开为 internal，并拆出 `notSigned` / `teamMismatch(actual:expected:)`，与 `signatureInvalid` 三者可辨。
  - **H25 `teamMismatch` 的载体（2026-10-28）**：造不出「有 Team ID 但不是我们的」的包（本机只有一个 Team 的私钥，
    `/Applications` 里也没有第三方签名 App）。解法是利用 `expectedTeamIdentifier` 支持 Info.plist 覆盖 ——
    harness 把同一个测试二进制再包进一个 `.app`，塞 `SmooseUpdateTeamID=FAKETEAM01`，
    于是那份**真实的官方包**（Team=6U2DQJ6Z2N）就会走到 `teamMismatch` 分支。
    第二趟用 `SMOOSE_H_PASS=2` 触发，且必须在开头 `exit` —— 否则它会把依赖默认期望值的 H1–H24 也跑一遍而全红。
    H25PRE 前置自检确认「期望值确实被改掉了」，注入失败即报红（否则这趟会静默退化成什么都不验）。
    已做变异验证：把 `guard team == expected` 放宽后，H25 如预期 FAIL。
- D12 `relaunch()` 退出路径（2026-10-22 第五轮，端到端实测崩溃）：`NSApp` 是 `NSApplication?` 的隐式解包全局，在没有 `NSApplication` 的上下文里是 nil，`NSApp.terminate(nil)` 直接 `Fatal error: Unexpectedly found nil`。契约：必须 `if let app = NSApp { app.terminate(nil) } else { exit(0) }`。真源码由 G3 反 drift 守住（已做变异验证：把 `Self.terminateSelf()` 改回 `NSApp.terminate(nil)`，G3 如预期 FAIL G32/G36）。
- D14 默认版本源真实可用（2026-10-22 第六轮）：仓库已建为 public 并发布 Release，`GET https://api.github.com/repos/cpufreestyle/Smoose/releases/latest` 返回 200，真源码 `UpdateCheck.decide` 解出 `available(1.2.0)` + 下载地址，安装包 HTTP 200 可下载；整条「默认源 → 发现新版 → 下载 → 安装 → 重启」在真机跑通。
- **D15 v1.2.1 发版链路逐段验证（2026-10-27 第八轮）**：`releases/latest` 200 → 真源码 `UpdateCheck.decide(current:"1.2.0")` 解出 `available(1.2.1)`、`decide(current:"1.2.1")` 为 `upToDate` → asset 下载 897507 字节、sha256 `2eb0885d…` 与 `release.sh` 产出端一致 → 解压后顶层即 `Smoose.app`、`codesign --verify --deep --strict` 通过、`TeamIdentifier=6U2DQJ6Z2N` 与 `expectedTeamIdentifier` 对齐、bundle id `app.smoose.macos` 匹配。GitHub 源不给 sha256，客户端跳过该校验（不阻断）。
  - ⚠️ **下载要留足超时**：首次 `curl --max-time 60` 只拿到 732KB（截断），重试 `--max-time 90` 才拿到完整 897507 字节。asset 本身没问题，是网络超时。
- **D18 v1.2.2 发版链路逐段验证（2026-10-31）**：把第六轮优化（ETag / 断点续传 / 事件时间戳 / rem 锁竞争收尾 / `profile(for:)` 帧循环缓存 / Release notes 带 sha256）与 D16 upToDate 反馈一起发给用户。`Resources/Info.plist` 版本抬到 `1.2.2`（`CFBundleVersion` 3→4）→ `./scripts/release.sh --github --repo cpufreestyle/Smoose` 重新签名打包（**必须重跑 release.sh 重建签名，不能用 plutil 改已签名包的版本号，`_CodeSignature` 会不符被拒**）→ Release `v1.2.2` 已发、asset 已上传。逐段复核：`releases/latest` 返回 `tag_name=v1.2.2` + asset `Smoose-1.2.2.zip`（900598 字节）→ 真源码 `UpdateCheck.decide(current:"1.2.1")` 解出 `available(1.2.2)` 且 url 指向该 asset、`decide(current:"1.2.2")` 与 `decide(current:"1.3.0")` 均为 `upToDate`（osStr=27.2.0）→ 下载 asset sha256 `81565ba6…` 与 `release.sh` 产出端逐字节一致 → 解压后顶层即 `Smoose.app`、`codesign --verify --deep --strict` 通过、`TeamIdentifier=6U2DQJ6Z2N` 与 `expectedTeamIdentifier` 对齐、bundle id `app.smoose.macos` 匹配 → 部署到 `/Applications` 后运行版本 1.2.2、二进制 sha256 `e3b0126a…`、辅助功能授权 `auth_value=2` 保留、启动无崩溃。Release notes 由 release.sh 自动带上 `安装包 sha256`，手动下载可自行核对。
- **D19 窗口自适应布局契约（2026-10-31，1.3.0）**：设置窗口必须可拖拽调整大小（1.2.3 修：根视图固定 frame → `minWidth/minHeight`），
  且**放大后内容必须跟随拉伸**。两个断层都会让用户觉得「界面坏了」：
  ① `SettingsWindow` 根视图 `.frame(width:560,height:520)` —— 固定尺寸变成 `NSHostingView` 的锁死约束，窗口边缘拖不动；
  ② tab 内容里散布的 `.frame(width:380)` 等固定宽度 —— 窗口能拖大但内容钉在 380px，右侧大片空白。
  契约：**窗口根用 `minWidth/minHeight` 下限约束；内容块用 `maxWidth:` 上限弹性宽度（关于页 420、版本源输入框 340、菜单栏面板 minWidth 330），
-  不得再用固定 `width:` 钉死可拉伸区域**。反 drift 由 code review 把关（文本守卫对 SwiftUI 修饰符误报率高，未入 harness）。
- **D20 自动更新端到端闭环（2026-10-31，补齐 §7 长期未决项）**：此前只做过逐段验证，
  「下载 → 替换 /Applications/Smoose.app → relaunch」这条最危险的路径从未真跑。本次实测：
  `/Applications/Smoose.app` 先降到 1.2.1 隔离副本（`Smoose-1.2.1-predeploy.app`，签名有效、Team ID 一致），
  再以无界面驱动直接调用真实 `Updater.check(interactive:)` + `downloadAndInstall()` 走默认 GitHub 版本源：
  `updateFound(1.3.0)` → `downloading 0→100%` → `installing` → `readyToRelaunch(1.3.0)`。
  落盘复核：`CFBundleShortVersionString=1.3.0`、`codesign --verify --deep --strict` 通过、
  `TeamIdentifier=6U2DQJ6Z2N`、Mach-O sha256 `d1056d36…43d5` 与 v1.3.0 Release notes 声明一致。
  **契约**：`replaceApp` 注入 `target` 参数以便离线断言；失败时必须把旧版搬回原位（不留「App 被删了却装不上」）。
  **断言**：H26 正常替换换成新版、H27 新包签名无效必须回滚成旧版、H28 新包缺失也必须回滚。
  H26 的新包必须用**真证书签名**的包（用 `/Applications/Smoose.app` 充当），否则会先被 `verifySignature`
  拒掉而测不到替换路径 —— 这是本轮踩到的第一个假绿诱因。
  H29–H30 断言 `signingAuthority` 对官方包有效提取证书 subject.CN、对 ad-hoc 包返回 nil，
  并在身份发生变化时触发界面重新授权提示（P2 已修）。
- D13 端到端闭环（2026-10-22 第五轮，真机实测）：本地 HTTP 版本源 + 真实签名的 1.2.0 安装包，跑通「检查 → 增量进度下载（0→100%，13 帧）→ 解压 → bundle id 校验 → 替换 /Applications/Smoose.app → relaunch → 新进程以 1.2.0 运行」。版本比较回归：当前 1.2.0/1.2.1/1.3.0 对 feed 1.2.0 均 `upToDate`，1.1.0 → `available`。
- D10 版本源 HTTP 错误话术（2026-10-22 新增）：默认版本源指向一个还没创建的 GitHub 仓库，404 是必然结果，只显示「HTTP 404」用户完全不知道该干什么。断言默认 404 文案含「还没有发布记录」并指向「关于」页、自建源 404 不含默认文案、403 / 401 / 500 各自可操作。真实源码由 G2 反 drift 守住。
- F 发布产出端（2026-10-22 补）：A-E 只覆盖消费端（Updater 的版本比较 / 下载 / 安装），产出端此前完全靠人工点一遍。F 跑 `./scripts/release.sh` 后**独立复核**三条 Updater 硬要求 —— zip 顶层必须是 `Smoose.app`、`CFBundleIdentifier` 必须是 `app.smoose.macos`、解出来的 App 签名必须有效。刻意不信 release.sh 自己的自检：自检被删掉或改松时，F 仍然会发现。已做变异验证：把 `Resources/Info.plist` 的 bundle id 改成 `app.smoose.WRONG`，F 如预期 FAIL（`bundle id 是 app.smoose.WRONG 而不是 app.smoose.macos`），改回后恢复 PASS。
- G 真实 `Sources/UpdateModel.swift` 反 drift（2026-10-22 新增）：D stage 用的是 `run_tests.sh` 里逐字抄的逻辑副本，副本会和真源码漂移 —— 上一轮就出现「副本有 `CodingKeys`、真源码没有」，于是 harness 全绿而真机是坏的。G 直接编译真源码，用真实形状 JSON 断言（G1-G10）。已做变异验证：删掉真源码的 `Asset.CodingKeys` → G 如预期 FAIL（G1/G2/G3），而 D 仍绿（证明副本确实在掩盖问题），改回后恢复全绿。
- G2 `Updater.httpMessage` 反 drift（2026-10-22 新增）：`Updater.swift` 依赖 AppKit + `Preferences` + `UpdateManifest`，编不出可执行断言，所以 D10 只能是逻辑副本。G2 用文本守卫确认真源码里真的存在 `httpMessage` 且按错误码分支，防止副本更新了、真源码没更新。
- **假绿守卫（2026-10-22 必修）**：harness 的 D stage 早前用 `[ ! -s <(grep '^FAIL' out) ]` 判断断言结果，而进程替换出来的是 FIFO，zsh 的 `-s` 在写端 flush 之前就完成判断，永远返回「空」——于是断言全 FAIL 也照样 PASS。已改成把 grep 结果收进变量再判断，并让 D 二进制自己 `exit(1)`。同时 `require()` 的默认 label 用 file/line 魔法标识符，而默认参数在声明处求值，永远解析成 `require` 函数自己那一行，报错时看不出是哪条挂了；已给全部断言补上可读 label。

### 刻意不做 Sparkle 的理由

项目是 `swiftc` 单命令编译 + Apple Development 证书签名（非 notarized），没有 appcast feed、没有 EdDSA 发布密钥，也没有 git remote / GitHub 仓库。引入 Sparkle 只会得到一个「永远验证不过」的更新器，还要背一个第三方依赖。自建方案零依赖、100 行可审计逻辑，且版本源格式可以随时换。

### 实现

- `Sources/UpdateModel.swift`：`SemVer`（Comparable）、`UpdateManifest`（双形状 Decodable）、`UpdateCheck.decide(current:osVersion:data:)` 纯函数。
- `Sources/Updater.swift`：`Updater.shared`（`@Published phase`），`checkIfNeeded()` / `check(interactive:)` / `downloadAndInstall()` / `relaunch()`。
- `Model.swift`：`StoredState` / `Preferences` 新增 `autoCheckUpdates`（默认 true，`decodeIfPresent ?? true` 兼容旧配置）。
- `Views.swift`：`AboutTab` 版本号改为读 `Updater.currentVersion`（此前硬编码 `v1.0.0`，升级后「关于」页显示的是假版本）；新增「跳过此版本」按钮；`UpdateStatusView` 补 `skipped` case；`MenuBarPanel` 顶部加新版本横幅（静默检查的出口）。
- `App.swift`：`AppDelegate.startUpdateChecker()` 挂 24h Timer + 启动 5 秒延迟首查；`applicationWillTerminate` 里 invalidate。
- `Sources/Updater.swift`：`static func httpMessage(code:url:)` 把 HTTP 错误码翻成可操作中文话术，按「是否默认源」分流；`private static func terminateSelf()` 安全退出自己（`NSApp` 可选链 + `exit(0)` 兜底）。

## 22. 加速键配置与每应用建议档修复（2026-11-01）

用户实测反馈两条「配置了却静默失效」，根因都不在引擎而在配置层的整体替换语义：

- **D21 套预设清掉加速键**：`Views.swift` 的预设按钮写 `prefs.global = ScrollProfile.presets[name]`，
  把整个 profile 换掉。用户在「按住加速」里配好的 ⌘ + 4× 随 `boostModifiers` 一起被清回 0，
  加速功能静默失效，界面没有任何提示——用户以为是自己没按对键。
  修法：`ScrollProfile.preset(named:preservingBoostFrom:)` 只复制 boostModifiers / boostFactor，
  其余走预设值。`ScrollBoost.scale()` 的判定逻辑本身没错（S1-S8 已覆盖），错的是配置被清空。
- **D22 新建每应用规则一律「沿用全局」**：用户 2026-10-31 反馈「微信里面滚轮速度过快」，
  而 Spec 早就有「聊天软件」预设（speed 0.8），只是新建规则时从不自动套用。
  修法：`ScrollProfile.chatBundleIDs` 白名单 + `suggested(forBundleID:)`，
  命中（微信 / QQ / Slack / Discord / Teams）直接套「聊天软件」预设，未命中返回 nil 回落全局。
- **D23 滑条上限与引擎上限不同源**：`ScrollBoost.maxScale = 10.0` 而 UI 滑条写死 `1.2...6`。
  两个后果：拖到底也只到 6×；手改 JSON 到 8× 时界面显示 6.0 实际跑 8.0（读写不一致）。
  修法：滑条上限改为 `ScrollBoost.maxScale`，两边同源。

**断言**：S18-S24 编译真 `Sources/Model.swift`（给 `Preferences` 依赖的 `ScrollEngine` /
`PointerController` 两个单例补空实现 stub，不碰持久化），S25-S27 文本守卫 Views ↔ maxScale。
已做变异验证：把 `preset(named:)` 的 boost 保留两行删掉、白名单去掉微信、
滑条改回 `1.2...6`，分别如预期报 FAIL（S18a/S18b/S19b/S21、S25a/S25b），恢复后全绿。

## 23. 轮询改事件驱动（2026-11-01）

两处定时器原本是「每 N 秒全量重跑一遍」，但设备列表在会话内几乎不变，
绝大多数调用都是白跑一次 IOKit 枚举 + 主线程 apply。G502 X 常插在机器上时尤其明显。

- **D24 罗技 HID++ 插拔检测**：`LogitechHIDPP` 原来是 5 秒 `scan()` 全量轮询，
  持续 IOKit 开销之外还有个体验问题——插上鼠标最多要等 5 秒界面才反映，看着像「没检测到」。
  改为 `IOHIDManagerRegisterDeviceMatchingCallback` / `RegisterDeviceRemovalCallback` 事件驱动，
  用 `Unmanaged.passRetained(self).toOpaque()` 把 self 传进回调。
  不挂 run loop：回调本就跑在自己的队列上，`scan()` 内部已 `DispatchQueue.main.async`。
- **D25 指针配置生效延迟**：`PointerController` 原来是 6 秒 `refresh(force: false)`。
  这个轮询唯一真正有用的场景是「用户刚改完配置」，却要等最多 6 秒才套用。
  改为：`Preferences.persist()` 里比对指针配置签名（`pointerAccelManaged|accelerationValue|includeBuiltIn`），
  真的变了才发 `.smoosePointerConfigChanged`，PointerController 收到立刻 refresh。
  签名判空是必须的：不判空的话每次 persist（哪怕改的是滚动参数）都重发通知，等于又变回轮询。
  **2026-11-06 契约反转（D30）**：当时把兜底拉长到 60 秒，是因为每轮都全量枚举 IOKit；
  但那让「系统把 HID 加速度重置回默认」完全无法自愈（详见 HANDOFF §4.5）。现在枚举交给
  `IOHIDManager` 插拔回调，轮询只调 `apply(force:false)` 读属性，因此周期收紧到 **8 秒**。
- **D26 加速键与透传键配同一个键时无提示**：引擎里 bypass 先判、boost 后判，
  同键时透传赢，加速永远不触发——这是确定行为不是 bug，但界面两处各配各的，
  用户配完不知道自己白配了。新增 `ScrollBoost.conflicts(bypass:boost:)` 纯函数，
  「按住加速」段里检测到重叠时把说明文字换成橙色警告 Label。空掩码不算冲突（两边都没配是正常状态）。

**断言**：S28 编译真 `Sources/ScrollAxis.swift` 验冲突判定（含「都没配」「只配一边」「不同键」都不提示）；
S29 文本守卫 Views 真的接了 `ScrollBoost.conflicts`；
S30 文本守卫罗技侧无 `scheduledTimer(5.0)` / 无 `pollTimer` / 两个回调都注册 / `passRetained` 与
`takeUnretainedValue` 配平；S31 文本守卫通知真的发（不是只定义）、签名判空在、
**轮询周期 ≤ 10 秒**（S31g，原为 ≥30 秒，2026-11-06 反转）、轮询里是 `apply(force:false)`
而不是全量枚举（S31h）、两个 IOHIDManager 回调都注册（S31i/j）、读数进签名（S31k）。
变异验证：`conflicts` 恒返 false → S28e/S28f 红；删 removal 回调 → S30b 红；
删 persist 里的发通知块 → S31b/S31e 红；兜底改回 6.0 → S31g 红（旧语义）。

**I 段（2026-11-06，14 项，编译真 `PointerController.swift`）**：核心是 I2 —— 设备当前读数
从 `0` 变成 `163840`、而配置与 registryID 都不变时，签名**必须改变**。I1/I10/I12/I13 反向保证
签名幂等、设备顺序无关、亚 1 计数抖动不误判、期望签名与全符合读数相等（否则每 8 秒白写）。
变异验证：把读数从 `PointerAccelSignature.make` 里移除（等价旧实现）→ **I2/I3/I4/I11b/I14 五条报红**。
真机端到端：人为把接口改回 2.5 后 6 秒自动纠回 0；退出 App 的负例 12 秒保持 2.5，
排除「系统自己改回 0」这个替代解释。I 段验的是决策输入（签名），不是端到端 IOKit 写入。

## 24. 更新流程的菜单栏出口（2026-11-01，真机端到端验证）

用户从菜单栏点「下载并安装」，装完却没有任何反馈：`readyToRelaunch` 只在「关于」页有
「立即重启」按钮，菜单栏面板完全不显示下载 / 安装 / 待重启三个状态。更糟的是
`dismiss()` 会把 `readyToRelaunch` 打回 `.idle`——新版本已经替换到 `/Applications`，
收起横幅等于把唯一的重启入口弄丢，用户只能手动重启 App（甚至不知道有新版在等他）。

- **D27 菜单栏补齐更新全流程**：`MenuBarPanel` 新增 `downloading`（进度条 + 百分比）、
  `installing`（"正在安装，请勿退出 Smoose…"）、`readyToRelaunch`（"已就绪，重启后生效" +
  签名证书变更警告 + 「立即重启」/「去设置页」）三个分支。与「关于」页出口并存，不互相替代。
- **D28 `dismiss()` 不得收起已安装的更新**：`readyToRelaunch` 时 dismiss 是 no-op。
  这个状态要么重启、要么一直挂在菜单栏当提醒；因此菜单栏那个分支**不提供**「稍后再说」按钮
  （提供了也关不掉，反而误导）。
- **D29 `dismiss()` 的 busy 守卫保留**：下载 / 安装中仍要挡住误触。

**断言**：S32 编译真 `Sources/Updater.swift`，剥注释后在 `dismiss()` 函数体内比较
（全文搜 `phase = .idle` 会先命中 `cancel()` 那一处，第一版断言就这么误报过）；
S33 文本守卫 MenuBarPanel 覆盖三个状态且**剥注释后**不含「稍后再说」
（解释「为什么不提供」的注释里本身就含这四个字，不剥永远红）；
S34 文本守卫「关于」页原有出口没被挤掉。
变异验证：删守卫 → S32a/c 红；守卫挪到 `phase = .idle` 之后 → S32c 红；
把「稍后再说」按钮加回去 → S33h 红。

**真机端到端（2026-11-01，不是离线断言）**：把 `/Applications/Smoose.app` 降到 1.4.0，
用编译进去的真实 `Updater` 驱动完整链路，phase 序列实测：
`checking → updateFound(1.4.1) → downloading(0%…98%) → installing → readyToRelaunch(1.4.1)`；
同一进程内 `dismiss()` 前后 phase 均为 `readyToRelaunch(1.4.1)`（no-op 实测成立）。
链路跑完后 `/Applications/Smoose.app` 已被自动更新自己替换成 1.4.1（`CFBundleVersion` 8、
`codesign --verify --deep --strict` 通过、`TeamIdentifier=6U2DQJ6Z2N`、Mach-O sha256
`3458df6d…bd7a01f` 与发版产物一致），辅助功能授权 `auth_value=2` 保留。

## 25. 鼠标游戏性能检测（2026-11-02）

「游戏」tab：不新开 tap、不加轮询，全部采集挂在已有的两个回调上（ScrollEngine 的 CGEvent tap
拦 mouseMoved / otherMouseDown/Up，CVDisplayLink 本来就在跑），所以对 Smoose 自身零额外系统开销。
指标分四组：设备参数（IORegistry 实读）、实时指标（2 秒滚动窗口）、就绪度评级、建议。
评级与建议是纯函数 `GameGrade`，UI 与 harness 共用同一份阈值，不会出现「界面显示良好、
harness 按另一套数字判」的漂移。

**测不到的不做**：实际传感器 DPI 存在鼠标内部配置文件里，IORegistry / `hidutil` 读不到；
本页只显示能实读的回报率（ReportInterval）与 `HIDPointerResolution` 常量，不拿假 DPI 糊弄。

> ⚠️ **2026-11-06 修正**：原文写「HID++ 2.0 的 DPI 回读实测全是 0，所以 macOS 读不到」，
> 该结论**已被推翻**。当时用的是错误报文（把 `0x22` 当 feature index、function 写成 `0x03`）。
> 改为先 `getFeature(0x2201)` 拿 index、再读 `0x18`/`0x28` 后，本机实读到
> 100–25600 DPI / 步长 50 / 当前 5400 / 默认 1600。传感器 DPI 现在显示在「指针」页
> 的罗技专属区（§29）；本页说明同步改为「不在 IORegistry 里，改由 HID++ 实读」。

### 25.1 启动即崩：`1..<0` 运行时陷阱

1.4.2 首次带这个功能上线，`open -a` 后进程立即退出、无任何输出，用户看到的就是
「点桌面图标完全没反应」。崩溃报告 `EXC_BREAKPOINT / SIGTRAP`，backtrace 指向
`GamePerfProbe.recompute()`：

```swift
for i in 1..<ptrTs.count          // ← ptrTs.count == 0 时构成 1..<0
```

Swift 的 `..<` 带前置断言 `lowerBound <= upperBound`，count 为 0 时直接陷阱。
**触发条件就是默认状态**：启动后第一次 1 Hz tick 时用户还没动鼠标，指针环是空的。
`latencyRing` / `frameRing` 那两处同样的循环同理（reset 后也会中）。

修法：抽成 `GamePerfProbe.intervals(of:)`，对空数组 / 单元素数组短路，返回值已升序
（`PerfStats.percentile` 要求输入有序）。**凡是「相邻元素差」的循环，空数组必须单独短路**，
不能指望 `1..<count` 自己兜住。

### 25.2 `CGEvent.timestamp` 时基不统一（交接文档那条是错的）

修完崩溃后预览，发现三个指标同时不对：指针延迟恒显示 0、事件率被算成 19 Hz
（实际 744 Hz）、2 秒窗口过滤整体失效（多久以前的事件都算「在窗口内」）。
用临时诊断把环里的原始值打出来才定位：

```
now = 10502111232800          ← mach_absolute_time()，tick
ptrOldest = 437583588201750   ← CGEvent.timestamp
比值 = 41.6662 ≈ timebase 125/3
```

**`CGEvent.timestamp` 的时基不统一，HID 事件和注入事件不是一套**：

| 来源 | 时基 | 实测 |
|---|---|---|
| 真实鼠标等 HID 设备事件 | mach tick | 回调内与 `mach_absolute_time()` 比值 1.0000，差 0.13~5.09 ms |
| 经 `CGEvent.post(tap: .cghidEventTap)` 注入的事件 | **开机以来纳秒数** | 同刻 tick ≈ 1.05e13、纳秒 ≈ 4.38e14；按 `uptime` 5 天 1.6 小时反查完全吻合 |

不归一化的后果：纳秒值永远大于 `now` → `MachClock.diff` 恒返回 0 → 窗口过滤全部放行、
事件率被算小约 41.67 倍、指针延迟恒为 0。**三个症状是同一个根因**，
单独修任何一个都只是把假数据换个样子。

修法：`MachClock.normalize(_:now:)`，进来的一切时间戳都过它。判据用 `ts > now &* 8`
（纳秒比 tick 大一个数量级以上；timebase 最小 1/1 时两者同值，判据不可能误触）。

> 旧交接文档写的「`CGEvent.timestamp` 与 `mach_absolute_time()` 同时基，可直接相减算延迟」
> **只对 HID 事件成立**。那条是用真实鼠标量出来的，换成注入事件就错。别据此跳过归一化。

### 25.3 只认 IORegistry 的 ReportInterval

`IOHIDServiceClientCopyProperty` 对 `ReportInterval` / `HIDReportInterval` /
`HIDPointerResolution` 全部返回 nil，必须按 registryID 走
`IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(rid))`
（和 `PointerController.currentResolution` 同一条路）。
实测：G502 X 接收器 1000 µs = 1000 Hz，内置触控板 8000 µs = 125 Hz。
`HIDPointerResolution` 两个设备都是 26214400（400 DPI 常量），不是真实传感器 DPI。

### 25.4 断言与变异验证

H31–H41 编译真 `Sources/GamePerf.swift` + `Sources/Model.swift` 断言：
分位数（空/单元素/端点/插值/越界夹紧）、事件环（容量下限/计数/环绕顺序/未环绕顺序/reset）、
回报率换算（1000 µs→1000 Hz、8000 µs→125 Hz、0→「读不到」）、评级阈值五项边界、
定级 0/1/2/3+ 项失败、建议全部分支、就绪度 rawValue+symbol 非空、
`intervals(of:)` 空数组短路、**空数据 `recompute()` 必须跑完**、时基归一化、
`SettingsTab.fromURL`。S35 文本守卫游戏页 tag / URL 直达 / 采样中 / 重置。

变异验证 12 条，全部报红：删空数组守卫 → H 段二进制 SIGTRAP(rc=133)；
percentile 空数组返回 -1 → H31a；`start = next` → H32l2；Hz 换算错 → H33a/b/c；
阈值 500→100 → H34c；定级 1 项失败→竞技级 → H35d；采样建议返回空 → H36a/H39d；
symbol 置空 → H37b；`fromURL` 返回 nil → H40b/d/e；tag 4→5 → S35c；
去掉 URL 接线 → S35e；`normalize` 改恒等 → H41d/e/g/i。

两条变异**没有**报红，都是变异本身写错了（语义等价），但其中一条暴露了真实盲区：
`(next - n + capacity) % capacity` 改成 `next` 在全环绕用例下结果相同，
因为那时 `next == n`。补了 H32l「未环绕（total < capacity）快照必须按写入顺序」后才抓住。
**变异没报红时，先怀疑变异是等价的，别直接断言「断言有牙」。**

### 25.5 harness 假绿：编译产物崩溃也算通过

变异验证时发现：删掉空数组守卫后 harness 依然全绿。原因是 H/D 段只
`grep '^FAIL'`，而 Swift 运行时陷阱打的是 `Fatal error: ...`（不以 FAIL 开头），
二进制中途死掉时 `HFAILS` 为空 → 照常 `ok`。已修：两趟 H 和 D 都必须
凡是「跑编译产物 + 解析输出」的断言都要防这一手，不能只 grep 失败行。

## 26. 参照 Mos / LinearMouse 优化：合成事件相位 + 点击刹车（2026-11-03）

本轮对照两份开源实现找差距：`caldis/Mos`（Swift 重写后的 `Mos/ScrollCore/`：
`ScrollCore` / `ScrollPoster` / `ScrollPhase` / `ScrollFilter` / `ScrollEvent`）与
`linearmouse/linearmouse`（`EventTransformer/SmoothedScrollingEngine`，速度式模型）。
Smoose 的位置式指数插值（`ScrollAxis`）+ 亚像素累积本身不输它们，真正拉开差距的是
**合成事件长什么样**和**手势怎么收尾**。

### 26.1 根因：消费端在二次加工我们的曲线

Smoose 早期 `post()` 写出的事件是 `isContinuous=0`、`scrollPhase=0`、`momentumPhase=0` 的
像素增量。在 Chrome / Safari / 原生 `NSScrollView` 看来这就是「物理鼠标滚轮 + 像素增量」，
于是它们套用自己的滚轮逻辑（行量化、自己的动量与手势状态机），Smoose 调好的曲线被第二遍加工 ——
这就是用户觉得「同样的曲线，Mos 里更跟手」的根因。

Mos 的做法（`ScrollPoster.post`）：合成事件一律 `isContinuous=1`，并按当前手势写
`scrollWheelEventScrollPhase` / `scrollWheelEventMomentumPhase`，消费端就走
「触控板像素滚动」路径，只认我们给出的像素量。LinearMouse 也走同一条路。

### 26.2 相位值表（移植 Mos `PhaseValueMapping`）

| 手势段 | scroll（field 99） | momentum（field 123） | 发出时机 |
| --- | --- | --- | --- |
| trackingBegan | 1 | 0 | 手势首帧增量 |
| trackingChanged | 2 | 0 | 手指段持续增量 |
| trackingEnded | 4 | 0 | 手指段到位后的零增量收尾 |
| momentumBegan | 0 | 1 | 输入停下后尾巴首帧 |
| momentumChanged | 0 | 2 | 尾巴持续 |
| momentumEnded | 0 | 3 | 尾巴走完 / 被打断时的零增量收尾 |

`ScrollPhaseFields.write(simulateTrackpad:phase:)` 是唯一写字段的地方，返回
`SyntheticScrollFields(cont, scroll, momentum)`。**关闭开关时三者必须全 0** ——
这是「关掉 = 与老版本逐字节一致」的契约（S36g/S36g2 断言）。

> **真机实测（2026-11-03 字段探针）**：`CGEvent(scrollWheelEvent2Source:units: .pixel, …)`
> 造出来的新事件 **`isContinuous` 默认就是 1**，`scrollPhase` / `momentumPhase` 默认是 0。
> 也就是说 1.4.2 里 `setIntegerValueField(F.cont, value: 0)` 那一行是**有意义**的 ——
> 不写它，合成事件本来就带着 `isContinuous=1`。本轮把这一行换成按开关写 1/0，
> 并实测四个字段（88 / 99 / 123 / 42）与 `pointDeltaAxis1` 在新事件上都能写进去、读得回。

### 26.3 状态机与两个阈值（对齐 Mos）

`ScrollPhaseTracker`（`Sources/ScrollPhases.swift`，纯结构体）：

```
idle ─输入→ tracking ─输入间隔>0.18s→ momentum ─轴到位→ idle
                 ↑___________________________________|
                       尾巴未走完又滚：先补一帧 MomentumEnd
```

- `continuationThreshold = 0.18`（Mos `manualContinuationThreshold`）：输入间隔 ≤ 它算
  「手指还在滚」；超过则本帧起算惯性段。
- `separationThreshold = 0.45`（Mos `manualSeparationThreshold`）：距上次输入 ≥ 它算一次
  新的独立手势，重新发 Began。
- `begun` 只在**真的投递了帧**时置位。亚像素累积的帧没有增量，若提前置位，
  手势的第一帧就会从 Changed 开始，消费端的手势状态机少一次 Began。

### 26.4 帧序：interrupt → body → end

`ScrollEngine.frame()` 每帧向 tracker 要一个 `Plan`，按固定顺序投递：
先 `interrupt`（重新接管惯性时补的零增量 MomentumEnd），再 `body`（本帧增量，带相位），
最后 `end`（轴到位后的零增量收尾）。收尾帧不是可选项：不收尾时部分 App（Chrome）会拖着
自己的 momentum 不放，表现为「明明停了你还能看到页面在飘」。

**时基坑**：tracker 的两个入口必须同时基。`noteInput` 在 tap 回调、`advance` 在
CVDisplayLink 回调，两者都用 `CACurrentMediaTime()`。CVDisplayLink 的 `videoTime`
是另一套时基，混用会让 `continuationThreshold` 永久失效（要么永远 momentum，要么永远 tracking）。

### 26.5 点击刹车

移植 Mos `mouseLeftEventCallBack → ScrollPoster.stop`：左键按下立刻收掉尾巴，
`ScrollAxis.brake()` 把 `target` 拍回 `current`（剩余距离作废，对应 Mos 的 `buffer = current`），
再补一帧零增量 `trackingEnded`。
用 `NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown)` 而不是再开一个
listen-only CGEventTap：全局监听只读不拦，碰不到主 tap 的事件流，也不需要新线程。
代价是点 Smoose 自己窗口时收不到 —— 那种场景没有滚动尾巴要收，无影响。

### 26.6 Launchpad / Dock 透传

移植 Mos `ScrollUtils.getLaunchpadActivity`：10.15–26 上 Launchpad 寄宿在 Dock 进程里，
前台 bundle id 就是 `com.apple.dock`。Mos 原注释：平滑后的滚动事件在 Launchpad 里无法被识别，
必须原样放行，否则「打开 Launchpad 用滚轮翻页没反应」。Smoose 原来只在**指针**路径放行
Dock / Finder，滚轮路径没有。本轮在 `handleWheel` 补上 `activeAppID == "com.apple.dock"` 透传。

### 26.7 开关契约

`ScrollProfile.simulateTrackpad`（默认 **true**，per-app 可覆盖，旧配置缺键兜底 true）：
- 界面：「滚动」页新增「输出方式」段；每应用规则的「细节参数」里同样有。
- 套用预设时保留该开关（和 boost 同一个理由：它是输出方式、不是曲线参数）。
- 关掉后 `post()` 写 `cont=0 / phase=0 / momentum=0`，与 1.4.2 逐字节一致。
- `apply()` 会 `phaseTracker.reset()`：中途切换开关不会从半截手势状态开始。

### 26.8 断言与变异验证

S36–S38 编译真 `Sources/ScrollPhases.swift` + `Sources/ScrollAxis.swift`：
相位常量六项、字段写入（关闭/无相位/开启/惯性收尾）、状态机（首帧 Began / Changed /
转动量 / 收尾 / 亚像素不吃 Began / 打断补 MomentumEnd / 隔太久重新 Began / 手指段收尾 /
reset）、刹车（空轴无害 / 丢弃剩余距离 / 停在本帧位置 / 之后不再投递）。
S39 十三条文本守卫（先剥注释）：`post()` 写三个字段、帧循环推进 tracker、输入通知 tracker、
`brake()` 接两轴、Dock 透传、App 装左键监听、全局与每应用开关接线、旧配置兜底。

变异验证 8 条全部报红：`continuationThreshold 0.18→9.99`（S37g/h/i/o）、
`trackingEnded scroll 4→0`（S36c）、brake 去掉 `target=current`（S38d/e/f）、
`write` 忽略开关（S36g/g2）、去掉 `pendingInterrupt`（S37o）、`begun` 不依赖 posting
（S37j/m/n）、收尾帧相位用错（S37i）、`settled` 恒 false（S37i/k/t）。

### 26.9 三条没做的（记下来免得下轮重复调研）

- **LinearMouse 的速率投影**（`WheelInputVelocityEstimator`，快甩时每格滚轮走更远）：
  会改变距离语义，与「微信等 App 已经调低倍率」的现有策略冲突，本轮不做。
- **LinearMouse 的速度式模型 + 惯性**（velocity / momentumDecay / reengagementBlend）：
  Smoose 的位置式插值已有等价尾巴，换模型等于把 1.4.0 以来调的所有曲线参数全部作废，不做。
- **Mos 的 `CGEventPostToPid` 直投目标进程**：Mos 用它消除崩溃与「动量不跟随光标」，
  但 Smoose 的 `.cghidEventTap` 投递 + 回声守卫已经稳定跑了 20 多轮，不赌。

## 27. 设置窗口放大后内容等比联动（2026-11-06）

**现象**：用户反馈「页面放大以后，它的内容没放大」——设置窗口拉大后，内容仍按原始点数居中，四周留白。

**契约**

- `SettingsLayout.baseWidth = 560`、`baseHeight = 620`、`maxScale = 2.0`。
- `uiScale(w, h) = min(2, max(1, min(w/560, h/620)))`：取宽高两个方向**较小**的比例，保证放大后不裁切；小于基准钳到 1；0 / 负尺寸返回 1。
- `logicalSize(w, h) = (w/s, h/s)`：先按逻辑尺寸布局、再 `scaleEffect(s)`，视觉尺寸恰好等于窗口尺寸，既铺满又不溢出。
- `debugWindowSize(from:)`：解析 `smoose://settings?w=…&h=…`，只接受 300…4000 的整数/小数点数；缺参、非数字、越界一律返回 nil。
- `ScaledTabContent` 只包**每个标签页的内容**，`TabView` 必须是根视图。把整个 TabView 包进 `GeometryReader + scaleEffect` 会让 macOS 的系统标签栏被裁掉（真机验证）。
- 顶部 `tabBarInset = 44` 放在 `scaleEffect` 之后，是固定实际点数、不参与缩放；计算 s 前先从可用高度扣掉它。
- `baseHeight` 必须是 620 而不是窗口最初的 520：按 520 排版「关于」页会把说明压成单行并裁掉页脚（完整内容约 617pt）。
- `NSWindow` 初始 contentRect 与 `minSize` 都取自 `SettingsLayout`，不得再写死数字。

**断言**

- `J`（23 项，编译真 `Views.swift`）：基准不放大、2× 放大、大窗口约 1.62×、只变一个方向取 min、2× 封顶、小于基准钳 1、0/负防御、`logicalSize × s == 窗口尺寸`（7 组尺寸）、逻辑宽度不窄于基准、逻辑高度回到基准、诊断入口 7 项。
- `J_W`（文本接线守卫，先剥注释）：六个页全部出现 `ScaledTabContent {`、`.tag(0)…tag(5)` 齐全、`TabView(selection: $nav.selectedTab)` 仍是根视图。
- `J_MUT`（变异验证）：把 `uiScale` 的 return 换成 `return 1 // MUTANT`，J2/J3/J4/J14/J15 必须逐条报红；变异注入本身失败也要报红，不能静默跳过。
- `S35c` 守卫同步改为校验「缩放容器 + 游戏页标签 + tag(4)」绑在同一行，不是放宽成只查关键词。

**真机验证**：1080×900 窗口截图确认标签栏六个标签完整、图标不压标签文字、顶部说明恢复两行、页脚「开源致敬」可见、内容明显放大且文字清晰、无裁切。harness `PASS=30 FAIL=0`。

**取舍 / 未做**

- 只拉宽不拉高时 s=1，内容横向铺开但字号不变：按宽度放大必然裁掉纵向内容，宁可留白。
- 「关于」页 420pt 内容块仍居中固定宽，放大后左右仍有留白（比例从 ~61% 降到 ~25%）；未改成流式全宽，避免长说明一行到底、反而更难读。
- 未做用户可选的缩放档位（100% / 125% / 150%）：自动跟随窗口已覆盖反馈场景，需要时再加。

## 28. 指针线性模式契约（2026-11-06，二次纠正根因）

**背景**：用户第三次反馈「静止后起步发黏没修好」。静置 70 秒每 2 秒采样，两个鼠标接口的
`HIDMouseAcceleration` 恒为 **0**；把全部 HID 服务也写成 0 后用户**仍然发黏**。
因此 §4.5 记录的「系统把值重置回 163840、8 秒轮询补回」不是根因（作为防御兜底保留）。
真因是 **0 只代表「最小加速度」，不是关闭加速**：系统仍走低速增益 <1 的加速曲线，
用户说的「慢慢恢复正常」是同一次移动内速度上升，不是等待轮询。

**核对依据**：LinearMouse `PointerDevice.pointerAcceleration` 注释
`-1 means acceleration and sensitivity are disabled`；`setPointerAcceleration(-1)` 写
`IOFixed(-65536)`；Sonoma+ 另有 `HIDUseLinearScalingMouseAcceleration`，
`Device.supportsLinearPointerScaling` 在设备读不到该属性时回退到只写 -1。

**契约**

- `PointerAccelPolicy.plan(0)` → `(ioFixed: -65536, linear: 1)`；`plan(2.5)` → `(163840, 0)`；
  `isLinear(value <= 0.0001)`。
- `apply()` 必须**双写** `HIDUseLinearScalingMouseAcceleration` 与 `accelKey`，写后读回两者；
  `PointerAccelSnapshot.linear` 参与 `PointerAccelSignature.make`（设备重枚举丢标志要能发现）。
- 设备不支持线性键（写入前后均为 nil）→ `linearOutcome` 判定为回退，`ok=true`、
  `settled=nil`；**不得**报红，也不得把失败态固化成短路。支持但写入失败 → `ok=false` 并存实际回读值重试。
- 「恢复系统默认」的基线来自 `IOHIDSystem.HIDParameters["HIDMouseAcceleration"]`
  （`IORegistryEntryFromPath("IOService:/IOResources/IOHIDSystem")`，本机 163840 = UI 2.5），
  禁止用「App 启动时的设备读数」（那可能已是自己写过的 0 / -1）。`restoreDefaults()` 同时还原线性标志。

**断言**

- K 段 20 项：取值语义、签名含线性读数且顺序无关、回退/重试分支。
- `K_W` 9 条接线守卫：`plan` 调用、双写、读回、`outcome.ok`、签名、restore、`systemDefaultAcceleration` 路径。
- `K_MUT`：plan 换回「恒写 0」→ K1/K2/K6 报红；`K_MUT2`：把硬件不支持误判为失败 → K16/K19 报红；
  两趟都要求「变异注入失败本身报红」的前置自检。

**真机验证**：两个 USB Receiver 回读 `-65536`、线性键 `(null)`（回退路径）；状态区灰色无
「写入未生效」；静置 32 秒参数保持；`codesign --verify --deep --strict` 通过；
全 harness `PASS=34 FAIL=0`。

**未覆盖**：手感是否真的不再发黏是主观指标，只能人工验收；`HIDPointerResolution` 仍不可写，
线性后若整体速度不合适用「自定义移动速度倍率」补偿。

---

## 29. HID++ 0x2201 真实 DPI 能力（2026-11-06）

用户指出鼠标 DPI 上限 25600，而罗技区 Picker 只有 400…3200。修复范围远大于「把数组加长」：
旧链路的档位、当前值、「支持 HID++ 2.0」状态、「已应用硬件 DPI」成功提示**全是假的**。

**协议契约**（对齐 libratbag `hidpp20.c` 的 `CMD_ADJUSTABLE_DPI_*`）：

| 项 | 值 |
| --- | --- |
| report / deviceIndex | `0x11` 长报文 / `0x01` 配对鼠标 |
| featureIndex | **必须由 root feature `getFeature(0x2201)` 查询**，本机 `pid=0xc547` = 7；`0xc548` = 0 表示不支持 |
| address | `(function << 4) \| swId(0x8)` → `0x08` count / `0x18` DPI list / `0x28` 当前 DPI / `0x38` 写入 |
| DPI 编码 | 16-bit big-endian 原始值，不缩放 |
| DPI list | `p[0]`=sensor，之后每 2 字节一项；`0x0000` 结束；`>0xE000` 的项是步长（`value-0xE000`） |
| 写入回显 | `p[1..2]` 回显 DPI；`0` 表示协议 v0 不回显，仍需读回校验 |

本机真机回报：`00 00 64 e0 32 64 00` → 档位 **[100, 25600]**、步长 **50**；
`00 15 18 06 40` → 当前 **5400**、默认 **1600**。

**契约（不可回退）**：

1. 档位只能来自设备回报；解析失败 / 未探测到时**不显示**任何档位，**不**用硬编码列表兜底。
2. `setDPI` 必须：(a) 已通过真实探测拿到 featureIndex；(b) 检查 `IOHIDDeviceSetReport` rc；
   (c) 校验设备回显；(d) 发 `0x28` 读回且 `readBack == target`。四项全过才报成功，
   否则显示具体拒因且不更新本地 `currentDPI`。
3. 写入必须是**显式动作**（「应用」按钮）；禁止用选中项变化监听自动下发，
   否则打开页面就会因同步当前值触发一次 SET。
4. 探测/写入放后台串行队列，不阻塞主线程；响应慢要重试，过期结果用 generation 作废。

**测试**：harness **L 段 30 项**（真机字节解析 / 报文 / 写入判定五类拒因 / 解析防御）、
**L_W 13 条接线守卫**、**L_MUT / L_MUT2** 两趟变异验证（失败报绿、写死 0x22 必须报红）。
全 harness `PASS=38 FAIL=0`。

**真机**：App 内显示「HID++ 0x2201 已探测: 100–25600 DPI (步进 50)，当前 5400 DPI」，
Picker 5,400 DPI；独立幂等写入 5400→5400 回报回显 5400、读回 5400 → VERIFIED（未改动设置）。
`codesign --verify --deep --strict` 通过，Mach-O `63d18d35…`。

**未覆盖**：只验证了幂等写入，未实测「改成另一个 DPI 值」（不擅自改动用户硬件设置）；
设备休眠时探测可能超时，UI 提示点「刷新」重试。**未发版**。

---

## 30. 内建触控板加速度隔离契约（2026-11-06）

§29 收尾时真机截图发现「状态」区整段红字，第三行为
`Apple Internal Keyboard / Trackpad … 回读 -0.000 … ⚠️ 写入未生效`。
用户勾选的旧开关把一台**不接受写入**的设备拉进 `eligible`，`allOK=false` 把整段标红。
这是假失败，不是写入失败；开关本身是没有载体的假选项。

**契约（不可回退）**：

1. 设备范围与开关解耦：`PointerAccelPolicy.scope(builtIn:) -> PointerAccelScope`
   恒把 builtIn 判为 `.systemManagedBuiltIn`；`eligible()` 只返回外接鼠标 rid。
   `pointerIncludeBuiltIn` 保留为 `StoredState` 解码兼容字段，不再影响任何行为；
   UI 不得再出现对应 Toggle（旧存档为 true 也必须忽略）。
2. 跳过必须可见：`PointerAccelStatus.skippedLine(name:)` 返回带设备名与原因的状态行，
   不含 `⚠️`、不含「写入未生效」；`apply()` 必须把每台 skipped 设备追加到 `lines`。
   静默跳过是另一种假绿。
3. 跳过不参与成功判定：`allOK` 只吃 `writeResults`（真正执行过写入的设备结果），
   空数组判 false（只有触控板时不能报「已接管」）。`readings` / 签名只由 `eligible`
   生成，触控板读数不得触发轮询重写。
4. `restoreDefaults()` 仍全量还原，负责清理旧版本对触控板的历史写入。

**测试**：harness M 段 16 项 + M_W 9 条接线守卫 + 三趟变异
M_MUT / M_MUT2 / M_MUT3 —— 把触控板重新纳入写入、把 `allOK` 改成恒真、抹掉跳过原因，
都必须被具体断言抓红。全 harness `PASS=43 FAIL=0`。

**真机**：状态区三行灰白（无红字）：两行 USB Receiver 回读 -1.000、系统默认 2.500，
一行 `内建触控板由系统管理（不写入加速度）`。Mach-O `6b0fe9c8…`，验签通过、
TeamIdentifier 不变。**未发版、未提交**。

---

**2026-11-03 清理轮**：`/Applications` 的 7 个隔离备份移至 `~/.smoose-rollbacks/`（点号目录不进 Spotlight，`MANIFEST.txt` 记录版本 / sha256 / 理由），`~/Downloads` 的 2 个重复副本 + `Smoose-1.3.0.zip` 移至 `~/.Trash/smoose-cleanup-2026-11-03/`；全程 `mv` 可还原，harness 复跑 `PASS=26 FAIL=0`。

---

## 31. 硬件 DPI 快捷键切换后的自动同步契约（2026-11-06）

用户按鼠标 DPI 键切档后，界面必须跟上；但**同步 ≠ 接管**，Smoose 只读不写。

**依据**：Solaar `notifications.py` 中 `0x2201` 无 DPI 变更通知（ONBOARD_PROFILES 只给
resolution_index、不带数值），所以必须主动 `GET_SENSOR_DPI`。独立进程实测
`IOHIDDeviceOpen(None)` 预热后 15/15 读到当前 DPI —— 早期「非抢占收不到响应」是
接收器休眠误判；因此同步连接**必须非独占**，不得 `SeizeDevice`。

**契约（不可回退）**：

1. `HIDPPWatchSession` 只读：禁止 `0x38` / `HIDPPWrite` / `setDPI`；任何情况下不回写硬件。
2. 门禁 `windowVisible && dpiPageVisible && !isWriting && probeInfo != nil`，**不含 `appActive`**。
   硬件切档常发生在 Smoose 非前台时，加前台门禁等于关掉同步（真机连拍第 41 帧起复现）。
3. `HIDPPDPISync.outcome` 必须区分 `hardwareChanged` / `noChange` / `readFailed` /
   `outOfRange` / `ignoredWhileWriting`；读失败不得伪装成 noChange，写入期间观测值不得
   被当成硬件切换。
4. 状态文案含「未回写硬件」，不得复用「已应用硬件 DPI」；`warmupRequests >= 2`，
   连续失败退避间隔必须大于正常轮询。
5. 非常规档位（3300）仍要出现在 Picker，但整体受设备 100–25600 能力约束。

**测试**：N 段 23 项 + N_W 26 条守卫（含「同步只读」「无 appActive」）+ 三趟变异
N_MUT / N_MUT2 / N_MUT3。真机：5400 → **14700** 端到端同步，重启后一致，
独立探针复读硬件真值确认未被回写。详见 `HANDOFF.md` §4.11。

---

## 32. 系统设置跳转契约（2026-11-07）

**两个独立故障**：① System Settings 进程长时间运行后不响应 AppleEvent，`open` 报
`-1712` 并弹系统级英文「not responding」（macOS 自身状态，重启进程即恢复）；
② 旧 anchor `Privacy_Accessibility` 在 macOS 27.3 落到 **Device Control and Data Access**，
而 `com.apple.Accessibility-Settings.extension` 是辅助功能功能设置页 —— 都不是授权列表。

**契约（不可回退）**：

1. `AccessibilitySettingsLauncher.urlString` 使用
   `x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?privacy-accessibility`；
   禁止回退 `com.apple.preference.security?Privacy_Accessibility`。
   在不支持精确子页跳转的系统上安全退化为「隐私与安全性」首页，UI 必须给出手动路径
   `系统设置 → 隐私与安全性 → 辅助功能`。
2. 必须用 `NSWorkspace.open(_:configuration:completionHandler:)`；只有 `error == nil`
   才算 `.opened`，空白原因也判 `.failed` 并补明确原因。
3. `failureMessage` 三要素：具体原因 + 「重试」+ 手动路径；视图显示红字与重试按钮。
   禁止回到裸 `NSWorkspace.shared.open(url)`（失败被吞 + 英文系统弹窗）。
4. App 不强杀系统进程；`smoose://onboarding` 强制显示引导页用于复测，不改 TCC 授权。

**测试**：O 段 14 项 + O_W 13 条接线守卫（含前置非空、build.sh 接线、旧实现消失）+
三趟变异 O_MUT / O_MUT2 / O_MUT3。真机点击「去授权」→ 系统设置 `Privacy & Security`、
无报错弹窗、引导页无红字。全 harness `PASS=53 FAIL=0`。详见 `HANDOFF.md` §4.12。
**未发版、未提交**。

---

## 33. 光标放大开关与两步 Display deep link 契约（2026-11-07）

**问题**：「快速移动鼠标时放大光标图标」开关显示开启但功能没生效。真机确认
`CGDisableCursorLocationMagnification` 键是对的（系统设置点开关时全局域只有它变化），
但这个偏好由 WindowServer 在**登录会话启动时**加载；第三方写 plist 不会热更新，
`defaults write` 后系统设置 GUI 不刷新、切页重进也不刷新。
旧 `apply()` 无返回值、写完即报绿 = 假绿。

**契约（不可回退）**：

1. `CursorZoomController.apply() -> CursorZoomApplyResult`。写后必须用
   `CFPreferencesCopyValue` 独立读回；**禁止**用 `UserDefaults(suiteName:)` 的
   进程内缓存自检（写完立刻读必然是新值，还是假绿）。
2. `CursorZoomPolicy.verdict` 分 case：`writeFailed` / `readBackMismatch(expected:actual:)` /
   `suiteUnavailable` / `writtenPendingRelogin`。读不到、不一致、写失败都不得算成功；
   mismatch 必须带具体期望值与实际值。
3. `.writtenPendingRelogin` **只表示偏好写好了**。状态文案必须同时含「已写入」、
   「重新登录」、可操作路径；禁止「已生效 / 立即生效」字样。
4. `CursorZoomApplyResult.ok` 只有 `.writtenPendingRelogin` 为真；失败时 Toggle 回弹。
   视图必须用自定义 `Binding`（set 里写入、成功才更新 `prefs`），不得回到
   `.onChange(of:)` 直接改状态。
5. 页面常驻「当前显示的是系统偏好值」说明，避免蓝色开关被误读成即时生效。
6. `DisplaySettingsLauncher.urlSequence()` 必须是两步
   `[baseURLString, baseURLString + "?display"]`。冷启动单发带 anchor 的 URL
   只到 `Accessibility` 首页（实测 `?Seeing_Display` / `?display` /
   `?Accessibility_Display` / `?pane=display` / `?page=display` 全部如此）；
   两步法 0.4 / 1.0 / 2.0s 三种间隔都稳定到 `Display`。
   第二步失败必须返回带具体原因的 `.failed` 并给重试，不得报 `.opened`。
7. `manualPath` 保持 `系统设置 → 辅助功能 → 显示 → 摇动鼠标指针以定位`。

**测试**：P 段 31 项 + P_W 21 条接线守卫（含前置非空、独立读回、失败回弹、
两步真的接线、旧实现消失）+ 四趟变异 P_MUT / P_MUT2 / P_MUT3 / P_MUT4，
均要求具体 case 报红。全 harness `PASS=59 FAIL=0`。

**真机**：点开关 plist `0 → 1 → 0`（两次读回均通过，最终恢复用户原值）、
状态行显示待重新登录文案、无红字；冷启动点按钮 → 系统设置 `Display`、
`Shake mouse pointer to locate` 可见、无报错弹窗。
**未覆盖**：未真机构造读回失败负例；未实测重新登录后摇动放大效果（macOS 侧行为）。
详见 `HANDOFF.md` §4.13。**该轮当时未发版，已随 v1.4.3 发布（见 §34）**。

---

## 34. v1.4.3 发布与 HID++ 非幂等写入往返契约（2026-11-07）

**目的**：补上 §29 留下的「SET_SENSOR_DPI 只验过幂等写入」缺口，并把第 17–23 轮
累积修复正式发版。契约不可回退：

1. **非幂等写入才算验证过写入链路**。写一个**不同于当前值**的合法档位，
   用独立读回确认值真的变了；只写当前值（幂等）时，即使 SET 报文被设备忽略，
   读回也照样等于目标 —— 那是假绿。
2. **探针必须与 App 写入同构**：`SeizeDevice` 独占打开、长报文
   `[0x11, 0x01, featureIndex, 0x38, sensor, hi, lo, 0…]`、featureIndex 来自
   `getFeature(0x2201)`，不能写死 `0x22`。
3. **必须恢复原值并用第三个独立会话复核**，避免同连接缓存造成「恢复成功」假象；
   任何一步失败都要尽力恢复，恢复不了明确报出原值让用户手动调回。
4. **探针不进 harness**：会改硬件，只能手动运行。

**真机结果**：`featureIndex=7 / sensor=0 / 100–25600 / 步长 50`，原值 5400，
`5400 → 5450 → 5400`；两次 SET 均 `rc=0`、设备回显 5450 / 5400、独立读回一致，
第三个会话最终读回 5400。

**发版**：`CFBundleShortVersionString` 1.4.2 → 1.4.3、`CFBundleVersion` 9 → 10；
harness `PASS=59 FAIL=0`；`/Applications` 部署 1.4.3（验签通过 / TeamIdentifier
`6U2DQJ6Z2N` 不变）；远端 `2ea1eaf..1a19d96 main` 已推送；Release `v1.4.3`
asset `Smoose-1.4.3.zip` 1,096,543 字节、sha256 `c2d6daec…`，
`GET /releases/latest` 指向 v1.4.3 且服务端 `digest` 与本地一致。

**环境坑**：`release.sh` 在受限环境必须带 `SMOOSE_SWIFT_EXTRA=-disable-sandbox`；
代理节点轮换导致 `gh` 的写请求不稳，改用 `curl` REST + 幂等重试，
且重试期间不得重新构建 zip（LC_UUID 会换 sha256）。详见 `HANDOFF.md` §6.1d。

---

## 30. HID 写入失败必须自愈（2026-11-09，「启动粘滞」）

**真机证据**：App 连续运行约一天后，鼠标 `HIDMouseAcceleration` 停在 `0`（§28 记的
「最小加速度 / 起步发黏」值），状态区常驻「⚠️ 写入未生效」；点「重新检测」无效，
重启进程立刻恢复 `-65536`。`hidutil --matching` 与设置页读数一致，不是误报。

**两条根因，别只修一条**

1. **失败态被签名固化**：`apply()` 失败轮把 `settled` 存成实际读回值 `0`，下一轮
   `readings` 仍是 `0` → 签名相等 → `apply(force:false)` 短路，8 秒轮询永远不再重写。
   旧注释和 K18 断言都写「存实际值以重试」，只验 `settled == 0`，**没验重试真会发生**。
2. **client 句柄不可重建**：`private let hidClient` 长期运行后失效，
   `IOHIDServiceClientSetProperty` 写回显成功、读回恒 0；不重建 client，`refresh(force:true)`
   也救不回来。

**契约（`PointerAccelRetryPolicy`，纯函数）**

- `storedSignature(successSignature:allOK:)`：只有全成功才缓存签名；**失败轮返回空串**，
  保证下一轮 `apply(force:false)` 必定重写。成功轮短路优化不得丢。
- `nextFailureCount` / `shouldRebuild(count:elapsed:)`：连续失败 2 轮且过 30s 冷却 →
  `scheduleForceRefresh()` 重建 `hidClient` + 全量重枚举；冷却防止「失败→重建→又失败」死循环。
- `shouldQuickRetry(count:)`：失败后 1 秒补一次重试（上限 5 次），不等 8 秒轮询；
  上限防止设备永久写不进时每秒自循环。
- `hidClient` 必须是 `var`，`refresh(force: true)` 时重建。失败文案要写「正在自动重试」。

**断言与反向验证**

- K1–K34：含 K22 用**真实签名**模拟「下轮读数 vs 缓存签名」是否短路；
  K31–K34 覆盖快速重试与上限。K_W 补 KW10–KW18 接线守卫。
- K_MUT3（恒缓存签名 → K21/K22/K23 红）、K_MUT4（失败计数恒 0 → K24/K25 红）、
  K_WMUT（改回 `let` / 绕过策略 / 摘掉快速重试 → KW13/KW10/KW18 红）。
- ⚠️ **写断言的坑**：K22/K23 初版用占位串 `"sig-ok"` 比较，变异成「恒缓存」后
  碰巧仍不等于真实签名，两条不变红 —— 变异验证先把我自己的假绿断言抓了出来。
  **断言必须用真实签名做输入，才能区分「清空」与「缓存了别的非空值」。**

**真机验收**：部署后启动 `回读 -1.000 / -65536` 无红字；点「重新检测」（走重建 client）
仍 `-1.000`；hidutil 注入漂移 `0` → 11 秒自动纠回 `-65536`。全 harness `PASS=66 FAIL=0`。
**未覆盖**：句柄失效无法脚本化复现，「连续失败 → 自动重建」只有断言 + 变异覆盖，
需长期运行观察；§28 的主观手感结论不变，`-1` 是否消除发黏仍只能人工验收。

---

## §31 光标放大「立即生效」必须双向（2026-11-09）

**契约**：`CursorZoomSessionSync` 的终态**永远由用户当前开关决定**，不许假设「用户只想关掉」。

- `desiredEnabled=true` → 目标 `AXValue="1"`、落盘 `CGDisable…=0`、文案「光标会变大」；
- `desiredEnabled=false` → 目标 `AXValue="0"`、落盘 `=1`、文案「光标不再放大」。
- 已是目标态时 `needsDoublePress` 返回 true（离开再回来拨两次），否则拨一次即到位；
  两个方向同走 `verdict` 的四条硬门槛（按压成功 / 值真的变了 / 终态 / 落盘）。
- 设置页 `.onAppear` 只把 `CursorZoomController.systemEnabled` 读回来**显示**，
  绝不回写 `prefs.cursorZoomEnabled`；两者不一致时显式提示「点立即生效让系统追平」。
- 成功文案必须保留「请摇动鼠标确认…（画面效果程序无法代你观测）」，
  开与关都不得替用户宣称画面已生效。

**为什么**：上一版把终态写死「关」，用户打开功能后点「立即生效」反被拨回关，
还显示「确认光标不再放大」；同时 `.onAppear` 用系统值覆盖开关，构成方向性的假绿。
`HANDOFF.md` 第二十八轮有完整真机证据链。

**反向验证**：P/S 段 S26–S39、P_W 守卫 PW36–PW46、变异 MUT9（写死成「只会关」→
S28/S29 红）与 MUT10（按压次数写死 → S36/S38 红）。注意变异必须落在**纯逻辑本体**上：
打在 `apply→perform` 参数上不会被断言覆盖，看似「没抓红」其实是变异没进被测路径。
另：断言编号前缀会撞车（`^FAIL S2` 会匹配 `FAIL S28`），一律用 `^FAIL $CASE( |$)`。

## §32 光标放大：开关变化自动重载 + 重载记录（2026-11-09）

**契约（不可回退）**：

- 写盘成功（`CursorZoomApplyResult.ok`）才安排自动会话重载；写入失败时开关会回弹，
  绝不能拨系统设置（会把系统拨到没有用户意图的方向）。防抖 600ms，连续拨只跑最后一次。
- **不能加「方向变了才跑」这个条件**：`prefs.cursorZoomEnabled` 是本地缓存，可能与系统真值不一致，
  用户拨到「看起来没变」的值恰恰是会话滞后最需要重载的一次。
- 自动路径与手动按钮必须共用同一个 `CursorZoomSessionSync.apply(desiredEnabled:)`，
  即同一套四条硬门槛；不得因为「自动」就跳过终态校验、失败提示或用户确认。
- ledger（`smoose.zoom.lastSync`）只记录**成功触发过的重载方向 + 时间戳**，写后独立读回校验；
  失败结果一律不记账，否则重启后会显示假的「已按目标态重载」。记录必须带方向，不能只存时间戳。
- 状态文案分三态：`never` / `upToDate(enabled)` / `stale(previous, desired)`；
  禁止出现「尚未重载」（那是 App 丢了记录，不是系统状态回退），
  也禁止出现「已生效，无需确认」，成功仍要写「画面效果仍需你自己确认」。
- 焦点：`apply` 在 `perform` **之前**取 `NSWorkspace.frontmostApplication`，完成后用
  `NSRunningApplication.activate(options: [.activateAllWindows])` 恢复；
  不使用 `NSApp.activate(ignoringOtherApps:)`（macOS 27 真机实测会把前台掉到 Finder）。

**为什么**：macOS 的 WindowServer 只在登录会话启动时读 `CGDisableCursorLocationMagnification`，
第三方写 plist 不热重载；只有系统设置自己拨 `AX_FIND_CURSOR` 才触发会话重载。
让用户在每次拨开关后再点一次「立即生效」是把系统限制转嫁给用户，应自动完成；
按钮保留为失败重试 / 用户主动触发。

**反向验证**：S40–S61、P_W 守卫 PW47–PW69、变异 MUT11–MUT14 与 P_WMUT。
全量基线 `PASS=73 FAIL=0`。冷启动首轮约 20 秒、之后约 2.4 秒，stale 文案须如实标注首次耗时。
验收时不要拿「App 运行中直接读磁盘 plist」的快照判断 ledger —— cfprefsd 可能还没 flush。

---

## 35. v1.4.6 发版闭环（2026-11-09）

- **D30 发版前必须确认「线上上一版到底含什么」**：用 `curl` 下载线上 `v1.4.5` asset、解出 Mach-O，
  再用 Python `bytes.count` 比对关键常量（别用 `grep -a` 搜中文常量，会漏报）。
  实测线上 1.4.5 里 `AX_FIND_CURSOR` / `CursorZoomSessionSync` / `CursorZoomAutoSyncPolicy` /
  `PointerAccelRetryPolicy` / `CursorZoomSyncLedger` 计数全 0，新包分别 ≥1；`SettingsLayout` 两边同为 26。
  所以 Release notes 只写 26–29 轮增量，别把已在 1.4.5 的布局修复重复算进去。
- **D31 打包与上传分离**：`release.sh` 不带 `--github` 只出本地包；上传用 `curl` REST 幂等脚本。
  每次 POST 前先 GET 确认（超时 ≠ 失败）、asset 走 `uploads.github.com`、失败重试**绝不重建 zip**
  （每次 build 的 LC_UUID 变化会让 sha256 改变，notes / manifest 就对不上）；
  闭环以 `GET /releases/latest` 的 asset `digest` 与本地 sha256 比对为准，不靠「命令返回 0」。
  `dist/Smoose-1.4.6.json` 的 `url` 需发布成功后补填。
- **D32 端到端验收链**：测试 `PASS=73 FAIL=0`（含变异）→ 打包 → 发布 → 下载 asset 逐字节比对 →
  解压验签（顶层 app / 版本 1.4.6/13 / bundle id / `TeamIdentifier=6U2DQJ6Z2N`）→
  真源码 `UpdateCheck.decide` 对线上 `releases/latest`（1.4.3/1.4.4/1.4.5 → `available(1.4.6)` 且 url 正确、
  1.4.6/1.5.0 → `upToDate`）→ 部署本机 → 授权保留 → 重启无崩溃。
- **D33 TCC 授权查询路径**：辅助功能授权记录写在**系统级**
  `/Library/Application Support/com.apple.TCC/TCC.db`，用户级 `~/Library/...` 查不到；
  只读查询用 `sqlite3 "file:...?mode=ro"`。同证书重新签名时 DR 绑定证书而非 cdhash，升级不掉授权。
- 本轮产物：Release `v1.4.6` / id `439040662` / asset `Smoose-1.4.6.zip` 1130497 字节 /
  sha256 `0db37dcbd6218d278dd83b2ce6c3b34920df00b23e620bc9d5eb27119bdefa15`；
  本机 `/Applications/Smoose.app` 二进制 sha256 `d65b1502…84a2`。

## 36. 悬停解释（2026-11-09，「有必要的地方加入悬停显示解释」）

**契约**：设置页 / 菜单栏面板里「看标签猜不出语义」的控件，鼠标悬停 1 秒左右弹出解释。
文案只说三件事——这个数字 / 开关改变什么、单位和系统默认值、以及容易误用的组合；
一眼能看懂的开关不放（悬停气泡太多会变成噪音，用户干脆不再悬停）。

**实现形状**（改动只允许沿这一条走，别在调用点散落字符串）：

| 层 | 文件 | 职责 |
| --- | --- | --- |
| 键 | `Sources/HelpText.swift` `enum HelpKey` | 控件语义的稳定名。按「控件在界面上作用」命名，不按存储字段命名（同一字段在全局 + 每应用两处出现） |
| 文案 | `HelpText.text(_:)` | 每个键一句中文解释。T 段对这张表本身做断言 |
| 入口 | `View.smooseHelp(_:)` 三个重载 | 唯一调用形状：要统一加延迟 / 改 AppKit 直设 toolTip，只改这一处 |
| 挂载 | `Sources/Views.swift` | 每处控件挂一个键 |

`LabeledSlider` 走**两条路**：滑条下方常驻一行小字（`Text(HelpText.text(help))`），
整行再挂 `.smooseHelp(help)`。常驻小字在窗口变窄或字号变大时会被压掉，悬停那条不占布局。
`ModifierBypassRow` 同形。Toggle / Picker / Button 只有悬停一条路（它们没有可压缩的常驻位）。

**断言**（harness T 段，`SMOOSE_SWIFT_EXTRA=-disable-sandbox ./run_tests.sh`）：

| 编号 | 断言 | 抓什么 |
| --- | --- | --- |
| T1–T4 | 编译真 `HelpText.swift`：键齐全 / 非空 / ≥12 字 / 无 TODO 残留 | 加了键忘写文案、拿占位短句糊弄 |
| T5 | 两句解释不能完全一样 | 复制粘贴漏改 —— 症状是「悬停半天发现说的是另一项」，比没有解释更难发现 |
| T6 | 文案不能等于键名 | 把驼峰键名当文案填了 |
| T7 | 可选键重载对 nil 不产生文案 | 形状守卫（无头环境弹不出气泡） |
| T_W 1 | `LabeledSlider` 必须同时有常驻小字和悬停挂载 | 只写一半 |
| T_W 2 | 不许留裸字符串 `help: "…"` | 绕过文案表，文案就守不住了 |
| T_W 3 | **每个键都必须在 `Views.swift` 里有调用点** | 定义了没人用 = 死文案 |
| T_W 4 | 悬停挂载总量 ≥ 20 | 只挂一两个等于没做 |
| T_W 5 | `HelpKey?` 重载必须存在 | `LabeledSlider` / `ModifierBypassRow` 传可选键 |
| T_MUT1 | 清空一条文案 → T2 报红 | 变异没落在被测路径 |
| T_MUT2 | 全网同一句 → T5 报红 | 同上 |
| T_WMUT | 摘掉滑条悬停挂载 → T_W 的「滑条没挂悬停气泡」成立 | 接线抓得到 |
| T_MUT3 | 摘掉 `addAppRule` 挂载，把整条 `tw_guard` 喂给副本 → 必须报「未接线的键: addAppRule」 | 自证式变异的替代：守卫自己在坏源码上跑一遍 |

**T_W 的两个假绿 / 虚报坑（2026-11-09 修，都是 zsh + BSD grep 的）**：

1. `for C in $TCASES` —— 本脚本是 zsh，默认**不做单词拆分**，`$TCASES` 会变成
   「一整串带换行的参数」；而 BSD `grep -F` 把 pattern 里的空行当成「匹配任意行」，
   于是这条检查**恒真**，从来没抓到过未接线的键。必须写 `${=TCASES}`。
2. 边界正则只写 `[^A-Za-z0-9]` 会**虚报**：`help:` 那一路的实参常常跨行
   （`ModifierBypassRow(..., help: .boostModifiers` 换行再写 `)`），而行尾符不参与
   grep 逐行匹配。要写 `([^A-Za-z0-9]|$)`，且 `$` 必须是双引号串末的裸 `$`
   （写 `\$` 会被 grep 当成字面美元符号，恒不匹配）。
3. `${C}` 的显式花括号不能省：`$C[^A-Za-z0-9]` 会被 zsh 当成对 `C` 取下标，
   报 `bad math expression`。

**真机验收（唯一不依赖「摇鼠标看画面」的客观证据）**：`Probe/AXHelpProbe.swift`
用 `AXUIElementCopyAttributeValue(k, "AXHelp")` 从 WindowServer 读回每个控件真实挂上的
toolTip。`.help()` 在某些容器里会被吞掉，源码全绿而真机悬停毫无反应 —— 只有这条路能抓到。

    swiftc -O Probe/AXHelpProbe.swift -o /tmp/axhelp && /tmp/axhelp --expand --confirm-interact
    # 2026-11-09 实测：6 个 tab + 设置窗口共 99 个控件带 tooltip
    # tab0 常规 43 / tab1 指针 30 / tab2 每应用 11 / tab3 按键 6 / tab4 游戏 1 / tab5 关于 4

`--all` 把没有 tooltip 的控件也列出来（排查「该挂没挂」只能靠这个）；`--expand`
会请求点开每应用的折叠行，但必须再加 `--confirm-interact` 才会真的合成点击。菜单栏面板是 `NSPopover`，不出现在 `kAXWindowsAttribute` 里，
探针读不到，那一处的悬停只由 T_W 的源码级守卫覆盖。

**本轮未覆盖的边界**：每应用「细节参数」折叠组里的轴向开关（6 个新键）在真机 AX 树上
读不到 —— 折叠内容连 AX 树里都没有，且 `focusAppID` 只能从菜单栏面板设置，脚本无法展开。
这 6 处的证据是：文案在出厂二进制里逐条命中 + T_W 3 要求每个键都有调用点
（且 Views.swift 随 E 段整包编译）+ 同一个 `List` 容器里的「接管」复选框与两个滑条
已实测带 tooltip。要补真机读数，需要手工点开折叠组后重跑探针。

**顺带修掉的既有问题**：`smoose://settings?tab=N` 的 tab 顺序与代码注释里写的
（0 常规 1 每应用 2 按键 3 游戏 4 关于 5 指针）不一致，实测是
0 常规 1 指针 2 每应用 3 按键 4 游戏 5 关于。探针注释已按实测改。

## 37. 指针线性接管的取证与生效条件（2026-11-10 真机实测）

**契约**：
- 「鼠标刚动 / 停久了再动时像被控制，手速上来就正常」不是 Smoose 在拦指针，而是 macOS
  自己的指针加速曲线：速度相关，低速增益 < 1。按当前配置（`pointerSpeedManaged=false`、
  `factor=1`）`handlePointerMove` 的 `needRewrite` 恒 false，mouseMoved 原样透传。
- 关掉那条曲线的唯一手段是「接管加速度 → 线性」：给外接鼠标的 HID 服务写
  `HIDMouseAcceleration = -65536`（-1.000 = 加速与灵敏度均禁用，严格 1:1）。
- **0 不是关闭**：0 = 最小加速度，曲线仍在（只是最弱），正是发黏手感的来源；
  系统默认是 163840（2.500）。
- 写入只落在「符合 GenericDesktop/Mouse 用法」的服务上：G502 X 的 USB Receiver 暴露
  鼠标 / 键盘 / 消费类控制共 5 个集合，`IOHIDServiceClientConformsTo(GD_Mouse)` 只认其中
  2 个鼠标集合，写入也只落这 2 个；键盘与 consumer 集合上的同名键与指针手感无关。
- 生效条件：写入只在 Smoose 运行期间被（重）套。退出 App 后已写入的值**不会**丢；
  但 App 没在跑时发生的一次系统侧重置，会一直停在新值上直到下次启动。

**断言（已验证）**：
- A1 冷启动取证：App 未运行 → 两个指针服务读 0；`open -g` 启动 12 秒内 → 两个服务都变
  -65536，状态区同步「线性 1:1（加速与灵敏度均禁用）· 回读 -1.000」。
- A2 持久性：`quit app "Smoose"` 后仍 -65536；App 退出状态下鼠标静置约 4 分钟、5 次采样
  仍 -65536。
- A3 排除重启 / 睡眠：`uptime` = 5 天 15 小时，`pmset -g log` 无 sleep/wake 事件。
- A4 探针与 App 视图在「好状态」下一致：`Probe/AccelReadProbe.swift` 只读，报 2/2 线性，
  与状态区「回读 -1.000」互相印证。（坏状态下是否也一致未验证，见下。）

**未验证项**：
- 0 的来源未定位：机器 5 天未重启、写入退出不丢、静置不丢，所以只能是「App 上次长时间
  运行期间写入漂移」（2026-11-09 记录过：跑约一天后停在 0、重启 App 立刻恢复）之后 App
  被退出，再无人改写。要定位必须先复现漂移。
- 漂移机制（怀疑旧 client 的 `IOHIDServiceClientCopyProperty` 回显读到的是写入值而非内核
  真值，使 8 秒轮询签名恒等、永久短路）**只是推测，零证据**，不得当作结论使用。
- 「线性之后是否还发黏」是主观指标，只能人工验收。

## 38. 同名设备不是重复：物理身份与列表消歧（2026-11-10 真机实测）

**契约**：
- 列表里出现多行同名设备**不是重复，不得合并**。真机实测：系统同时挂着两个物理罗技接收器
  （`USB Receiver@01120000` PID 50504 / `USB Receiver@03100000` PID 50503，不同 USB 口、
  不同接口数、不同 `DeviceUsagePairs`），而两者的 `Product` 字符串完全相同（都叫 `USB Receiver`）。
  合并成一行会谎报设备数，并让加速度写入少写一台（`apply` 是对 `devices` 逐台写的）。
- 反过来，原样显示两行同名也不行：用户无法判断接管覆盖了哪几台。正确做法是
  **同名时追加物理标识**，单设备时保持原名（加后缀纯属噪音）。
- 标识优先级：`ProductID`（用户能拿去和系统报告 / G HUB 对照）→ `LocationID`（USB 位置）
  → 都没有（蓝牙 / 内建）就原名，**不编造假标识**。
- 写入路径不因显示消歧而改变：`devices` 仍是全量，`eligible` / `skipped` 的筛选逻辑不动。

**断言（已验证）**：
- B1 `ioreg -l -w0` 树形结构证实两个 `IOUSBHostDevice` 节点（@01120000 / @03100000），
  PID 与 LocationID 均不同；用 `IOHIDServiceClient` 读两台的 `DeviceUsagePairs` 也证实不同。
- B2 部署后 AX 树读回：游戏页三行标题为 `USB Receiver（PID 50504）` /
  `Apple Internal Keyboard / Trackpad（内置）` / `USB Receiver（PID 50503）`；
  指针页设备行与加速度状态行同样带 PID。
- B3 消歧纯函数 `DeviceLabel` 的 7 条分支由 harness H42 覆盖（含「单设备不加后缀」
  「PID 优先」「退回 USB 位置」「两者都没有就原名」）。
- B4 全量 `SMOOSE_SWIFT_EXTRA=-disable-sandbox ./run_tests.sh` → PASS=79 FAIL=0。
- B5 加速度接管未被消歧改动破坏：部署后两个指针服务独立读回均为 `HIDMouseAcceleration = -65536`。

**未验证项**：
- 「两个接收器各自对应哪只具体鼠标 / 键盘」无法从 HID 属性判定（两者 Product 同名），
  只能由用户按 USB 口物理插拔确认。
- `lghub_agent` 在每个接口上持有 user client 是否会在某个时刻回写 HID 参数
  （可能解释 2026-11-10 早些时候那个 `HIDMouseAcceleration = 0`）**未验证**。

## 39. 自动重载调度加固与更新器安全闭环（2026-11-10，「你定」）

**边界**：只做能靠纯函数 / 文本守卫断言守住、且**不碰滚动与采样热路径**的改动；
所有契约都由 `run_tests.sh` 的 Z / Z_W / Z_W2 / Z_MUT / Z_WMUT 守护，最终 PASS=89 FAIL=0。

### 39.1 会话重载调度（`CursorZoom.swift`）

- **串行而非取消**：`CursorZoomSyncQueue.submit/finish` 保证 `apply` 一次只跑一个；
  运行中又来的目标只记最后一次，跑完补一次。取消已进 `perform` 的任务无效（同步 AX 调用
  取消不了），跳过则会丢掉最后一次开关方向。`debounceTask` 只追踪「尚未开始」的防抖等待。
- **冷启动判定必须在 `open()` 之前**：读 `NSWorkspace.runningApplications` 里
  `com.apple.systempreferences` 是否存在。之后读永远是「已在运行」。`pollDelaysMilliseconds`
  给固定 16 次轮询分配间隔：冷启动 16×1600ms≈25.6s，已在跑 16×250ms=4s；次数与
  `for _ in 0..<16 {`、`guard let t = target` 两处精确串不变，找不到照样判 `targetNotFound`。
- **第二压前置条件**：`shouldPerformSecondPress` 要求 `press1Code == 0` **且**
  `afterFirst != before`。首压报错或值没变都不得再按，否则开关被留在非目标态、plist 反相，
  却只回一句失败。
- **落盘读回**：`shouldKeepWaitingForStored` 最多 8×125ms 等异步写盘；等不到照旧交给
  `verdict`，四条硬门槛一个都不放宽。
- **焦点恢复**：`shouldRestoreFocus` 仅当当前前台仍是系统设置才 `activate`；用户已切走不拽回。
- **不变**：600ms 防抖、`verdict` 四条硬门槛、ledger 失败不写、双向 `desiredEnabled`、
  PW34/35/31/48–53/65–69 的精确串、「请摇鼠标自行确认」、§32 禁止的「方向没变就跳过」。

### 39.2 更新器（`UpdateModel.swift` / `Updater.swift`）

- `Asset.digest` 解析 `assets[].digest` 的 `sha256:` 前缀，回落到 `manifest.sha256`；
  顶层显式值优先，非 sha256 前缀一律不认。默认 GitHub 源从此**真的**有 sha256 校验。
- `UpdatePackageVersionCheck.verdict`：解压后读包内 `CFBundleShortVersionString`，
  与 `manifest.version` 按 SemVer 归一化比对；不一致 → `versionMismatch`，读不到 →
  `bundleVersionMissing`。**签名只证明「谁发的」，不证明「发的是哪一版」**，所以这条不能省。
  `declaredVersion` 以参数传入后台队列，避免读 @Published。
- **不变**：`codesign --verify --deep --strict` + `TeamIdentifier`、`zip -y`、
  `smoosePointerConfigChanged` 通知路径（S31a–e）、`replaceApp` 回滚。

### 39.3 反向验证（本轮抓到一次断言假绿）

- 6 趟源码变异 + 1 趟接线变异，每趟先确认「文件确实被改 + MUTANT 标记存在」，
  再要求对应 `FAIL Zxx` 标签变红 **且进程非零退出**。
- `Z_MUT_press2` 初版 rc=0 没抓红：Z18 的负例里「首压报错」与「值没变」同时成立，
  短路 `press1Code == 0` 后仍被另一条件挡住 —— 断言表达不了具体原因。补 `Z40`
  （首压报错但值已变）单独卡住该条件后全部抓红。**写断言必须让每个条件都有专属负例。**
- 编译验证：`build.sh` RC=0、`codesign --deep --strict` 通过、`TeamIdentifier=6U2DQJ6Z2N`。
  `strings` 查 Swift 方法名报 0 是假阴性（不进 cstring 段），以 `nm -a` 为准。

### 39.4 发版与文档

- `scripts/publish.sh`：curl REST 幂等（POST 前 GET、重试前 GET、同名 asset digest 一致跳过、
  `GET /releases/latest` 四项闭环、回填 manifest），`--dry-run` 只做本地前置自检。
  **发布是不可逆操作，须用户单独确认；助手不得擅自执行。**
- ⚠️ `release.sh` 不带 `--github` 会重写已发布的 `dist/<ver>.zip` 并清空 manifest 的 url；
  发布后不要重跑。本地 dist 与线上 asset 字节不一致时，以线上 digest 为准。
- README 三处过期数字已校正；SPEC / HANDOFF 章节编号重复问题**本轮未动**（会断大量交叉引用）。

### 39.5 本轮明确不做（有真实回归面）

`Model.persist()` 独立 scrollSig 解耦（不能复用 `pointerSig`）、GamePerf 按页门控
（动 S35/S36 采样契约）、`findTarget` 主线程 AX 遍历、文档章节重排。
理由见 HANDOFF 第三十四轮 ⑦ 与 11-09 工作记忆。

## 40. HID++ 协议层边界与接收器排查（2026-11-12，「1 2」）

**契约**：`Sources/HIDPPProtocol.swift` 是唯一平台无关的 HID++ 代码，只允许
`import Foundation`，只含 0x2201 报文常量、DPI 列表解析、档位计算、SET 报文构造与
写入结果判定；不得出现 IOKit / AppKit / SwiftUI / CoreGraphics、IOHIDDevice、
CFRunLoop、NSWorkspace、DispatchQueue。设备枚举、`IOHIDDeviceSetReport(0x11)`、
接收器轮询与 DPI 自动同步策略全部留在 `LogitechHIDPP.swift`。

**为什么值得抽**：这是全项目唯一能跨平台复用的逻辑（约 115 行纯函数），但收益是
「让 Smoose 自身更干净、更好测」，**不是**为移植铺路 —— Windows/Linux 侧传输层与 UI
已有 OpenLogi / Solaar 等现成实现。不要把它当成跨平台第一步。

**防假绿**：抽文件最怕「抽出去就没人测了」。因此 L 段直接编译新文件，L_MUT / L_MUT2
直接在新文件上做变异并仍须被 L23 / L16/L17 抓红；`proto_purity_guard`（P1–P4）盯住
平台纯度并带前置条件（必须仍有 `HIDPPDPIParser` / `HIDPPDPIWrite`），L_MUT3 注入
`import IOKit` 必须变红；LW14 要求 `build.sh` 真的编译新文件。最终 `PASS=90 FAIL=0`。

**接收器现状（只读探针实测）**：两个物理接收器 `0xc547` / `0xc548`，各有一个
`0xFF00` HID++ 控制接口；前者支持 0x2201（featureIndex=7），后者返回 0 不支持。
竞争进程 G HUB agent、Logi Options+ agent、BetterTouchTool 与 Smoose 同驻。
注意 macOS 的 IOKit 允许多 client 打开同一 HID 设备，**不同于 Windows Bolt/Unifying
接收器「一次只允许一个应用持有 HID++」**；macOS 上的风险是同一 0xFF00 通道并发
请求造成响应串扰，排查方向应是报文 swId / 回显校验，而不是「谁抢占了设备」。
`Probe/HIDPPReadOnlyProbe.swift` 只枚举属性，不 open、不 SetReport、不注册回调。

## 41. 滚动配置签名解耦（2026-11-12，「继续」）

### 41.1 契约

`Model.persist()` 不再无条件调用 `ScrollEngine.shared.apply(s)`。只有
`ScrollConfigSnapshot` 变化时（含首次 `previous == nil`）才 apply；其余字段只落盘。

签名字段全集来自 `ScrollEngine.swift` 的 `config.*` 读取点与
`StoredState.profile(for:)` / `bindings(for:)`：

| 读取位置 | 依赖字段 |
| --- | --- |
| `profile(for:)`（M:250-259），由 `apply` 与 `setActiveApp` 重建 `cachedProfile` | `masterEnabled` / `global` / `apps` |
| `bindings(for:)`（M:245-247），ScrollEngine:409 | `bindings` / `appBindings` |
| ScrollEngine:218-219 | `pointerSpeedManaged` / `pointerSpeedFactor` |
| ScrollEngine:307-311 / :419 / :426-427 | `ignoreTrackpad` / `deviceVerdicts` / `swapBackForward` / `triggerOnMouseUp` |

**不参与签名的字段**：`launchAtLogin`、`pointerAccelManaged`、
`pointerAccelerationValue`、`pointerIncludeBuiltIn`（已废弃）、`cursorZoomEnabled`、
`autoCheckUpdates`。它们变化时不碰滚动引擎。

### 41.2 不可越过的三条边界

1. **不得复用 `pointerSig` 做门控**。它只含 3 个 HID 加速度字段，而这三个正是
   ScrollEngine 完全不读的。按它 gate，改主开关 / 倍率 / 前后键交换 / 触发时机 /
   每应用配置时 `config` 停留旧值 —— 严重静默回归，不是小风险。
2. **S31a–e 文本守卫与 `.smoosePointerConfigChanged` 通知路径原样保留**；
   `UserDefaults.standard.set(data, forKey: Self.key)` 必须照常，否则
   `cursorZoomEnabled` 等字段重启后回默认。
3. **`PointerController.shared.apply(force: false)` 仍无条件调用**：它自带
   `appliedSignature` 短路，且通知路径会驱动 `refresh(force:false)`；本轮不碰，
   同步 IOKit 那部分收益留待后续单独评估。

`ScrollEngine.shared.install(initial:)` 之后首次 `persist()` 仍会 apply 一次
（`lastAppliedScrollConfig == nil`），与改动前行为一致且启动时无滚动手势，无害。

### 41.3 反向验证

Q 段整编真 `Model.swift` + 计数桩，断言的是真源码行为而非脚本副本：

- Q1–Q2 首次必 apply / 相同不 apply。
- Q3–Q12 **逐字段**验证 10 个相关字段改动必触发 apply —— 漏一个字段即变红。
- Q30 v1.5.0 追加：`deviceVerdicts`（设备级判定）同样参与签名。
- Q13–Q18 逐个验证 6 个无关字段改动不触发 apply。
- Q19–Q25 真 `persist()` 序列：拨 `cursorZoomEnabled`、`autoCheckUpdates`、
  `pointerAccelerationValue` 后 `ScrollEngine.applyCount` 保持 1；改 `global.speed`、
  `triggerOnMouseUp` 后依次变 2、3。
- Q26 指针路径照常、Q27–Q29 三个无关字段仍照常落盘。
- Q_W 接线守卫（门控 / 落盘 / S31 路径 / pointerSig 原文）。
- 五趟负例：`Q_MUT_field`（漏一个字段 → Q9 红）、`Q_MUT_gate`（短路门控 → Q20–Q23 红）、
  `Q_MUT_persist`（顺手 gate 落盘 → Q27–Q29 红）、`Q_MUT_verdict`（判定漏出签名 → Q30 红）、
  `Q_WMUT`（接线守卫自身 → QW1 红）。

全量基线 `PASS=90 FAIL=0` → **PASS=96 FAIL=0**，退出码 0。
v1.5.0 追加 V 段 6 项后为 **PASS=102 FAIL=0**（见 §42.3）。

### 41.4 明确不做：GamePerf 按页门控

`Views.swift:796-800` 把「数据来自本来就在跑的 tap + CVDisplayLink，打开页面零额外开销」
写成刻意设计；`refreshDevices()` 挂在 1Hz `recompute`，`recordPointer` 在 tap 独立线程。
按页 `stop()` 会造成设备列表 stale、首次进页无样本，还要给跨线程热路径加同步原语，
收益可能为负且无实测瓶颈。**CVDisplayLink 是插帧刚需，任何时候都不得停**。

## 42. 设备级滚动类型识别（v1.5.0）

设计文档：[docs/device-detection-design.md](docs/device-detection-design.md)。
本节只固化契约与断言，实现理由见设计文档。

### 42.1 契约

1. **归属**：`DeviceAttribution` 用 `IOHIDManager` **非独占**监听
   `GenericDesktop/Mouse|Pointer` 与 `Digitizer/TouchPad|TouchScreen` 集合，
   每设备只记录「最后一次 HID 上报的 mach 时间」；`handleWheel` 用
   `CGEvent.timestamp` 在 **50ms** 窗口内就近匹配。不 open / 不 seize / 不改写输入。
2. **设备键**：`builtin`（内置）/ `pid:<PID>@loc:<LocationID>`（外接）/
   `pid:<PID>@name:<Product>`（蓝牙，无 LocationID）/ `name:<Product>`（无 PID）/ `unknown`。
   `registryID` 重新插拔会变，**不得**用于持久化。
3. **能力**：`DeviceCapabilityClassifier` 按 HID 集合判定，多集合只升不降
   （`touchSurface` > `wheelMouse` > `unknown`）。
4. **三层判定**：`DeviceScrollPolicy.shouldIgnore` = 用户覆盖
   （`StoredState.deviceVerdicts[键]`，缺键 = `.auto`）→ 设备能力 → `continuous && ignoreTrackpad`。
5. **硬不变式**：`device == nil` 且 `verdict == .auto` 时，结论必须**逐字等于**
   `continuous && config.ignoreTrackpad`，即 v1.4.6 的行为。
6. **降级**：输入监控权限被拒、匹配不到、时间窗失配，一律让归属返回 nil，
   功能整体静默失效而不是影响滚动接管。
7. **持久化**：`deviceVerdicts` 走 `StoredState` 的 `decodeIfPresent`，
   旧配置文件解码后为空表；该字段参与 `ScrollConfigSnapshot`，改判定必须重新 `apply`。

### 42.2 断言（run_tests.sh V 段，编译真源码）

- V1–V4b 五种设备键形态，含 `registryID` 无关性与全空兜底。
- V5a–V5c 能力分类，V6a–V6c 多集合合并优先级。
- V7 `continuous` × `ignoreTrackpad` 四组合的退化路径（硬不变式 5）。
- V8–V9 用户覆盖压过能力层与启发式。
- V10 `touchSurface` 不依赖 phase 字段即放行；V11 误报鼠标不再被当成触控板忽略。
- V12 旧配置解码，V13 判定落盘往返，V14 判定参与滚动签名，V15 三档标签齐全。
- V_W 接线守卫：`handleWheel` 必须真的调 `DeviceAttribution` + `DeviceScrollPolicy`，
  且旧的 `if continuous && config.ignoreTrackpad {` 短路不得残留。
- 三趟负例：`V_MUT_override`（覆盖层失效 → V9 红）、`V_MUT_fallback`（退化路径丢
  `ignoreTrackpad` → V7 红）、`V_MUT_builtinkey`（丢 `builtin` 分支 → V1 红）。

全量基线 `PASS=96 FAIL=0` → **PASS=102 FAIL=0**（追加 S40 后为 103，见 §43）。

### 42.3 已知取舍

`wheelMouse` 能力对「触控面类但上报成 Mouse 集合且发连续事件」的设备（Magic Mouse、
部分高分辨率滚轮鼠标）会改变 v1.4.6 的行为：这类设备不再被 `ignoreTrackpad` 放行，
而是交给平滑。设计上认定这是修复而非回归，误判时用设备行的「滚动判定」单独改回。

## 43. 设备插拔与设备表刷新（2026-11-14 修复，P2）

**现象**：没开「接管加速度」时插上新鼠标，指针页设备列表不出现新设备，要重开设置才看得到；
v1.5.0 新增的「自动识别为」也停在窗口打开那一刻。

**根因**（两条，独立）：
1. `PointerController.startDeviceWatch()` 只 `IOHIDManagerCreate` + `Open` + 注册回调，
   **从未 `ScheduleWithRunLoop`**。IOHIDManager 的回调只在已挂到在跑的 run loop 上才派发，
   所以 matching / removal 一次都不触发。插拔实际全靠 8 秒兜底轮询，
   而该轮询第一行是 `guard Preferences.shared.pointerAccelManaged else { return }` ——
   没开接管的用户没有任何刷新路径。§4.5 / D24 记录的「插拔事件驱动」实际从未生效。
2. `DeviceAttribution` 不是 `ObservableObject`，行视图直接读静态方法，
   插拔后不会重绘。

**修复**：
- 把 manager 挂到主 run loop（回调本就只是把重刷丢回主线程，不必另起线程）。
- `DeviceAttribution` 改 `ObservableObject` + `@Published private(set) var devices`，
  登记/移除时在主线程发新快照；`PointerDeviceRow` 改订阅它。

**断言**：S40a（必须 `ScheduleWithRunLoop(..., CFRunLoopGetMain())`）、
S40b（`DeviceAttribution: ObservableObject`）、S40c（行视图订阅设备表）。

**未验证**：物理插拔需要真机插拔一次才能确认端到端；代码层面只能保证回调被派发的前提条件成立。

## 44. 单帧距离守恒与大滚动量截断（2026-11-15 反编译审计轮）

**契约**：`ScrollAxis.advance(dt:tau:)` 每帧最多向消费端投递 ±512px，但 `sent`
只能累计本帧**实际投递**的像素；未投递的余量必须留在 `current - sent` 中，下一帧继续
投递，最终 `sent == target == current`。

**根因**：旧实现先在 `sent += whole` 记录完整 due，再对返回值做 ±512 截断。单帧 due
超过 512px 时，超出部分被记成已发送，之后不会再出现在 `due` 中，造成永久距离丢失。
这不是 UI 显示误差，而是高倍率、高分辨率滚轮或加速键场景下的真实滚动距离缺失。

**断言**：

- `Tests/InterpTest.swift` 新增「巨大单格 2000px」场景：默认 `speed=2.4`，预期
  `2000 × 2.4 = 4800px`；修复前实际 2112px，修复后必须精确回到 4800px。
- A 段继续要求所有常规场景的「预期总距离 = 实际总距离」，且方向突变输出存在。
- 全量 `SMOOSE_SWIFT_EXTRA=-disable-sandbox ./run_tests.sh` → **PASS=104 FAIL=0**。

**边界**：只改输出记账顺序，不改变每帧 ±512px 的节流上限，不改变 `adaptiveTau`、
相位、点击刹车或任何用户配置。`ScrollCurve` 与 UI 曲线预览不需要改。

## 45. 斜向锁定（2026-11-15）

**契约**：`ScrollProfile.axisLockThreshold` 默认 0（关闭）。大于 0 时，如果一次滚动的
较小轴 / 较大轴 ≤ 阈值，则丢弃较小轴；两轴比例超过阈值时保留原始双轴。只过滤事件分解，
不改变主方向的滚动距离；负号原样保留，非有限值返回 `(0, 0)`。阈值在内部夹到 0...1。

**实现**：`Sources/ScrollAxis.swift` 的 `ScrollAxisLock.apply(vertical:horizontal:threshold:)`
是纯函数；`ScrollEngine.handleWheel` 在原始行数 / 加速倍率之后、`prepare` 之前调用。
全局和每应用 profile 均可独立设置；套用预设时保留用户阈值，旧配置 `decodeIfPresent` 兜底 0。

**断言**：run_tests.sh A2 编译真 `Sources/ScrollAxis.swift`，覆盖关闭、垂直主方向、水平主方向、
比例超过阈值、负号、恰好等于阈值、阈值夹到 1、单轴和 NaN。T_W 同时要求全局与每应用两处
`.smooseHelp` 接线和文案存在。S18e/S18f 验证套用预设仍保留用户阈值、默认值为 0。

## 46. 设置页易用性 P0（2026-11-15）

**首屏状态条**：常规页顶部用 `HealthStatus.items` 的纯数据快照展示四项状态：
辅助功能权限、滚动接管（总开关 + 权限 + event tap）、指针设备数、当前 App 是否命中专属规则。
异常项点击跳转：权限到「关于」、接管到「滚动」或「关于」、设备到「指针」、当前 App 到「按应用」。

**一键诊断**：关于页的「复制诊断报告」调用 `HealthStatus.report` 写入剪贴板，报告包含版本、
权限、tap 状态、当前 App / bundle、专属规则、设备数、最近滚动来源与回环计数；
「重新检测」会重新校验权限、`ScrollEngine.revalidateTap()`、`PointerController.refresh(force:)`
与 `LogitechHIDPP.refresh()`。没有把诊断报告伪装成「修复成功」，它只提供可复制的证据。

**简易 / 高级模式**：`@AppStorage("smoose.advancedSettings")` 默认 false。简易模式保留
总开关、输出方式、常用曲线、预设、开机；高级模式才显示滚轮行数、最小步长、曲线预览、
轴向 / 反向 / 斜向锁定、临时透传和按住加速。模式只改变可见性，不改持久化配置。

**断言**：S18-S28 编译真 `Model.swift`，覆盖状态四项、全绿条件、异常红色 / 黄色、
报告标题、版本与 tap 字符串；J_W 继续守住六页 `ScaledTabContent` 与 TabView 根视图。

## 47. 添加应用：自动识别与手动模板（2026-11-15）

**自动模板白名单**：`ScrollProfile.suggested(forBundleID:)` 只对保守 bundle id 分组：
聊天（微信 / QQ / Slack / Discord / Teams）→「聊天软件」；浏览器（Safari / Chrome / Edge /
Firefox / Arc / Brave）→「浏览器」；终端与编辑器（Terminal / iTerm2 / VSCode / Xcode / Zed）→
「原生 App」。未知 App 返回 nil，调用方沿用全局，不做模糊猜测。

**新增流程**：按应用页顶部 `@AppStorage("smoose.newAppPreset")` 选择「自动识别」或任一预设。
手动选择优先于自动白名单；自动模板只改曲线参数，并保留全局的 boost、模拟触控板和斜向锁定。
新增后每行提供「套用预设模板」菜单，可再次切换，也可从全局复制。

**断言**：S18-S28 编译真 `Model.swift` 断言聊天 / 浏览器 / 编辑器 / 未知 App 的自动分组；
模板存在性另由 S23d/S23e 守住。UI 使用 `profileForNewApp` 与 `preservingGlobalOutput` 接线。

## 48. 模板策略保留与设备拔插归属（2026-11-17）

**模板策略保留**：`ScrollProfile.templateForNewApp(bundleID:presetName:global:)` 统一新增每应用规则的模板选择：自动识别只提供曲线建议，手动预设覆盖曲线；透传键、加速键、倍率、输出方式、斜向锁定全部沿用全局。`preset(named:preservingBoostFrom:)` 同时保留 `bypassModifiers`，因此每行「套用预设模板」不会重置用户配好的透传策略。

**设备归属围栏**：`DeviceAttributionPolicy.closestKey(connectedKeys:lastSeen:timestamp:windowNanos:)` 把在线设备集合作为显式输入；已拔掉设备不再按残留时间戳抢归属。两台设备同时间上报按设备键字典序做稳定裁决；同一物理设备的最后一个 HID 集合移除时清理能力 / 名称 / 时间戳缓存，避免重新插入时带着旧状态复活。窗口仍为 50ms，归属失败继续回落事件启发式。

**断言**：S18 段编译真 `Model.swift`，覆盖自动聊天 / 手动浏览器 / 未知 App 的透传与输出保留；V 段编译真 `Model.swift` + `DeviceAttribution.swift`，新增 V16–V20 覆盖在线 / 离线 / 最近 / 同时间 / 超窗，并用 `V_MUT_disconnected`、`V_MUT_tiebreak` 确认断言会报红。

## 49. 后台监听生命周期（2026-11-17）

`App.applicationWillTerminate` 必须同时停止 `ScrollEngine`、`GamePerfProbe` 和 `DeviceAttribution`。`DeviceAttribution.stop()` 清空在线设备、能力、名称与最后时间戳，清空后 `device(forTimestamp:)` 返回 nil，滚动判定回落事件启发式。harness `V_LC` 用真源码文本守卫覆盖接线，并用 `V_LC_MUT_appstop` / `V_LC_MUT_clearkeys` 验证守卫会报红。

## 50. 交接文档与实测对齐（2026-11-18）

本轮**不改源码**，只把交接文档刷新到与当前实况一致，并记录重新取证的数字：

- 全量 `SMOOSE_SWIFT_EXTRA=-disable-sandbox ./run_tests.sh` → **PASS=109 FAIL=0**（30 段）。
- `/Applications/Smoose.app` = 1.5.0 / build 14，Mach-O sha256
  `482c8c0d5a8dc4ea70674e8e7cabea6e8261271d3bce5c65e63921bdea43248e`，
  `codesign --verify --deep --strict` 通过，`TeamIdentifier=6U2DQJ6Z2N`，pid 57089，
  系统级 TCC `kTCCServiceAccessibility|app.smoose.macos|2`。
- 线上 `GET /releases/latest` = **v1.5.0**，asset `Smoose-1.5.0.zip` 1,192,543 字节 /
  `digest=sha256:0368ccbe…`。本地 `dist/Smoose-1.5.0.zip` 已被外部进程重打为
  `0a46833f…`，因此发版状态只认线上 digest。
- 源码规模：`Sources/` 19 个 Swift（8272 行）+ `TouchEvents.c` + 3 个 IOHID 头（合计 9145 行）。
- 仓库状态：GitHub `main` = `d59f926`，工作树干净；本地工作目录无 `.git`，提交走 clone 副本。

**修订的过期数字**：HANDOFF §1「源码 14 个文件」与「版本源 latest = v1.4.3」；
README / SPEC 里的 `PASS=104`；README 编译单元清单补 `DeviceAttribution.swift`。
历史轮次段落中的旧 PASS 数属于当时快照，保留不改。

## 51. 设备参数显示真实硬件型号（2026-11-28）

用户反馈「游戏」页「设备参数（硬件实读）」里罗技那一行写着 `USB Receiver`，问「能不能都显示实际硬件」。

**根因**：这一行来自 `PointerController` 枚举到的 IOHID 服务，名字是服务的 `Product` 属性。
罗技 Unifying / Lightspeed 接收器把这个字段写死成 `USB Receiver`，真实鼠标型号不在 USB 描述符里；
直连 USB 的外设（本机 SteelSeries `Rival Gaming Mouse`）本来就是真名，所以只有接收器这一行是假的。

**数据来源**：接收器的 HID++ 2.0 特性 `0x0005`（Device Name）。
真机取证：对 PID `0xC547` 的 `0xFF00` 控制接口发 `GET_FEATURE(0x0005)` 得 `featureIndex=3`，
再发 `GET_DEVICE_NAME` 读回 ASCII `G502 X LIGHTSPEE`（16 字节填满，无 `\0` 结尾）。

**关联键**：鼠标服务与接收器的 HID++ 控制接口共享同一个 `LocationID`
（本机都是 `0x01100000`）。用它把名字挂回正确的行，绝不按 PID 猜——两个罗技接收器的 PID 可以完全相同。

**实现分层**（保持 harness 可离线断言）：

- `HIDPPProtocol.swift` 里的 `HIDPPDeviceName` 是纯函数：`featureIndex(_:)` / `parse(_:)` / `isGenericName(_:)`。
  响应布局 `[0]=0x11 [1]=devIdx [2]=请求 subId [3]=address [4...]=参数`；`parse` 必须校验 `address == 0x18`，
  否则串包会被当成名字（`H43p`）。
- `LogitechHIDPP.swift` 里的 `HIDPPNameCache` 缓存 `LocationID → 型号`；UI 每秒只读缓存，
  **不能**每秒去问硬件（一次 HID++ 握手 + 预热要几百毫秒，会卡住 1 Hz 统计线程）。
- `HIDPPProbe.run()` 在以 `SeizeDevice` 独占打开、刚发完 DPI 能力查询（此刻接收器已被唤醒）后，
  顺手读一次 `0x0005`；同时把候选设备的循环改成「读完名字再决定是否继续」，所以多接收器也能各拿到名字。
- `refreshMissingNamesIfNeeded()` 兜底：接收器刚插拔 / 首次探测时仍在休眠会导致读不到，
  App 用非独占连接补读，失败隔 3 秒重试，上限 6 次；补读期间让出 DPI 长连接（`isReadingNames` 进同一道门禁）。
- `GamePerf.swift` 的 `HardwareNameResolver.resolve/displayTitle` 是纯逻辑：真实名优先，
  读不到 / 空串 / 仍是通用名（`USB Receiver` 等）一律回退系统名，绝不编造。
- `GamePerfProbe.hardwareNameSource` 注入缓存读取；`Views.swift` 的游戏页用 `displayTitle` 出标题。
- 罗技设备全部拔出时清空缓存，避免同一 USB 口换鼠标后继续显示旧型号。

**真机验收**：部署后打开 `smoose://settings?tab=game`，只读 AX 文本导出显示
`G502 X LIGHTSPEE` / `Rival Gaming Mouse` / `G915 TKL` / `Apple Internal Keyboard / Trackpad（内置）` 四行，
罗技那一行不再是 `USB Receiver`。

**harness**：H43a–H43p 覆盖真实名优先、未读到回退、LocationID 不匹配、空白名、通用名、
大小写、标题拼接与 `0x0005` 报文解析；`H43k` 验证探针真的取到注入的名字。
`H43_MUT`（恒回退系统名）要求 `H43a/H43h` 变红，`H43_MUT2`（`parse` 不校验 address）要求 `H43p` 变红。
全量 `PASS=111 FAIL=0`。

**边界**：只有罗技 HID++ 接收器有这条路。其它厂商的接收器若不支持或名字本身为空，继续显示系统 `Product` 名，
这是刻意保留的回退，不是漏做。

## 52. 交接文档与实测对齐（2026-11-29）

本轮**不改源码**，只把文档刷新到与实况一致，并重新取证：

- `/Applications/Smoose.app` = 1.5.0 / build 14，Mach-O sha256
  `cabee018f22fe0e209fd17b67dcdee4ebaf150ab66e262b9c49059c3850db977`，
  `codesign --verify --deep --strict` 通过，`TeamIdentifier=6U2DQJ6Z2N`，pid 2732，
  系统级 TCC `kTCCServiceAccessibility|app.smoose.macos|2`。
- 全量 `SMOOSE_SWIFT_EXTRA=-disable-sandbox ./run_tests.sh` → **PASS=111 FAIL=0**。
- 源码：`Sources/` 18 个 Swift（8576 行）+ `TouchEvents.c` + 3 个 IOHID 头；GitHub `main` = `285de3e`。
- 线上 `GET /releases/latest` = v1.5.0，asset `Smoose-1.5.0.zip` 1,192,543 字节 /
  `sha256:0368ccbe5ddc4f1ac8ff8cafffc8e2fa66f38dbb346d5628bf52a7e37f49e20e`。
  本地 `dist/Smoose-1.5.0.zip` 被外部进程重打成 `425fcae8…`，发版状态只认线上 digest。

**接收器恢复实况**：上一轮记录的 `10 01 8F 00 08 08 00`（Resource Error）已随物理拔插恢复，
`GET_FEATURE(0x2201)` 重新返回 `featureIndex=7`。但**恢复后正在运行的 App 不会自动重探**，
实测需重启 Smoose 或点「刷新」，之后游戏页才显示 `G502 X LIGHTSPEE`。该限制已写入 HANDOFF §7。

## 53. 接收器恢复后自动回填真实型号（2026-11-29）

**问题（第四十四轮实测）**：接收器从 HID++ Resource Error（`10 01 8F 00 08 08 00`）恢复后，
正在运行的 App 不会自动重探 —— 探测只在启动 / 设备插拔回调 / 用户点「刷新」时触发，
游戏页一直停在 `USB Receiver`，必须重启 Smoose。

**根因**：补读循环只有「3 秒 × 6 次」的快速重试，失败到底就彻底放弃；且「设备明确不支持
0x0005」与「此刻暂时读不到」被混为一谈 —— 前者再读一万次也没有名字，后者隔一分钟就能好。

**契约（§53.1 结果分类）**：一次补读尝试的结论必须是五选一，且只有「明确不支持」不可重试：

| 结果 | 含义 | 可重试 |
| --- | --- | --- |
| `name(String)` | 读到真实型号 | 否 |
| `unsupported` | `GET_FEATURE(0x0005)` 回 index 0 = 设备不支持 | 否 |
| `transientError` | 收到 HID++ 错误帧（0x8F / Resource Error） | 是 |
| `noResponse` | 接收器没响应（多半在睡） | 是 |
| `openFailed` | 设备打不开（被独占 / 临时 IOKit 错误） | 是 |

**§53.2 归并**：逐设备结果用 `HIDPPNameBatch.merge` 归并成「名字字典 / 明确不支持集合 / 要不要重试」。
只要还有一个设备属于可重试类，就必须继续重试；全是「明确不支持」时立即停止，不再空转。

**§53.3 节奏**：`HIDPPNameRetry` —— 快速阶段 3 秒一次共 6 次；慢速阶段 60 秒一次共 30 次（30 分钟）；
预算用完返回 `nil`（放弃，绝不无限重试）。读到名字立即 `reset()` 从头再来。
慢速档刻意低频：频繁独占 / 频繁读会干扰 G HUB 与 Logi Options+。

**§53.4 缓存**：`HIDPPNameCache` 增 `unsupportedLocations` —— 明确不支持的接收器不再计入
「还缺名字的接收器数」，因此不会为它空转；拔光设备时与名字一起清空。

**§53.5 界面**：游戏页在有接收器还没读到真实型号时给一行说明
（`HardwareNameResolver.hasPendingReceiver` 判据：设备名含 "Receiver" 且该 LocationID 在缓存里没有条目），
写清重试节奏与「恢复后自动换名、不用重启」，避免用户误以为功能坏了。

**§53.6 不变式**：
- 读失败绝不覆盖已读到的名字（`HIDPPNameCache.update` 只写新值，不删旧值）。
- 绝不编造名字：读不到就是读不到，界面回退系统 `Product` 名。
- 「明确不支持」只影响**这个名字**的补读，绝不影响 DPI 能力探测（`0x2201` 是另一条链路）。

**验收**：
- harness：H44a–H44u（分类 / 节奏 / 预算 / 归并 / 界面判据）+ `H44_W` 接线守卫 +
  三趟变异（慢速写成 3 秒 → H44f/H44g 红；快速写成 60 秒 → H44e 红；界面不提示 → H44l 红）。
  全量 `PASS=115 FAIL=0`。
- 真机：`Probe/HIDPPNameProbe.swift` 读出 PID `0xc547` / LocationID `0x01100000` /
  `G502 X LIGHTSPEE`，`retryable=false`；部署后游戏页 OCR 首行 `G502 X LIGHTSPEE`，
  无 `USB Receiver` 行，且未出现「还没读到真实型号」提示（名字已读到 → 提示不出现）。
- **未验证**：Resource Error 那一帧本轮没能在真机复现（接收器健康），
  「错误帧 → 自动回填」的端到端行为由逻辑断言 + 接线守卫 + 变异守住，非现场跑出。
  另实测「另一进程独占 0xFF00 接口」在本机**不会**阻断读取（IOKit 允许多 client 打开同一 HID 设备），
  因此无法用独占方式人为制造该错误态。

**部署**：`/Applications/Smoose.app` = 1.5.0 / build 14，
Mach-O sha256 `f0c921dc4d38276ff301323f866e7bef41b6bf83690bcb1988e99122d334062d`，
`codesign --verify --deep --strict` 通过、`TeamIdentifier=6U2DQJ6Z2N`、pid 98400、
TCC `kTCCServiceAccessibility|app.smoose.macos|2` 保留。未发版。

### 53.7 发版 v1.5.1（2026-11-29）

- `Resources/Info.plist` 1.5.0/14 → **1.5.1/15**；
- `scripts/release.sh`（不带 `--github`）打出 `dist/Smoose-1.5.1.zip`
  （1,251,194 字节 / `sha256:bc287b63cb868afa7f84f9ca8a11daba68c69bccdb73bee8a58a5e0521449691`）；
- 先 REST POST 建 Release `v1.5.1`（手写变更说明），再 `scripts/publish.sh` 上传 asset
  （脚本复用已有 Release id），末尾以 `GET /releases/latest` 闭环核对 tag / asset / digest / size；
- 独立复核：线上下载的 asset sha256 与产出端一致、zip 顶层 `Smoose.app` / 1.5.1 / build 15 /
  bundle id `app.smoose.macos` / `codesign --verify --deep --strict` 通过 / `TeamIdentifier=6U2DQJ6Z2N`；
- 该线上包原样部署到 `/Applications/Smoose.app`（Mach-O sha256 `094f2431…5c92a1`），pid 9704，
  TCC `kTCCServiceAccessibility|app.smoose.macos|2` 保留；游戏页 OCR 仍读出 `G502 X LIGHTSPEE`。

## 54. 指针页也显示真实硬件型号（2026-11-29 第四十六轮）

**起点**：§51 只把「游戏」页换成真实型号，「指针」页的设备行仍然是 `USB Receiver`。
用户 2026-10-28 的原话是「能不能都显示**实际硬件**」——「都」字意味着所有出现设备名的地方，
只改一页等于没改完。实测确认：指针页设备行与状态区都写着 `USB Receiver`。

**实现分层**：

- `GamePerf.swift` 新增纯函数 `HardwareNameResolver.displayTitles(receiverNames:devices:)`：
  先按 `LocationID` 解析真实名（沿用 `resolve` 的回退规则：空串 / 通用名 / 没读到都回退系统名），
  再按「系统名重复 **或** 真实名重复」判同名并追加 PID / USB 位置。
  判据取「或」而不是「真实名优先」是为了**老行为不退化**：两个接收器的系统名都叫 `USB Receiver`，
  真实名解出来之前也必须带后缀（否则用户以为重复）；真实名重复是新增场景
  （两只同型号鼠标接在两台接收器上，光看名字分不出是哪台）。
- `PointerController` 增 `receiverNamesProvider: () -> [UInt32: String]`（由 `App.swift` 注入
  `HIDPPNameCache.shared.names`）与 `@Published deviceTitles: [UInt64: String]`。
  控制器不直接依赖 HID++ 层，注入方式与 `GamePerfProbe.hardwareNameSource` 一致。
- 状态区文案（`statusLabel`）改用 `deviceTitles` —— 真机截图抓到的第二个缺口：
  设备行换名了、状态区还写着 `USB Receiver`。根因是 `apply(force:false)` 的签名短路：
  加速度签名没变就直接 return，真实名后到时文案永远不重算。
  修法：签名之外再加一个「标题签名」，标题变了也必须重算状态文案（`appliedTitlesSignature` / `titlesChanged`）。
- 名字是异步补读出来的，读到之后要能自己反映到界面上：`HIDPPNameCache.update` 发
  `.smooseHardwareNamesChanged`，`PointerController` 监听它并 `refresh(force:false)`。
  通知名定义在 `LogitechHIDPP.swift`（不是 `Model.swift`）：N 段 harness 只编译
  `LogitechHIDPP.swift` + `HIDPPProtocol.swift`，通知名随文件走才不会漏。
- 指针页「设备」区补一行「还有接收器没读到真实型号」的提示（与游戏页同一判据
  `HardwareNameResolver.hasPendingReceiver`），免得用户看到 `USB Receiver` 以为功能坏了。

**真机验收**（AX 只读文本导出，不截图 OCR）：

- 指针页设备行：`G502 X LIGHTSPEE` / `G915 TKL` / `Apple Internal Keyboard / Trackpad（内置）`，
  无 `USB Receiver` 行；
- 指针页状态区首行：`G502 X LIGHTSPEE  线性 1:1（加速与灵敏度均禁用） · 线性标志 不支持(回退 -1) · 回读 -1.000 …`；
- 游戏页无回归：三行仍是 `USB · 1000 Hz` / `Bluetooth Low Energy · 125 Hz` / `FIFO · 125 Hz`，
  首行 `G502 X LIGHTSPEE`，且未出现「还没读到真实型号」提示。

**harness**：H45a–H45h 覆盖真实名优先、读不到回退、系统名重复仍消歧、真实名重复也消歧、
单设备不加后缀、非罗技设备不动、标题数量守恒；`H45_W` 七条接线守卫（来源 / 通知 / 标题 / 注入 /
状态区重算）；`H45_MUT`（真实名被忽略）要求 `H45a` 变红，`H45_MUT2`（真实名重复不消歧）要求 `H45e` 变红。
全量 `PASS=118 FAIL=0`。

**边界**：真实名仍然只对罗技 HID++ 接收器生效；其它厂商设备继续显示系统 `Product` 名。
「接收器恢复后自动回填」仍是 §53 的慢速兜底节奏（最快 1 分钟），本轮没有改这个取舍。

## 55. 板载档位编辑（Onboard Profiles，HID++ 0x8100）（2026-11-29 第四十七轮）

**用户诉求**：2026-11-29「我要编辑板载 g502x 的设置」→「先怎么可以编辑 鼠标中键左右和按压自定义」。
即：在 Smoose 里编辑鼠标**自带的板载配置**（左键 / 右键 / 中键等按键的自定义动作），
而不是只在 Smoose 里改滚动曲线。

### 55.1 先取证，再动手

写硬件不能靠猜，所以第一步是**只读探针**（`Probe/HIDPPOnboardProbe.swift`，全程只读）：

- **特性枚举**：通过 FEATURE_SET（0x0001）的 fn 0x10 枚举出该鼠标支持的**全部 28 个特性**：
  `0x0000 0x0001 0x0003 0x0005 0x1d4b 0x0020 0x1004 0x2201 0x2121 0x8100 0x8110 0x8060
  0x1500 0x1802 0x1803 0x1806 0x1811 0x1805 0x1830 0x1875 0x1861 0x1890 0x18a1 0x1801
  0x1e00 0x1e22 0x1eb0 0x18b1` → **0x8100 Onboard Profiles 确实存在**（featureIndex = 9）。
- **基本信息**（fn 0x00）：`memory=1 count=5 oob=2 buttons=11 sectors=16 size=255 shift=10`
  → 5 个档位、11 个按键、扇区 255 字节。
- **profile 头**（fn 0x50）：扇区 1..5，启用的是 1 和 2（3/4/5 是空模板）。
- **扇区原文**：255 字节，末 2 字节是 CRC。

**决定性判据**：按 **CRC-16/CCITT（init 0xFFFF、poly 0x1021、不反转、大端）** 算出来
的值与设备存的一致（档位 1 = `0x99f4`）→ 布局与 CRC 算法都被真机验证过，写回才安全。

### 55.2 踩过的坑（都写进代码注释了）

1. **root 报文认错响应**：HID++ 的 root 报文头都是 `[0x11, devIdx, 0x00, 0x00]`，
   迟到的旧响应会被当成新响应的答复（探针一度误判「鼠标睡着」）。
   解法：特性下标一律走 FEATURE_SET 的 fn 0x10 枚举拿 —— 那是带特性下标的报文，不会认错。
2. **devIdx 含义**：接收器的 0xFF00 接口上，devIdx=0 是接收器本体、devIdx=1 是配对的鼠标；
   板载内存存在**鼠标**里，一律走 devIdx=1。
3. **鼠标会睡**：读之前要连续发几次请求把它唤醒（本机实测需要 3~4 次、每次间隔 250 ms 才稳定应答）。
4. **按键数不能从字节长度猜**：扇区里给 16 个槽留了位置，真正有几个键是设备上报的（`fn 0x00` 的 `buttons`）。
   解析时必须显式传 `buttonCount`，否则会解析出 55 个槽。
5. **功能码编码以本机实测为准**：设备自身的 FUNCTION 动作实测是 `90 <码> 00 00`
   （某些公开实现写的是第三字节 `ff`）。读不懂的 4 字节**原样保留**，绝不擅自改写。

### 55.3 扇区布局（本机实测 + 与公开协议一致）

```
[0]        报告率索引（1 = 1ms = 1000Hz）
[1]        默认 DPI 档下标      [2] Shift DPI 档下标
[3..<13]   5 个 DPI（每档 2 字节小端）
[13..<16]  RGB                  [16] 电源模式   [17] 角度吸附
[18..<20]  写入计数             [20..<32] 保留
[28..<30]  按下超时            [30..<32] 抬起超时
[32..<76]  11 个按键（常规层，每键 4 字节）
[96..<140] 11 个按键（G-Shift 层，每键 4 字节）
[160..<208] 名字（UTF-16LE）
[208..<252] 灯光效果（4 段 × 11 字节）
[253..<255] CRC
```

本机档位 1 的出厂内容：名字 `PROFILE_NAME_DEFAULT`、DPI `[100, 1600, 0, 0, 0]`、
报告率索引 1、RGB 全 255；按键为
`0=左键 1=右键 2=中键 3=后退 4=Shift+DPI 5=前进 6=左倾 7=右倾 8..10=无动作`。

**按键动作编码**（4 字节）：
`ff ff ff ff` = 无动作；`80 01 <值 2 字节大端>` = 触发另一个鼠标键（01 左 / 02 右 / 04 中 / 08 后退 / 10 前进）；
`80 02 <修饰键> <键码>` = 键盘组合；`80 03 <值 2 字节大端>` = 媒体键；
`90 <功能码> 00 00` = 设备自身功能（01 左倾 / 02 右倾 / 03 下一个 DPI / 04 上一个 DPI / 05 循环 DPI /
06 默认 DPI / 07 Shift+DPI / 08..0A 档位切换 / 0B G-Shift / 0C 电池状态 / 0D 选择档位 / 0E 模式切换）。

### 55.4 实现分层

- `Sources/HIDPPProtocol.swift`（纯逻辑、平台无关，harness 可离线断言）：
  `HIDPPOnboardAction`（解析 / 编码 / 文案）、`HIDPPOnboardCatalog`（可选动作目录）、
  `HIDPPOnboardProfile`（扇区 → 可编辑模型，只改用户动过的 4 字节，其余原样保留）、
  `HIDPPOnboardCRC`（CRC-16/CCITT）。
- `Sources/LogitechHIDPP.swift`（传输层）：`HIDPPOnboard`（读总览 / 读扇区 / 写扇区 / 读回校验）、
  `OnboardProfilesModel`（界面模型 + 备份）。
  写扇区三步：fn `0x60`（开写，带扇区号与长度）→ fn `0x70`（16 字节一块）→ fn `0x80`（提交）。
- `Sources/Views.swift`：`OnboardProfilesView` —— 指针页新增「板载档位（鼠标自带配置）」区：
  选档位 → 选层（常规 / G-Shift）→ 每个按键一个下拉 → 「写入到鼠标（写入后自动读回校验）」。

### 55.5 写硬件的三条纪律（不可绕过）

1. **写前备份**：第一次写某个扇区前，把它的**原始字节**存到
   `~/Library/Application Support/app.smoose.macos/onboard-backup/profile-sector-N.bin`（同名不覆盖）。
2. **写后读回校验**：逐字节比对 + CRC 校验，任一不符就如实报错（没有「看起来成功了」）。
3. **显式触发**：任何写入都必须由用户点「写入到鼠标」才下发，不自动写、不监听变化就写。

### 55.6 真机验收

- **写入链路**（`Probe/HIDPPOnboardWriteProbe.swift`）：在**未启用的档位 3**（出厂空模板、
  用户正在用的是档位 1、2）上改第 9 个按键槽 → 写入 → 读回与预期**逐字节一致** + CRC 自洽 →
  再把原始字节写回 → 读回与原始**逐字节一致** + CRC 自洽。已启用的档位全程没碰。
- **界面**：指针页新增「板载档位」区，能读出 5 个档位、名称、DPI 与 11 个按键的当前动作。

### 55.6b 两次「写正在使用的档位」的实测（2026-11-29，第四十七轮续）

用户追问「中键、左右滚动可以自定义吗」，于是做了两次**作用在当前启用档位（档位 1）上的真机实测**
（`Probe/HIDPPMiddleButtonTest.swift` / `Probe/HIDPPTiltTest.swift`），两次都自动还原：

| 实测 | 改前 → 改后 | 写入 | 读回 | 40 秒后设备是否改回 | 还原 |
| --- | --- | --- | --- | --- | --- |
| 中键（槽位 3，索引 2） | `80 01 00 04`（鼠标中键）→ `80 03 00 cd`（媒体键 播放/暂停） | 成功 | 逐字节一致、CRC 自洽 | **没有改回** | 写回后与原始逐字节一致 |
| 左倾（槽位 7，索引 6） | `90 01 00 00`（左倾）→ `90 00 00 00`（无动作） | 成功 | 逐字节一致、CRC 自洽 | **没有改回** | 写回后与原始逐字节一致 |

**机制层面的结论（已证实）**：Smoose 能真正改写 G502 X **正在使用**的板载档位，
设备接受、保留、并且不会在短时间内自行改回；写回原始字节也能逐字节还原。

**尚未证实的一环（如实标注）**：**用户体感**——「按下中键 / 向左拨滚轮之后行为有没有变」，
需要人按一下才知道，本轮两次实测都没拿到用户反馈。因此：
- 界面里加了一句保守提示：「鼠标可能把板载配置缓存在闪存里：写完如果按了没反应，
  把鼠标底部的开关拨一下（关机再开机）就会生效」；
- 没有把「立即生效」当成既定事实写进任何文案。

**顺带加的两处**：
- 档位信息行标出「当前正在使用」，并提示「改动只作用于所选档位，改非当前档位要切过去才看得出效果
  （切换档位本版还没做）」；
- 新增「还原备份内容」按钮：写坏了在 App 里就能退回备份，不用手工拼命令。

### 55.7 harness

H46a0–H46x：真机夹具（档位 1 的 255 字节原文）逐项断言 —— CRC 算得对、名字 / DPI /
11 个按键解析对、动作编解码往返、读不懂的动作原样保留、改一个按键只动那 4 字节、
改完重算 CRC 自洽、改回去逐字节回到原样；
`H46_W` 十条接线守卫（界面 / 三步写 / 备份 / 读回校验 / CRC）；
`H46_MUT`（写回不重算 CRC → H46w 必须红）。
全量 `PASS=118 FAIL=0`（H46 断言并入 H 段计数）。

### 55.8 边界

- 只对支持 0x8100 且带板载内存的罗技鼠标有效；不支持的设备不显示这一区。
- 本轮只做**按键动作**编辑；DPI / 报告率 / 名字 / 灯光虽然同一扇区里，改它们要另走一遍
  「写前备份 + 读回校验」，本轮没做。
- 启用 / 停用某个档位、切换当前档位（fn 0x10 / 0x30）本轮**没做**：它会立刻改变鼠标行为，
  且设备不允许关掉「正在使用的那一档」和「最后一个启用的档位」，需要单独的交互设计。

## 56. 板载宏（Onboard macro）（2026-11-29 第四十八轮）

**用户诉求**：「中键可以自定义宏 比如 135790」——即把中键绑到一段自定义按键序列。

### 56.1 先取证：这台机器上没有现成宏可抄

只读探针（`Probe/HIDPPMacroProbe.swift`）实测：

- **宏区 = 扇区 6..15**，全部是空的（每个扇区 255 个 0xFF）；
- **出厂 ROM（page 1）的 5 个档位里没有任何「宏动作」按钮**；
  → 也就是说**这台鼠标上没有现成宏样本**可用来反推格式，
  公开资料里只有别的机型（PRO X 2 等）的逆向结果，**不能照搬**。
- 所以下面的编码按公开协议实现，并且**必须靠真机写入验证**才能算数。

### 56.2 编码（三处真机事实）

1. **宏项 3 字节**：`0x43 <修饰键> <键码>` 按下、`0x44 <修饰键> <键码>` 松开、
   `0x40 <毫秒高> <毫秒低>` 等待；`0xFF` 结束。
   扇区 = 253 字节内容 + 2 字节 **CRC-16/CCITT**（与档位扇区同一套算法）。
2. **空宏必须带 CRC**：出厂的「空」是 255×FF，**但把它原样写回去会被设备拒绝**
   （实测「设备没有接受写入」）；写成「253×FF + 正确 CRC」才写得进去、读回一致、
   解析成 0 个动作。
   **后果（要如实说明）**：还原一个空宏扇区时，末两字节是 CRC 而不是 `ff ff`，
   **语义等价但不是字节等价**。
3. **按键引用宏的 4 字节**：`[behavior<<4 | 扇区高4位, 扇区低8位, 地址高, 地址低]`，
   behavior 0 = 执行宏、1 = 停止宏。
   ⚠️ **行为位必须原样保留** —— 解析器第一版把它丢了，harness H46q 直接撞红
   （`0x12…` 的行为位是 1，会被误判成「未知动作」；反过来丢掉行为位会把用户的
   「停止宏」悄悄改成「执行宏」）。

### 56.3 实现分层

- `Sources/HIDPPProtocol.swift`（纯逻辑）：
  `HIDPPOnboardMacroItem`（按下 / 松开 / 等待）、`HIDPPOnboardMacro`（`fromText` 文本解析、
  `encoded` 扇区编码、`decode` 解析）、`HIDPPOnboardAction.macro(behavior:sector:address:)`。
  文本语法：连续字符（`135790`）、空格分隔、`^a` = Ctrl+a、`,100` = 等待 100 毫秒；
  认不出的字符会被跳过并在界面提示。
- `Sources/LogitechHIDPP.swift`：`HIDPPOnboard.writeMacro` / `readMacro`（写宏扇区、读宏扇区）、
  `OnboardProfilesModel.assignMacro`（解析文本 → 找一个没被占用的宏扇区 → 把按键动作改成宏引用）。
  **写入顺序**：先写宏扇区（独立扇区），再写引用它的档位扇区。
- `Sources/Views.swift`：板载档位区加「宏」输入框；每个按键的「改为」菜单里出现
  「使用上面输入的宏」。

### 56.4 真机验收

- **安全测试**（`Probe/HIDPPMacroWriteProbe.swift` 的 `safe` 模式）：
  宏写进空闲的宏扇区 6 → 读回逐字节一致 + CRC 自洽 + 解析出 12 个动作；
  再挂到**未启用的档位 3** 的中键 → 读回一致；随后全部还原（档位 3 与原始逐字节一致，
  宏扇区回到空宏）。**用户正在用的档位 1、2 全程没碰。**
- **中键实测**（`live` 模式）：把宏挂到**正在使用**的档位 1 的中键 → 写入成功、读回一致 →
  45 秒后自动还原（中键与原始逐字节一致）。
  ⚠️ **体感结果待用户确认**：「按下中键是否真的打出 135790」需要人按一下，
  机制层已验证（写入 / 保留 / 还原），执行层未拿到反馈。

### 56.4b 找得到才算数：板载档位编辑器的入口位置（2026-11-29 第四十八轮续）

用户反馈「中键左右 自定义 没看到」。截图核对后发现**不是功能没做，是藏起来了**：
指针页在**窄窗口下是单列堆叠布局**（`ResponsiveForm` 的 1 列分支），
板载档位区排在「设备 → 罗技专属 → 板载档位」的**最后**，第一屏根本放不下，
不往下滚就看不到；而即使把它挪到第一列，也仍排在「光标放大」之后，依然在屏幕外。

三次调整的结论：
1. 挪到第一列 → 仍在「光标放大」之下，看不见；
2. 做成独立区块放在页内 → 同上；
3. **最终方案**：入口按钮放进**页面标题栏**（「板载档位编辑…」，第一屏最上一行，永远可见），
   完整编辑器用 **sheet 独立窗口**承载（560×600）——
   11 行按键 + 宏输入挤在窄列里本来就太挤，独立窗口也顺手解决了这个问题。

真机截图复核（AX 只读导出 + 截图）：标题栏右侧有「板载档位编辑…」；
点开后窗口内依次是「板上模式：启用 · 当前档位 1 · 共 5 个」、档位/层两个下拉、
「名字：PROFILE_NAME_DEFAULT · DPI：100 / 1600 · 当前正在使用」、宏输入框（占位符「例如 135790」）、
按键 1–11 十一行（每行右侧一个「改为」下拉）、底部「写入到鼠标（写入后自动读回校验）」与「还原备份内容」。

### 56.5 harness

H47a–H47t：文本 → 动作（数字键码必须是 0x1E…0x27，**不能整体错一位**）、
宏扇区编码与 CRC、往返解析、空宏必须带 CRC（**不能是 255×FF**）、
等待项与 `^a` 的编码、宏引用的解析/编码/行为位保留；
`H47_W` 六条接线守卫（输入框 / 菜单 / 文本解析 / 写宏扇区 / 写入顺序）。

### 56.6 边界

- 宏的**执行效果**依赖鼠标固件对 3 字节项的解释，本轮只在本机验证了「能写进去、能读回来」，
  「按下中键是否打出 135790」要人按一下才算数。
- 宏区只有 10 个扇区（6–15），已被引用的不会自动释放（界面会提示「没有空位」）。
- 宏不支持按住不放的长按序列（只按下+松开成对）。

## 57. 板载档位：入口可见性 + 复制/粘贴（2026-11-29 第四十九轮）

### 57.1 「没看到」其实是入口藏起来了

用户反馈「中键左右 自定义 没看到」。截图核对后确认：**功能做了，但入口排得太靠后**。
指针页在**窄窗口下是单列堆叠布局**（`ResponsiveForm` 的 1 列分支），
板载档位区排在「设备 → 罗技专属 → 板载档位」最后，第一屏根本放不下；
把它挪到第一列也仍排在「光标放大」之后，照样在屏幕外。

**最终方案**：入口按钮放进**页面标题栏**（「板载档位编辑…」，第一屏最上一行，永远可见），
完整编辑器用 **sheet 独立窗口**承载（560×600）——11 行按键 + 宏输入挤在窄列里本来就太挤，
独立窗口顺手解决了这个问题。

**教训（写进 SPEC 是因为容易再犯）**：新增功能光「做出来」不够，
**要按用户实际的窗口尺寸验证它出现在第一屏**；本项目设置页窄窗是单列堆叠，
页内任何靠后的分区都等于不存在。

### 57.2 复制 / 粘贴

用户诉求：「可以选择复制黏贴 功能」→「是改建（改为）选项里面加入 复制黏贴 选项」。

- **按键动作之间**：「改为」菜单里加「**复制这个动作**」「**粘贴到这一个**」
  （App 内部剪贴板，存的是完整的 4 字节动作码，包含读不懂的自定义码）；
  没复制过之前「粘贴到这一个」是禁用的，避免误覆盖。
- **宏内容与系统剪贴板互通**：宏输入框旁加「粘贴」「复制」两个小按钮
  （`NSPasteboard`），不用切出去复制 —— 菜单栏 App 里用户常忘了 ⌘V 在输入框里能用。

### 57.3 真机验收

AX 只读导出确认：展开「改为」菜单后，菜单项依次包含
`鼠标左键 / 鼠标右键 / 鼠标中键 / 后退键 / 前进键 / 无动作 / 左倾 / 右倾 / 下一个 DPI / 上一个 DPI /
循环 DPI / 默认 DPI / 按住切 DPI / 下一个档位 / 上一个档位 / 循环档位 / G-Shift / 电池状态 /
选择档位 / 模式切换 / 无动作 / 复制这个动作 / 粘贴到这一个`
（「使用上面输入的宏」只在宏输入框非空时出现）；编辑器窗口里有「粘贴」「复制」两个按钮。

### 57.4 harness

`H48_W` 六条接线守卫（动作复制 / 动作粘贴 / 两个菜单项 / 两个剪贴板按钮）。
全量 `PASS=122 FAIL=0`。

### 57.5 踩坑记录：不要在 harness 运行时部署

本轮一度在 `run_tests.sh` 运行时执行部署（`ditto build/Smoose.app /Applications/Smoose.app`），
而 harness 的 E 段**正在重写 `build/Smoose.app`** —— 拷过去的是半个包，
`/Applications/Smoose.app` 短暂变成「bundle format unrecognized」，
连带把 harness 的 H 段（它会校验**真实的** `/Applications/Smoose.app` 签名）打红，
出现 `FAIL=1`。
**规矩**：部署必须在 harness 跑完之后做；部署前先确认 `pgrep -fl run_tests.sh` 是空的。
（本轮已修复：重新构建 → 部署 → 签名校验通过 → 重跑 harness 得 `PASS=122 FAIL=0`。）

## 58. 「改了没生效」的真相：待写入提示（2026-11-29 第五十轮）

用户反馈「左倾 改复制不成功」。先查事实，**不猜**：

- 独立探针读设备：档位 1 的 11 个按键**全是出厂值**（按键 8 = `90 02 00 00` = 右倾），
  CRC 也对 —— **设备里一个字节都没被改过**；
- 但界面上按键 8 显示的是「左倾」——**草稿改了、设备没改**。

根因不是 bug，而是**交互缺一步提示**：复制 / 粘贴 / 改为**只改界面草稿**，
必须再点「写入到鼠标」才写进设备，而界面此前对此**毫无提示**，
用户以为已经生效（这正是「看起来改了却没成功」的来源）。

### 58.1 改动

- 模型记录从设备读到的**原始字节**（`originals`），
  与草稿逐按键比对，算出「**有几处改动还没写进鼠标**」（`pendingChangeCount`）。
- 改动作时立刻重算，并在**状态行**写明：
  「有 N 处改动**还没写进鼠标** —— 点「写入到鼠标」才会生效」；
- 编辑器下方加一行**橙色提示**：「复制 / 粘贴 / 改为都只是改了上面的预览，
  点「写入到鼠标」才会真的写进设备（写完会自动读回校验）」，有未写入改动时「写入到鼠标」按钮加粗。
- 写入成功后用读回内容刷新原始字节与计数（提示随即消失）。

### 58.2 端到端验证（全部走界面，不用探针代替）

1. 界面里把按键 8 改成「鼠标中键」→ 立刻出现橙色「● 有 1 处改动还没写进鼠标」；
2. 点「写入到鼠标」→ 状态行「写入并读回校验通过」；
   **独立探针读设备**：`按键7 常规=80 01 00 04`（= 鼠标中键，原为 `90 02 00 00` 右倾），
   同槽的 G-Shift 层保持 `90 02 00 00`（只改了当前层，符合预期）；
3. 界面里改回「右倾」→ 写入 → 状态「写入并读回校验通过」，
   探针复测 `按键7 常规=90 02 00 00` —— **设备恢复出厂值**。

结论：**UI 的写入链路是通的**；此前「不成功」的观感来自缺少待写入提示。

### 58.3 harness

`H49_W` 四条接线守卫（待写入计数 / 重算函数 / 原始字节记录 / 界面提示文案）。
全量 `PASS=123 FAIL=0`。

## 59. 代码精简与内存占用（2026-11-30 第五十一轮）

### 59.1 先量，别猜

| 场景 | 物理占用（footprint） | RSS |
| --- | --- | --- |
| 刚启动、设置窗关着 | 43.5–44.5 MB | 19–35 MB（随分配器波动） |
| 跑 12 分钟（设置窗关着） | **48.1 MB 封顶，不再涨** | 同上 |
| 设置窗开着 | 59–62 MB（一度到 90 MB） | — |
| 老实例（设置窗开了一小时） | 110.6 MB | 18.6 MB |

结论：
- `leaks` 报 **0 泄漏**；常驻路径的 footprint 会**封顶**（48.1MB）→ **没有无界泄漏**；
- 那个吓人的 110MB 来自「设置窗一直开着 + 我的 AX 探针反复连着」，
  不是后台偷偷长；
- 真正的常驻大头是**设置窗开着时的 +13~15MB**，而且**关窗后不释放**（窗对象常驻，
  SwiftUI 视图树也跟着常驻）。

### 59.2 代码精简

- `LogitechHIDPP.swift` 里「建 manager → 设匹配 → 开 → 枚举 → 关」这段样板**抄了 5 遍**，
  收成唯一的 `withLogitechHIDDevices` + `hidppControlInterfaces`；
  抄写的代价不只是行数：**其中 2 遍忘了关 manager**（探测路径、写 DPI 路径），是真实资源泄漏。
- 删死代码：`HardwareNameResolver.displayTitle`（已被列表级 `displayTitles` 取代，
  但老断言还在用 → 断言一并迁移，不让死代码靠断言续命）、
  `HIDPPOnboard.readMacro`、`HIDPPOnboard.writeRawSector`（无调用者）。
- 顺带清掉两个新引入的编译警告（`memory` 未使用、`current` 从未修改）——
  harness 有「警告即错误」的编译，警告会直接打红。

### 59.3 资源释放修复

1. **独占（Seize）打开的设备必须用相同 options 关闭**：
   `IOHIDDeviceClose` 之前一律传 `kIOHIDOptionsTypeNone`，
   独占打开的设备**根本没被释放** —— 设备一直被占着（别的 App 打不开），
   IOKit 侧每 client 的分配也不会回收。现在 `HIDPPSession` 记住打开时的 options。
2. **设置窗关掉后释放内容**：窗对象留着（还能叫回来），但 SwiftUI 视图树在关窗 60 秒后拆掉，
   下次打开重建。延迟 60 秒是为了「关一下又开」时不至于重置标签页 / 展开状态。
   实测：关窗后 60.3 MB → 56.0 MB（**−6.5MB**），重开后页面与数据一切正常
   （AX 复核：`G502 X LIGHTSPEE`、`当前硬件 DPI：1,600`）。

### 59.4 harness

`H50_W` 五条接线守卫：设备枚举样板只剩一份（`IOHIDManagerCreate` 计数必须 = 2：
唯一的 helper + App 常驻那个）、统一枚举函数存在、关闭用相同 options、
关窗释放内容的两个关键调用都在。
全量 `PASS=124 FAIL=0`。

### 59.5 边界与取舍

- 释放设置窗内容会**重置标签页 / 展开状态 / 滚动位置**（下次打开重建）；
  60 秒内重开则不会。
- 窗对象本身仍然常驻（关窗即销毁会让 `showSettingsWindow` 再也叫不回来 —— 实测过的坑），
  所以省下的是视图树那部分，不是全部。
- 内存数字与本机（本机 120Hz 屏、ProMotion、SwiftUI 设置窗）绑定，
  换机器不一定同量级。

## 60. 复制/粘贴搬到「鼠标按键行」上（2026-11-30 第五十二轮）

用户看了界面截图后指出：**「改为」菜单有 30 多项，复制/粘贴被埋在菜单最底下**，
要点开长菜单、滚到底才够得着 —— 「我是要把复制功能改到鼠标按键上」。

**改动（都在 `OnboardProfilesView`）**：
- 每个按键行右侧直接给两个小图标按钮：**复制**（`doc.on.doc`）、
  **粘贴**（`doc.on.clipboard`，没复制过之前禁用），都在「改为…」旁边，一键可达；
  两者都带 `.help()` 悬停说明。
- 「改为…」菜单本身缩短：15 项设备功能折进**子菜单「设备功能…」**，
  顶层只剩 5 个鼠标键 + 子菜单 + 无动作（+ 有宏内容时的「使用上面输入的宏」）。
- 新增一行**可见反馈**：「复制/粘贴：剪贴板里是「鼠标左键」」/「还没复制任何动作」，
  复制与粘贴的结果都写在这一行（以前点了复制**没有任何反馈**）。

### 60.1 顺带修掉的两个真问题

1. **「重新读取板载档位」没有清掉未写入的改动**：读完之后草稿被重新载入，
   但「有几处改动还没写进鼠标」的计数没跟着重算 → 橙色提示还挂着、
   按键行仍显示旧值。现在读完之后重算（`refreshPending`），计数归零、提示消失。
2. **扇区被读了两遍**：`readOverview` 里已经读过每个档位的扇区，
   模型又为每个档位 `readProfileBytes` 重读一遍（每次都要开一次 IOHID 会话 + 暖机，很慢）。
   现在总览把原始字节一并带回来，模型直接用（`Overview.rawSectors`），读不到才单独再读。

### 60.2 真机验收（AX 只读导出）

- 复制「按键 1」→ 反馈行变成「复制/粘贴：剪贴板里是「鼠标左键」」；
- 粘贴到「按键 9」→ 该行变成「鼠标左键」，反馈「已粘贴：鼠标左键」，
  同时出现橙色「● 有 1 处改动还没写进鼠标」；
- 点「重新读取板载档位」→ 计数归零、提示消失、草稿回到设备内容
  （独立探针复核：设备里的按键 9 仍是出厂值 `90 00 00 00` —— 全程没点写入，**鼠标配置没被动过**）。

### 60.3 harness

`H48_W` 的两条断言随之改成盯**行为**（`model.copyAction(fromButton:)` /
`model.pasteAction(toButton:)`）而不是旧菜单里的文案 ——
守卫要盯行为，不盯措辞。全量 `PASS=124 FAIL=0`。

## 61. 常用系统快捷键动作（复制 / 粘贴 …）（2026-11-30 第五十三轮）

用户诉求链：「中键左右 自定义 没看到」→「左倾 改复制不成功」→「我是要把复制功能改到鼠标按键上」
→「**我要让按键 7 有复制 按键 8 有粘贴**」。

**查清真正缺的是什么**：板载动作格式里**本来就有**「系统快捷键」这一类
（`80 02 <修饰键> <键码>`），解析与序列化早就支持（`HIDPPOnboardAction.modifierKey`），
但**动作目录里没列出来** —— 界面上根本没有「复制 / 粘贴」可选，
用户只能用宏绕（`^c` / `^v`），而且宏要先写宏扇区、更绕。
所以这不是「按钮找不到」，是**能力目录缺一项**。

### 61.1 改动

- `HIDPPOnboardCatalog.shortcuts`：复制 / 粘贴 / 剪切 / 全选 / 撤销 / 重做 / 查找 / 打印 / 保存
  （修饰键位与公开协议一致：Ctrl 0x01 / Shift 0x02 / Alt 0x04 / GUI 0x08；键码为 HID 键盘用法码）。
- 「改为…」菜单新增子菜单「**快捷键…**」，里面直接是这 9 项
  （顶层仍是：5 个鼠标键 / 快捷键… / 设备功能… / 无动作，菜单不长）。

### 61.2 真机：按用户要求直接改好

`Probe/HIDPPCopyPasteBindProbe.swift`（与 App 完全同一套写入路径）：
读档位 1 → 备份 → 按键 7（索引 6）= `Ctrl+C`、按键 8（索引 7）= `Ctrl+V` →
重算 CRC → 写入 → 读回校验：

- 写入结果「写入并读回校验通过」；
- 读回按键 7 = `80 02 01 06`、按键 8 = `80 02 01 19`，与预期逐字节一致，CRC 自洽；
- **G-Shift 层原样保留**（左倾 / 右倾），只改常规层。

备份：`~/Library/Application Support/app.smoose.macos/onboard-backup/profile-sector-1-before-copy-paste.bin`
（App 里「还原备份内容」按钮也能退回）。

**要说清的后果**：按键 7 / 8 原本是**倾斜滚轮**的左倾 / 右倾动作，
改完之后**倾斜就不再横向滚动了**，改成发 Ctrl+C / Ctrl+V。
想恢复：App 里点「还原备份内容」，或用上面的备份文件。

### 61.3 边界

- **存储已验证，执行未验证**：`80 02 <mod> <key>` 这类动作在本机**能被写入并读回**，
  但「按下倾斜键时系统真的收到 Ctrl+C」这一步要人手动倾斜一下才知道。
  （与此前宏的处境相同：格式存得下 ≠ 固件按这个语义执行。）

### 61.4 harness

H52a–H52g：目录里必须有复制 / 粘贴；Ctrl+C 必须编码成 `80 02 01 06`、Ctrl+V 编码成 `80 02 01 19`；
解析必须原样回来（写回不能把用户的快捷键改坏）；Ctrl+Shift 组合（0x03）可解析；文案可读。
`H52_W` 三条接线守卫（菜单子项 / 目录引用 / 赋值调用）。
全量 `PASS=125 FAIL=0`。

## 62. 板载「系统快捷键」在本机不执行（2026-11-30 第五十四轮 · 一次失败与回滚）

用户反馈两条，都成立：「**滚轮无法使用了**」「**复制粘贴也不成功**」。

### 62.1 先止血：回滚

按备份把档位 1 原样写回（`profile-sector-1-before-copy-paste.bin`）：
写入「写入并读回校验通过」、**与备份逐字节一致**、CRC 自洽。

**差异分析（回滚前做的）**：与备份相比，当前档位只差 **9 个字节** ——
槽位 6 的 4 字节、槽位 7 的 4 字节，加末尾 2 字节 CRC。
**其余 246 个字节一个没动** → 竖向滚轮、其它按键从来就没被影响过；
用户说的「滚轮不能用」指的是**倾斜滚轮的横向滚动**（那两格原本就是左倾/右倾）。

回滚后设备实测：`按键6 = 90 01 00 00`（左倾）、`按键7 = 90 02 00 00`（右倾），其余与出厂一致。

### 62.2 根因：把「能写进去」当成了「会执行」

板载动作 `80 02 <修饰键> <键码>`（键盘快捷键）：
**存储层完全正常** —— 写入成功、读回逐字节一致、CRC 自洽（这些都有实测记录）；
但**固件不执行它**：用户实测按键无反应。

再做了一次 **A/B 实测**排除「只是倾斜槽特殊」：把**后退键**（物理键，索引 3）暂时设成 `Ctrl+C`，
读回确认写入成功 —— 仍然没有任何复制反应，随后自动还原（与备份逐字节一致）。
**结论：这台鼠标的固件不执行板载里的键盘快捷键动作**（公开协议里有这一类，不代表固件实现了）。

### 62.3 可行路径：Smoose 自己的「按键」页

App 侧本来就有 `ButtonAction.copy`（⌘C）/ `.paste`（⌘V），由事件 tap 拦截侧键后投递。
已直接写好绑定（改 App 的绑定存档后重启验证，界面下拉已显示）：

- 按键 4（后退键）= 复制 ⌘C
- 按键 5（前进键）= 粘贴 ⌘V

⚠️ 代价：这两个键的原生点击（浏览器后退/前进）会被吞掉；改回「不执行操作」即可恢复。
⚠️ 前提：macOS 要把侧键识别成按钮 4/5 —— App 的「按键测试」区能验（App 自己也写了这条疑问）。

### 62.4 界面与文档的修正

板载编辑区的说明里加了一段明确警告：
「**板载动作能写进去 ≠ 固件会执行**：本机实测（G502 X）把按键设成「复制/粘贴」这类键盘快捷键后，
写进去、读回来都对，但按了没有任何反应（倾斜轮的横向滚动反而没了）。
要把鼠标键变成复制/粘贴，请用「按键」页的侧键绑定（需要 Smoose 在运行）。」

### 62.5 教训（写进 SPEC 是因为很容易再犯）

1. **存储成功 ≠ 功能可用**：板载这一层必须区分「能写进去并读回」与「固件会执行」；
   目录里列出的每一类动作，都要**真机按一下**才算验证过。
2. **改硬件配置前先问清代价**：这次把「倾斜滚轮」的两个槽位改成快捷键，
   直接让用户失去了横向滚动 —— 槽位有物理含义，不能当成「空槽」。
3. **回滚要能一键完成**：备份 + 「还原备份内容」按钮 + 与备份逐字节一致的校验，
   这套在本轮救回了现场（回滚后与备份逐字节一致）。

## 63. 板载宏型系统快捷键（复制 / 粘贴 …）（2026-11-30 第五十六轮 · 一次结论订正）

### 63.1 背景：第 62 节的结论只对了一半

第 62 节（本机实测）判定「板载的键盘快捷键动作固件不执行」，于是把「鼠标键 = 复制/粘贴」
改成了走 App 主机侧（需要 Smoose 在跑）。**这个结论不完整**，本轮被真机推翻：

| 写法 | 存储 | 固件执行 | 实测 |
|---|---|---|---|
| 直设快捷键 `80 02 <修饰键> <键码>` | ✅ 写得进、读得回、CRC 对 | ❌ **不执行** | 中键、后退键两槽都试过，按了没任何反应 |
| **板载宏**（每动作 = 按下 + 松开 + 修饰键） | ✅ | ✅ **执行** | 中键绑打字宏「AB」「135790」都打出字；Ctrl+C 宏绑 DPI-shift 键实测能复制 |

⇒ **复制/粘贴可以做成真正的板载**，关掉所有 App 也照样能用。
用户口述「之前可以的 板载复制/粘贴」= 宏这条路当时就已经跑通了。

### 63.2 为什么 G HUB 能设复制/粘贴（静态 REA 结论）

反编译 G HUB（只做只读静态分析）得到两条事实：

1. **它也能写板载宏**：`lghub_agent` 里有 `feature_8100_onboard_profiles.cpp`
   （含 `"Unknown feature 8100 profile format ID %d!"` → **不同机型有各自的 profile 格式 ID**）；
   UI 数据模型是 `modifierAssignments{…eventAssignments{buttonEvent, macroId}}` ——
   **按键赋值指向一个 macroId**，复制/粘贴是**宏**；`macros.proto` 里有 `Macro.Keystroke` / `Macro.Sequence`。
2. **它还有一条主机侧的路**：G HUB 装了 HID 过滤驱动
   `com.logi.ghub.hidfilter.dext`（DriverKit 系统扩展），
   内部是 `LogiHidFilterUserClient{ notifyRawReportAction / notifyParsedReportAction / notifyStopListeningAction }`
   —— 驱动在内核层截住鼠标的 HID 报告交给 agent，**agent 在主机侧合成按键**。
   所以 G HUB 的「主机侧动作」需要 App 在跑（和 Smoose「按键」页同类）。

### 63.3 本轮的规格变更

1. **动作目录新增 `HIDPPOnboardCatalog.macroShortcuts`**（复制 / 粘贴 / 剪切 / 全选 / 撤销 / 重做 / 查找 / 打印 / 保存），
   与原来的 `shortcuts`（直设 `80 02`）并存：
   - 界面菜单 `快捷键（板载宏）…` → 走**宏**（本机实测可执行）；
   - 界面菜单 `快捷键（直设，本机固件不执行）…` → 保留直设写法，但如实标注本机不执行。
2. **`HIDPPOnboardMacro.shortcut(modifiers:key:)`**：快捷键 → 宏（按下 + 松开）。
3. **宏扇区分配器 `HIDPPOnboardMacroAllocator.allocate`**（纯逻辑）：
   宏区只有 6..15 共 10 个扇区且**全设备共享**，所以
   **内容相同的宏必须复用同一扇区**，否则改几个键就把扇区用光；
   已改写过的扇区不可重复分配；宏区占满时返回 `nil`（不覆盖别人的宏）。
4. **待写入的宏从单个改成字典** `pendingMacros: [Int: HIDPPOnboardMacro]`：
   以前是单个 `pendingMacro`，**挂第二个宏会把第一个顶掉，第一个宏永远不会被写进设备**（真 bug）。
   写盘时逐个写宏扇区（每个写前先备份原始字节）→ 再写引用它们的档位扇区。
5. **`HIDPPOnboardAction.isTiltFunction`**（设备功能 0x01 左倾 / 0x02 右倾）：
   实测**倾斜两格不接受任何自定义动作**（直设、宏都试过，按了没反应，只丢横向滚动），
   所以界面在给倾斜槽分配宏时**直接拦下来并说明原因**，不再让用户白忙一场。
6. **文本宏语法扩展**：`^x` = Ctrl+x；`^+x` = Ctrl+Shift+x（`+`=Shift、`!`=Alt、`$`=GUI）。

### 63.4 板载档位编辑的写入顺序（不变，仍是三条纪律）

写前备份该扇区原始字节 → 先写宏扇区（各自也备份）→ 再写档位扇区 → **读回逐字节比对 + CRC 校验**，
不符就如实报错；写入必须由用户显式点「写入到鼠标」触发，绝不自动下发。

### 63.5 已知限制

- 宏区只有 10 个扇区、且是**全设备共享**的：档位之间也会抢位置（分配器已做复用，但极端情况下会占满）。
- **倾斜滚轮两格不可自定义**（见 63.3.5）。
- 板载配置可能缓存在鼠标闪存里：写完没反应就把鼠标底部开关拨一下（关机再开机）。

## 64. 滚轮倾斜手势 → 动作（主机侧）（2026-11-30 第五十七轮）

### 64.1 为什么是主机侧（板载那条路已被三次实测否定）

| 尝试 | 结果 |
|---|---|
| 倾斜槽写直设快捷键 `80 02 01 06` | 写入成功、读回成功、**按了没反应** |
| 倾斜槽写宏引用（`00 07 00 00`） | 写入成功、读回成功、**拨滚轮毫无反应**（横向滚动也没了） |
| 倾斜槽写「鼠标左键」（`80 01 00 01`） | 写入成功、读回成功、**拨滚轮毫无反应**（既没点击也没滚动） |

⇒ 固件对倾斜**根本不查档位里的动作槽**，它只有写死的「横向滚动」一种行为。
板载这条路上「左倾 = 复制」不存在。

另有一条独立结论：**写进板载的动作必须断电重开才生效**（配置在闪存，鼠标开机时才重新加载）。
之前多次「写了没反应」多数是这一条被忽略。

### 64.2 规格

1. **配置**：`StoredState.tiltLeftAction` / `tiltRightAction`（存 `ButtonAction` 的 rawValue）；
   `Preferences` 对应 `@Published`；**`ScrollConfigSnapshot` 必须包含这两个字段**
   —— `ScrollReapplyPolicy` 只在快照变化时才 `apply`，漏掉会导致「改了不生效、要重启」。
2. **判定**（纯逻辑 `TiltGesture.action(rawX:continuous:left:right:)`）：
   - 只认**非连续**设备（滚轮类），触控板横向滑动不算倾斜；
   - 水平量为 0（纯竖直滚动）不算；
   - `rawX < 0` = 向左拨，`rawX > 0` = 向右拨；
   - 该方向没配置动作 → 不触发。
3. **执行**：`ScrollEngine.handleWheel` 命中后调用 `ActionRunner.run(动作)` 并**吞掉这次水平滚动**
   （否则倾斜会同时产生横向滚动）。判定放在 `masterEnabled` 之前 → 关掉平滑滚动也照样可用。
4. **界面**：指针页「滚轮倾斜手势（主机侧）」区，两个下拉框（左/右），并写明
   「板载倾斜格不接受自定义动作」「方向反了就把两个下拉框对调」。
5. **兜底**：`bindings` 里仍可给按钮 4/5 绑复制/粘贴（主机侧执行），与板载宏互不冲突。

### 64.3 已知限制

- 需要 Smoose 在运行（这是主机侧执行的固有代价，与 G HUB 的 HID 过滤驱动同一性质）。
- 依赖 macOS 把倾斜投递为水平滚轮事件；某些驱动下倾斜可能被投递为别的形式。

## 65. 倾斜方向的符号约定（2026-11-30 第五十七轮续 · 用户实测发现反了）

### 65.1 事实

主机侧「滚轮倾斜手势」上线后，用户实测反馈：**复制和粘贴反了** ——
设成「左倾 = 复制、右倾 = 粘贴」时，拨左却出了粘贴。

按最初的实现（`rawX < 0` = 向左拨）推不出这个结果，除非**本机「向左拨」产生的是正的 `rawX`**。
按这个事实修正映射：**`rawX > 0` = 向左拨、`rawX < 0` = 向右拨**（与系统「自然滚动」方向一致）。

### 65.2 为什么要单独立一条断言

方向映射一旦被改反，用户看到的复制/粘贴又会颠倒，而且**功能看起来仍然「能用」**
（只是左右互换）—— 这种错误不会被「有没有触发」类的断言发现。
所以单独立一条钉住约定（H57n），并在纯逻辑函数上写明来源（本机实测）。

### 65.3 兜底

界面里仍然保留「如果方向和你习惯的相反，把两个下拉框对调即可」——
不同系统/驱动下倾斜投递的符号方向未必一致，用户可以自行对调，不必等我们发版。

## 66. 精简：死代码、已知不生效的入口、重复设备读取（2026-12-01 第五十八轮）

### 66.1 删掉的死代码

| 对象 | 为什么删 |
|---|---|
| `HIDPPOnboardAction.isKnown` | 定义了但**全项目零引用**（含测试）—— 纯死代码 |
| `HIDPPOnboardCatalog.shortcuts`（直设快捷键目录） | 真机实测本机固件**不执行**这类动作；界面入口一并撤掉 |
| `Probe/` 里 16 个一次性实验探针 | 实验已结束、结论已进 SPEC；工具链对它们零引用 |
| `dist/` 里 1.4.2–1.5.3 的 zip/json | 这些版本**线上 GitHub Release 都有**，本地是纯重复（省 ~11MB） |
| `docs/backups/` 里 5 个旧 .app | 只保留最近一个可回滚的（省 ~17MB） |

**为什么撤「直设快捷键」入口而不是留着**：它在界面上看起来完全可用（选了就写得进、读得回），
但本机按了没反应 —— 用户因此连续两轮以为「改复制/粘贴不成功」是 App 的 bug。
协议层仍然解析/编码 `80 02`（出厂档位里可能有这类值，必须原样保留），只是不再给入口。

### 66.2 重复设备读取

`OnboardProfilesView` 所在的罗技区原来是 `.onAppear { model.load() }`：
**每次切回指针页**都会重读目录扇区 + 5 个档位扇区 + 被引用的宏扇区，
每次都新开一轮 IOHID 会话。改成**只在没有数据时自动读**，强制重读用旁边那个按钮。

实测效果：连续两次进入指针页，footprint 只差 +0.3 MB（改之前每次都要重读一遍设备）。

### 66.3 内存实测（本机，同流程可比）

| 版本 | 滚动页基线 | 指针页 | 增量 |
|---|---|---|---|
| 1.5.4 | 39.0 MB | 56.7 MB | +17.7 MB |
| 1.5.5 | 40.7 MB | 57.7 MB | +17.0 MB |

⇒ **本轮精简没有降低这块常驻**：那 99 个菜单节点只在编辑器 sheet 打开时才生成，
而 ~17 MB 是**设置窗自身的视图树**。

### 66.4 但测出了第五十一轮修复的**真缺口**

第五十一轮的「关窗 60 秒后释放内容」第一次被端到端验证：`67.1 → 62.8 MB`，只回收 ~4 MB，
而开窗增量是 ~17 MB。**差的是 `NSWindow` 本体**（后备缓冲 + AppKit 窗口状态）一直挂在属性上。
⇒ 释放路径改为连窗口一起放掉（`contentView = nil` + `close()` + `settingsWindow = nil`），
下次打开走创建分支重建；`H50Wf` 钉住这条，防止退回半吊子版本。

⚠️ 已知代价：窗口位置/大小回到居中默认值（与拆内容一样会重置界面状态）。

### 66.5 测量方法上的坑（会误导结论，记下来）

- **launchd 任务里 AppleScript 不可用**（拿不到 Apple Events 权限），`count of windows` 返回空 →
  我一度以为「关窗了」其实窗还开着，测出的 +45 MB 是开着窗的数；
  而**沙箱 bash 里 AppleScript 可用**、`vmmap` 不可用，**launchd 里反之** →
  「关窗」和「测内存」必须分两个上下文做。
- 冷启动 12 秒内测（更新检查、HID 枚举还在跑）比 40 秒稳态测高一大截 → 前后对比必须**同流程**。

## 67. 产物 strip + 剩余死代码 + 关窗释放的真实回收量（2026-12-07 第五十九轮 · v1.5.6）

### 67.1 二进制 strip：−53%，但必须排在签名之前

`build.sh` 在 `cp Info.plist` 之后、`codesign` 之前插入 `/usr/bin/strip`：

| | Mach-O |
|---|---|
| strip 前 | 3,012,288 字节 |
| `strip -S`（只去调试段） | 3,012,288 —— **无变化**，说明产物里本来就没有 DWARF |
| `strip -x`（去本地符号） | 1,455,360 |
| `strip`（全剥） | **1,423,184**（−52.7%，采用） |

⚠️ **顺序是硬约束**：strip 改动 Mach-O，先签后 strip 直接得到无效签名（实测
`codesign -v` 报 `invalid Info.plist (plist or signature have been modified)`）。
`H58We` 用「strip 行号 < codesign 行号」钉住这个顺序。

签名身份不变（Apple Development，`TeamIdentifier=6U2DQJ6Z2N`），所以 TCC 辅助功能授权的
DR 不变 —— 部署后 `当前硬件 DPI` / 倾斜手势仍正常，不需要重新授权。

代价：崩溃日志里没有本地函数符号名（Swift 元数据在 `__TEXT`，类型名与栈地址仍在）。
需要符号化时拿未 strip 的本地构建产物对照。

### 67.2 又清掉的死代码

| 对象 | 判定依据 |
|---|---|
| `AppDelegate.ensureAnchorView()` / `mainScreenCenterView()` | popover 定位早就改成内联实现（`App.swift:478`），这两个函数全项目零引用 |
| `HIDPPOnboardProfile.defaultDPIIndex` / `shiftDPIIndex` | 界面只读 `reportRateIndex` 与 `dpiValues`，这两个下标访问器无人用 |
| `HIDPPDPICommand.swID` / `getSensorCount` | 与 `getFeature` 同为 0x08 的**同值重复常量**，两处都没用过 |

反手把「死常量」`featureID` 变成**唯一来源**：`LogitechHIDPP.swift` 里原来手写
`s.request(0x00, getFeature, [0x22, 0x01])`，改成由 `featureID` 推导两个字节 ——
消掉魔法数，特性 ID 以后只需改常量表一处（`H58Wg` 守卫）。

`H58Wf` 反向守卫：这几个名字**不许复活**。注意它先把源码的行注释剥掉再匹配 ——
说明性注释里会出现这些旧名字，拿原文匹配会把「写在注释里的历史」误判成复活（第一版就踩了）。

### 67.3 关窗释放：确实执行了，但回收量有限（实测数字）

同一流程（关窗基线 → 开指针页 → 关窗 → 等 60 秒定时器）：

| 步骤 | footprint |
|---|---|
| 关窗基线 | 39.4 MB |
| 开指针页 | 66.5 MB（peak 67.5 MB） |
| 关窗即刻（定时器未到） | 66.6 MB |
| **+70 秒（`close()` + `settingsWindow = nil` 已执行）** | **55.8 MB** |
| 第二轮循环：开 → 关窗 +75 秒 | 63.6 → **59.5 MB**（回收 4.1 MB） |

结论要诚实：**释放路径确实跑到了**（第一轮回收 10.7 MB），但 footprint **不会回到 39.4 MB 基线**——
macOS 的 malloc 把已释放的页留在 zone 里当脏页，`Physical footprint` 照算。
所以这轮改动的实际价值是**压住峰值 + 把可复用页还给分配器**（下次开窗直接复用，不再向上要），
而不是「关窗就掉回基线」。第二周期只回收 4.1 MB 也是同一原因（脏页已在 zone 里）。

### 67.4 环境坑：宿主 `/tmp` 会被周期清理

本轮起点就是**上一轮的 harness 日志全没了**（`/tmp/h*.log`、`/tmp/smoose_harness_*` 被系统清掉），
结果无法引用。所以从现在起：**harness 日志写仓库内 `logs/`（已 gitignore）**，
`TMPDIR` 也指到仓库内稳定目录 —— 之前 swiftc 报 `couldNotFindTmpDir` 会让**整段编译断言假红**。

顺带：`Scripts/` 与 `scripts/` 在大小写不敏感的 APFS 上是**同一个目录**（同 inode），
不是重复垃圾；磁盘上的真名是 `scripts/`，与全部 37 处引用一致。

## 68. 指针 event client 的生命周期：一次真机崩溃的定位（2026-12-07 第六十轮 · v1.5.7）

### 68.1 症状

`~/Library/Logs/DiagnosticReports/Retired/Smoose-2026-12-07-230053.ips`：

```
exception:  EXC_BREAKPOINT (SIGKILL)
asi:        BUG IN CLIENT OF LIBPLATFORM: os_unfair_lock is corrupt
thread 0 (main):
  _os_unfair_lock_corruption_abort
  _IOHIDEventSystemClientCopyPropertyForService
  IOHIDServiceClientCopyProperty
  <Smoose 三帧，因 strip 无符号>
  ViewBodyAccessor.updateBody(of:changed:)   ← 正在刷 SwiftUI 视图
```

`procLaunch 10:04:48 → captureTime 23:00:48`：**运行整整 13 小时后才崩**，所以不是启动期问题。
这是收集到的历史里**第一份** Smoose 崩溃报告 —— 新引入的回归。

### 68.2 根因

`PointerController.refresh(force:)` 原来是这样：

```swift
if force { hidClient = IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault) }
```

`hidClient` 一被替换，**旧 `IOHIDEventSystemClient` 当场 dealloc**；但 `devices: [MouseDevice]`
里存的是它的 `IOHIDServiceClient`（父对象死了，子对象还活着并被 `@Published` 持有）。
关键一环：**IOKit 的同步调用会泵 CFRunLoop**（thread 3 正停在 `IOHIDManager` 的
`IODispatchCalloutFromCFMessage` → `IOHIDDeviceRegisterInputValueCallback` 就是证据），
所以在旧父对象已释放、新枚举还没完成的那段时间里，视图刷新能重入并调
`IOHIDServiceClientCopyProperty(旧service, ...)` → 踩进已释放内存里的 `os_unfair_lock`
→ libplatform 判定锁损坏直接 abort。

「锁损坏」而不是死锁/双锁，正是**父对象内存已回收**的特征 —— 这也是为什么单纯加锁没用。

### 68.3 修法：旧 client **保活**，永不 dealloc

```swift
private var retiredClients: [IOHIDEventSystemClient] = []   // 上限 16
private func retireHIDClient() { retiredClients.append(hidClient); …trim… }

if force { retireHIDClient(); hidClient = IOHIDEventSystemClientCreateSimpleClient(…) }
```

保留父对象后，其内部锁内存始终有效：最坏只是读到重建前的旧值，不会崩。
代价可控：一次重建只留一个小对象 + 一个 mach port，上限 16 个；且能被引用的 service
只可能来自最近的枚举。

**没做的替代方案**（以及为什么）：
- 「重建前先 `devices = []`」——不崩了，但指针页每次自愈重建都会闪一下空列表；
- 「给所有访问加锁」——问题不是并发竞争，是**内存已释放**，加锁治不了；
- 「`hidClient` 改成永不重建」——第四十六轮前后就实测过旧 client 的 `SetProperty`
  会静默失效（写回显示成功、读回恒 0），必须能重建。

### 68.4 顺带修的两处

1. **`IOHIDEventSystemClientCreateSimpleClient` 在本 SDK 返回非 Optional** —— 我第一版写了
   `if let fresh = …`，直接编译失败（harness 是「警告即错误」，当场拦下）。
2. **`build.sh` 现在保留一份未 strip 的 `build/Smoose.unstripped`**：这次崩溃报告里属于
   我们自己的三帧全是「无符号」，定位调用点绕了远路。发布产物照旧 strip（−53%），符号化用副本。

### 68.5 守卫（可抓红已验证）

`H59_W`：`retiredClients.append(hidClient)` 在位、有上限、
且**重建那一行的前两行内必须有 `retireHIDClient()`**（把修复删掉 → 立刻红，已实测）。
锚点必须行首锚定：属性声明 `private var hidClient = IOHIDEventSystemClientCreate…`
含同样的子串，不锚会误报。

### 68.6 暴露的流程缺陷：推送清单漏文件

本轮核对发现 **远端 `Sources/PointerController.swift` 与本地不一致**（`build.sh` 也是）——
`scripts/github_api_push.py` 的 `FILES` 是手写清单，漏了这个文件，于是第四十六轮的改动
和这次的崩溃修复都只在本机、没在 GitHub。也就是说**照仓库克隆构建出的 App ≠ 线上安装包**。
⇒ 推送脚本加了自检：拉远端 tree 的 blob hash 与本地逐个比对，**把「不一致但不在 FILES 里」的文件直接打印出来**，
以后漏项会在推送时直接打印出来，而不是静默留在本地。

### 68.7 教训（写死在这里）

- **持有 IOKit 子对象时，别释放它的父对象。** `IOHIDServiceClient` / `IOHIDDevice` 这类
  子对象不保证 retain 父 client；一旦父对象 dealloc，后续调用不是报错而是**踩野内存**。
- **strip 会牺牲崩溃可读性**：发布可以 strip，但必须留未 strip 副本，否则崩溃报告里
  自己的帧全是 `?`。
- **手写文件清单一定会漏**：同步/发布脚本要能自检「还有什么是本地改了、远端没有的」。
- **删除列表要幂等**：对远端已不存在的路径发 `sha: null`，GitHub 会让整棵 tree 返回 **422**
  （第二次推送就因此失败）→ 先按远端 tree 过滤再提交。
- **重定向的 stdout 是块缓冲**：脚本跑一半时 `tail` 日志会看到 0 字节，这不是卡死；
  要么 `python3 -u`，要么等进程退出。

## 69. 开机自启静默启动（2026-12-08 第六十一轮 · v1.5.8）

### 69.1 需求与现状

用户只说了「开机启动」二字。实测现状：**开机启动早就开着** —— 系统登录项里有
`Smoose → /Applications/Smoose.app, Application`（App 自己用 `SMAppService.mainApp.register()` 注册，
偏好里 `launchAtLogin=True`）。真正的问题是副作用：

> 冷启动（`App.swift:openSettingsWindowOnLaunch`）**无条件**弹设置窗，
> 原注释写的是「登录时也弹窗是可接受的小代价」—— 那是当年为了保「双击桌面图标必须弹窗」做的取舍。
> 实测：`open /Applications/Smoose.app` 后窗口数 = 1。也就是说每次开机都会甩一个 900×450 的窗到用户脸上。

### 69.2 为什么不用 `NSApp.isActive` 判定

第四十轮试过：纯 AppKit 入口 + `LSUIElement` 下 `isActive` **恒 false**（App 从不自己 activate），
用它做门禁的结果是「窗口永远打不开」，比弹窗更糟。LaunchServices 层面也没有可靠信号区分
「登录项启动」与「双击启动」—— 两者最终都由 launchd 以 `application.<bundleid>.<serial>` 起进程。

### 69.3 采用的判据（两个可解释、可注入时间的代理信号）

```swift
LaunchPresentation.opensWindowOnLaunch(systemUptime:, secondsSinceUserQuit:)
  1. 距上次「用户从菜单点退出」< 600 秒        → 弹窗（这是他手动重开）
  2. 否则 systemUptime >= 180 秒               → 弹窗（开机很久之后启动 = 用户主动）
  3. 否则                                      → 静默（刚开机 = 登录项自启）
```

- `systemUptime` 是**距开机**秒数，不是距登录；留 180 秒余量给 FileVault / 慢启动。
  极端情况（在登录界面停很久再登录）会被误判成「用户主动启动」而弹窗 —— 可接受，
  因为**判错的代价只是多弹一个窗，且一次双击就能纠正**。
- `secondsSinceUserQuit` 只在**菜单里点「退出」**那一处写（`Views.swift` 的退出确认）。
  ⚠️ 绝不能写进 `applicationWillTerminate`：关机 / 注销也会触发它，
  那样每次开机都会被认成「用户刚退出又重开」→ 静默彻底失效。`H60Wd` 就是钉这条的。
- 时钟回拨会让时间差变负，判定里 `sinceQuit >= 0` 先排除（S29j/S29k）。

### 69.4 为什么这条改动是安全的

静默只影响**冷启动**那一次。App 已经在运行时，双击图标 / `open` 会送 `kAEReopen`（'rapp'），
由 `registerReopenEntry()` 处理并**无条件开窗** —— 这条路径不经过本判定。实测：

```
关窗后窗口数 = 0   →   open -g（等同双击）   →   窗口数 = 1
```

所以最坏情况（判定误判成自启而没弹窗）用户双击一次就能看到窗口，不会「装了却找不到设置」。
`H60We` 守住 reopen 监听不被误删。

### 69.5 验证

- `S29a–S29k`：十条纯逻辑断言（阈值两侧、手动重开优先、负时间差、独立 UserDefaults suite 不污染真实偏好）。
  其中 **S29h 第一版是我自己写错的**（断言 `systemUptime` 为负时应弹窗）—— `systemUptime` 不可能为负，
  那属于「给不会发生的场景加校验」，已删掉而不是给函数补防御。
- `H60_W` 六条接线守卫：判定真的用在冷启动、主动退出只在菜单退出处记、reopen 监听仍在、负值排除仍在。
- 全量 `PASS=130 FAIL=0`。

### 69.6 顺带

`HelpText.launchAtLogin` 补了一句：开机自启会静默进菜单栏，双击仍弹设置窗 ——
界面上的说明和真实行为对齐（这条文案原来只说「登录时自动启动」，用户没法预期会不会弹窗）。

## 70. 板载档位编辑补完：DPI 档位值 + 档位名字（2026-12-09 第六十二轮 · v1.5.9）

### 70.1 依据全部来自真机夹具，不靠公开资料

用户最初的诉求就是「编辑板载 G502 X 的设置」，第四十七轮只做了按键。DPI 与名字本来就存在
**同一个 255 字节扇区**里，本轮把它们变成可编辑。布局由设备读到的字节反推（`run_tests.sh` 的
`h46Hex` 夹具就是本机档位 1 的原文）：

| 偏移 | 内容 | 依据 |
|---|---|---|
| `raw[0]` | 报告率字节（出厂 = `0x01`） | 只有 1 个字节、跨档位取值相同 → **映射表没有依据，本版不提供编辑** |
| `raw[1..2]` | 默认 / Shift DPI 的**档位下标** | 同上，未使用 |
| `raw[3..13]` | 5 × **u16 小端** DPI | 解出 `[100, 1600, 0, 0, 0]`，与鼠标实际行为一致（未用的档位存 **0**，不是 0xFFFF） |
| `raw[32..]` / `raw[96..]` | 常规层 / G-Shift 层按键动作 | 第四十七轮已验证 |
| `raw[160..208]` | 档位名 **UTF-16LE + 0x0000 补齐** | 出厂 `PROFILE_NAME_DEFAULT` 后面全是 `00 00` |
| `raw[253..255]` | CRC-16/CCITT（大端） | 与设备存的值逐位相符（`0x99f4`） |

**读侧本来就是真机验证过的**（界面上显示的 `DPI：100 / 1600` 与鼠标实际档位一致），
所以偏移与字节序可信；写侧走第四十七轮那套「三步写 + 读回逐字节比对 + CRC」的已验证链路。

### 70.2 三条设计约束

1. **校验优先，且校验依据必须是设备能力**：`judgeDPI` 拿的是 `LogitechHIDPP.shared.dpiCapability`
   （0x2201 回报的 min/max/step）。**读不到能力就一律拒绝写入** —— 板载是写进闪存的，
   不像输入框可以撤销，不能拿猜的范围去写。步长不对时给出「最近可用值」（本机 `(v-100) % 50`）。
2. **输入框绑本地 @State，不直接绑草稿**：直接绑草稿的话，用户想打 `1600`，
   中间态 `1`、`16` 都低于下限 → 被弹回旧值，**根本没法输入**。
   现在是「合法就同步进草稿，非法只提示、不动输入框」。
3. **DPI / 名字必须计入「还没写进鼠标」**：`refreshPending` 原来只数按键差异，
   会把 2026-11-29 那个「改了却没写」的误会重演一遍。现在按槽位逐个比 DPI、名字整体比一次。
   `draftGeneration` 只在**草稿换来源**（切档位 / 重新读取 / 写回）时自增，
   界面据此重灌输入框 —— 监听草稿内容本身会把用户正在打的字覆盖掉。

`dpiValues` / `name` 两个 getter 改成复用 `dpiSlotCount` / `nameOffset` / `nameLength` 常量，
避免同一偏移写两遍（改了常量忘改 getter 是典型的不一致来源）。

### 70.3 验证状态（如实）

- **纯逻辑**：`H61a–H62k` 共 30 条，全部用真机夹具 —— 含「改一个 DPI 只能动 2 字节」、
  「改回来逐字节回到原样（含 CRC）」、名字区剩余必须填 0、越界与超 u16 拒绝、
  24 个 UTF-16 单位超上限、emoji 按代理对计 2 单位等。
- **接线**：`H61_W` 八条。全量 harness **PASS=131 FAIL=0**。
- ⚠️ **真机写入复核本轮没做完**：凌晨验证时鼠标已休眠（`readOverview()` 读不到，
  设备诊断确认接收器接口 `独占开=0` 可打开 → 是鼠标睡，不是句柄卡死）。
  已挂 25 分钟重试任务（`Probe/HIDPPOnboardDPIDiag.swift`：只在**未启用的档位 3** 上
  改 DPI 槽 0 + 名字 → 写入 → 读回复核 → 原样还原），下一次唤醒即自动落地。
  **在它跑通之前，DPI/名字的写入属于「编码有夹具依据、执行未实测」**，结论要等实测补记。
- 过程中自己造的一个坑：探针与 App 会**抢同一个接收器的独占句柄**，
  两个探针并发时 `manager open` 直接返回 `kIOReturnNotOpen` —— 表现为「读不到」，
  实际是争用。验证窗口内必须先停 App、且只跑一个探针。
