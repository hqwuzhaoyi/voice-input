# AGENTS.md

## 项目概览

`VoiceInput` 是基于 Swift 6（`SWIFT_STRICT_CONCURRENCY: complete`）与 SwiftUI 构建的原生 Apple 语音输入工程，由 [project.yml](project.yml) 通过 XcodeGen 统一管理以下原生 Target：

- **`VoiceInput`**（macOS 14.0+）：主应用、菜单栏弹窗与悬浮听写 HUD。
- **`VoiceInputiOS`**（iOS 17.0+）：iPhone 宿主应用、后台保活音频采集、Realtime WebSocket / HTTP 转写及 LLM 润色。
- **`VoiceInputKeyboard`**（iOS Keyboard Extension）：自定义语音输入法键盘（带 pre-edit 顶部草稿条与 ThinkPad TrackPoint 光标微调）。
- **`VoiceInputWidgets`**（iOS Widget Extension）：Live Activity 与锁屏/灵动岛语音状态控制。

## 常用构建与测试命令

```bash
# 重新生成 Xcode 工程（新增/移动源码文件后执行）
xcodegen generate

# macOS 单元测试
xcodebuild -project VoiceInput.xcodeproj -scheme VoiceInput -destination 'platform=macOS' test CODE_SIGNING_ALLOWED=NO

# iOS 模拟器单元测试（示例 UDID，按实际可用模拟器调整）
xcodebuild -project VoiceInput.xcodeproj -scheme VoiceInputiOS -destination 'platform=iOS Simulator,id=7F5E864C-162E-4D9B-884D-DF57A9A3C032' test CODE_SIGNING_ALLOWED=NO
```

---

## Project Skills（项目内技能声明）

本项目已在 `.agents/skills/`（并软链接至 `.claude/skills/`）安装以下适用于原生 **iOS / SwiftUI** 界面设计与体验评审的本地技能。涉及 UI/UX 设计、界面重构、交互审查、动效微调或可访问性排查时，按场景主动读取对应 `SKILL.md`：

| Skill | 路径 | 适用与触发场景 |
|---|---|---|
| `ui-ux-pro-max` | [`.agents/skills/ui-ux-pro-max/SKILL.md`](.agents/skills/ui-ux-pro-max/SKILL.md) | **iOS / SwiftUI 界面规划、组件架构与移动端 UX 规范查询**。使用本地检索脚本时**必须**指定 `--stack swiftui`（对应 [`.agents/skills/ui-ux-pro-max/data/stacks/swiftui.csv`](.agents/skills/ui-ux-pro-max/data/stacks/swiftui.csv)），忽略其中的 Web/CSS/GSAP/Tailwind 预设。 |
| `better-interface` | [`.agents/skills/better-interface/SKILL.md`](.agents/skills/better-interface/SKILL.md) | **完整界面或用户流程的跨维度审查编排器**。对页面或键盘全流程做系统性体检时调用，按「可访问性 → 布局 → 文案 → 排版 → 色彩 → 表面打磨 → 动效」顺序串联下方 7 个领域 skill 输出分级报告。 |
| `better-ui` | [`.agents/skills/better-ui/SKILL.md`](.agents/skills/better-ui/SKILL.md) | 打磨控件表面、同心圆角、光学对齐、边框发丝线、接地阴影以及图标状态清晰度。 |
| `better-motion` | [`.agents/skills/better-motion/SKILL.md`](.agents/skills/better-motion/SKILL.md) | 规划按压微缩放、弹簧交互、状态切换时序，并确保高频触发控件（如键盘按键）保持干脆零冗余动画。 |
| `better-colors` | [`.agents/skills/better-colors/SKILL.md`](.agents/skills/better-colors/SKILL.md) | 检查语义色 Token 命名、深浅色自适应与前景/背景对比度（如按键状态色、OLED HUD 文字对比）。 |
| `better-layout` | [`.agents/skills/better-layout/SKILL.md`](.agents/skills/better-layout/SKILL.md) | 优化信息分组间距、共享对齐基准、安全区适配、折叠/截断提示以及 Leading/Trailing 逻辑布局。 |
| `better-typography` | [`.agents/skills/better-typography/SKILL.md`](.agents/skills/better-typography/SKILL.md) | 调整 Dynamic Type / 系统字阶、行距、`monospacedDigit()` 等宽计时数字与长文本滚动/截断表现。 |
| `better-accessibility` | [`.agents/skills/better-accessibility/SKILL.md`](.agents/skills/better-accessibility/SKILL.md) | 验证触控热区（≥ 44×44pt）、VoiceOver 无障碍标签（`accessibilityLabel`）、光标焦点的语义反馈及减弱动态效果支持。 |
| `better-writing` | [`.agents/skills/better-writing/SKILL.md`](.agents/skills/better-writing/SKILL.md) | 精简按钮标注、报错提示与激活引导文案，保持简洁克制并给出明确恢复路径（避免无意义状态旁白）。 |

---

## iOS / SwiftUI 落地约束

1. **只取设计规则，严禁照搬 Web 实现**：`better-*` 与 `ui-ux-pro-max` 中凡涉及 CSS、Tailwind、DOM、ARIA 的表述，在落地时**必须全部翻译为原生 SwiftUI / UIKit 写法**（如 `@Observable`、`SF Symbols`、`ColorScheme`、`Spring`、`UIImpactFeedbackGenerator`、`accessibilityLabel`），绝不引入 Web 思维或非原生控件假象。
2. **Apple 哑光硬件材质（键盘与录音交互组件）**：
   - 使用纯粹哑光平涂、精密 `0.5pt` 发丝边框与 Apple 式 `1pt` 键帽底部接地阴影；
   - 禁止塑料感顶/底油光渐变、径向高光点、白色内描边光圈或霓虹外发光，也不在状态切换图标上叠加 `.blur(...)`。
3. **语音输入法 pre-edit 上屏工作流**：
   - `VoiceInputKeyboard` 的转写结果统一先进入键盘顶部 `KeyboardDraftBuffer` 预编辑草稿条，在键盘内完成 TrackPoint 光标微调、退格删改或续录后，再经回车/确认键一次性写入宿主 `UITextDocumentProxy`。
4. **iOS 26+ 紧凑滚动条边缘模糊抑制**：
   - 在顶部 `40pt` OLED 草稿/字幕条等紧凑容器内嵌套 SwiftUI `ScrollView` 时，必须在 `#available(iOS 26.0, *)` 下显式调用 `.scrollEdgeEffectHidden(true, for: .all)`，防止系统 Liquid Glass 默认边缘模糊遮挡文字内容。
