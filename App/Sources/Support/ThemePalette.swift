import SwiftUI

/// Color palette aligned 1:1 with Android `muse-launcher` light & dark themes.
struct ThemePalette {
    let isDark: Bool

    var bg: Color { isDark ? Color(hex: 0x0D0E11) : Color(hex: 0xF2F4F7) }
    var chatBg: Color { isDark ? Color(hex: 0x121316) : Color(hex: 0xFCFCFC) }
    var railBg: Color { isDark ? Color(hex: 0x0F1114) : Color(hex: 0xEFF1F5) }
    var drawerBg: Color { isDark ? Color(hex: 0x121419) : Color(hex: 0xF7F8FA) }
    var cardBg: Color { isDark ? Color(hex: 0x1D1F24) : Color(hex: 0xFFFFFF) }
    var textPrimary: Color { isDark ? Color(hex: 0xE9EBEE) : Color(hex: 0x17191E) }
    var textMuted: Color { isDark ? Color(hex: 0x8A9099) : Color(hex: 0x5F6672) }
    var textDim: Color { isDark ? Color(hex: 0x686E78) : Color(hex: 0x8C93A0) }
    var iconPrimary: Color { isDark ? Color(hex: 0xAEB4BD) : Color(hex: 0x4A515C) }
    var blue: Color { isDark ? Color(hex: 0x3D7FFF) : Color(hex: 0x2F7CF6) }
    var green: Color { isDark ? Color(hex: 0x34C759) : Color(hex: 0x28B44D) }
    var line: Color { isDark ? Color(hex: 0x23262D) : Color(hex: 0xDCE1E8) }
    var rowActive: Color { isDark ? Color(hex: 0x1B2740) : Color(hex: 0xE3EEFF) }
    var inputBg: Color { isDark ? Color(hex: 0x0F1114) : Color(hex: 0xFFFFFF) }
    var dotOff: Color { isDark ? Color(hex: 0x4A4F57) : Color(hex: 0xB8BFC9) }
    var tileBg: Color { isDark ? Color(hex: 0x252932) : Color(hex: 0xEBF1FA) }
    var deleteRed: Color { isDark ? Color(hex: 0xC93B44) : Color(hex: 0xD63B46) }
    var fabBg: Color { isDark ? Color(hex: 0x1A1F2A).opacity(0.94) : Color.white.opacity(0.96) }
    // Muse-style soft accents (phase 1 UI polish)
    var warning: Color { isDark ? Color(hex: 0xFF9F0A) : Color(hex: 0xE07B00) }
    var accentSoft: Color { blue.opacity(isDark ? 0.18 : 0.12) }
    var cardShadow: Color { Color.black.opacity(isDark ? 0.28 : 0.07) }
    var cardStroke: Color { line.opacity(isDark ? 0.7 : 0.55) }
}

extension View {
    /// Muse-style card: continuous rounded corners, hairline stroke, soft shadow.
    func museCard(_ palette: ThemePalette, radius: CGFloat = 16) -> some View {
        self
            .background(palette.cardBg)
            .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(palette.cardStroke, lineWidth: 0.8)
            )
            .shadow(color: palette.cardShadow, radius: 10, y: 3)
    }
}

extension Color {
    init(hex: UInt32, alpha: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: alpha)
    }
}

enum AppLanguage: String, CaseIterable, Identifiable {
    case system
    case zhHans = "zh-Hans"
    case en

    var id: String { rawValue }

    var isChinese: Bool {
        switch self {
        case .zhHans: return true
        case .en: return false
        case .system:
            let preferred = Locale.preferredLanguages.first ?? "en"
            return preferred.lowercased().hasPrefix("zh")
        }
    }

    var webAcceptLanguage: String {
        isChinese ? "zh-CN,zh;q=0.9,en;q=0.8" : "en-US,en;q=0.9"
    }
}

/// Instant live-switching bilingual copy (Simplified Chinese / English) without restarting the app.
struct L10n {
    let zh: Bool

    init(language: AppLanguage) {
        self.zh = language.isChinese
    }

    var appName: String { zh ? "Muse 登录器" : "Muse Launcher" }
    var accountsTitle: String { zh ? "账号列表" : "Accounts" }
    var searchPlaceholder: String { zh ? "按名称或标签搜索..." : "Search by name or tag..." }
    var addAccount: String { zh ? "添加账号" : "Add Account" }
    var addAccountSub: String { zh ? "新建独立隔离环境" : "New isolated profile" }
    var emptyTitle: String { zh ? "还没有账号" : "No accounts yet" }
    var emptySub: String { zh ? "点击下方按钮新建隔离环境并登录 muse.ai" : "Tap below to create an isolated profile for muse.ai" }
    var drawerFootnote: String { zh ? "每账号独立容器与代理 · 零上报" : "Isolated per-account container & proxy · Zero telemetry" }
    var globalSettings: String { zh ? "全局设置" : "Global Settings" }
    var backToMuse: String { zh ? "返回 Muse" : "Back to Muse" }
    var loggedIn: String { zh ? "已登录" : "Signed in" }
    var notLoggedIn: String { zh ? "未登录" : "Not signed in" }
    var proxyBadge: String { zh ? "独立代理" : "Proxy" }
    var deleteAccountTitle: String { zh ? "删除账号" : "Delete Account" }
    var deleteAccountMessage: String { zh ? "将永久清除该账号的所有隔离 Cookie 与本地数据，无法恢复。" : "This permanently erases all isolated cookies and local storage for this account." }
    var cancel: String { zh ? "取消" : "Cancel" }
    var delete: String { zh ? "删除" : "Delete" }
    var save: String { zh ? "保存" : "Save" }
    var done: String { zh ? "完成" : "Done" }
    var close: String { zh ? "关闭" : "Close" }

    // Account Config
    var accountConfigTitle: String { zh ? "账号配置" : "Account Settings" }
    var basicInfoSection: String { zh ? "基本资料" : "Profile" }
    var accountNameLabel: String { zh ? "账号名称" : "Account Name" }
    var avatarTextLabel: String { zh ? "文字头像（1-2字符或Emoji）" : "Text Avatar (1-2 chars or Emoji)" }
    var pickPhotoAvatar: String { zh ? "上传图片头像" : "Choose Image Avatar" }
    var clearPhotoAvatar: String { zh ? "清除图片头像" : "Remove Image Avatar" }
    var tagsLabel: String { zh ? "标签（逗号分隔）" : "Tags (comma separated)" }
    var proxySection: String { zh ? "独立代理（留空跟随系统 VPN）" : "Per-Account Proxy (empty = system VPN)" }
    var proxyPlaceholder: String { "http://user:pass@host:port / socks5://..." }
    var detectLocalProxy: String { zh ? "探测本机端口" : "Detect Local" }
    var testProxy: String { zh ? "测活" : "Test" }
    var testingProxy: String { zh ? "正在测活..." : "Testing..." }
    var proxyTestRequired: String { zh ? "修改代理后需测活通过才可保存" : "Proxy must pass health check before saving" }
    var shortcutSection: String { zh ? "快捷方式与深链接" : "Shortcuts & Deep Link" }
    var copyDeepLink: String { zh ? "复制直达链接（可用于快捷指令添加到主屏幕）" : "Copy Deep Link (use with Apple Shortcuts)" }
    var copied: String { zh ? "已复制" : "Copied" }

    // Global Settings
    var appearanceSection: String { zh ? "外观与语言" : "Appearance & Language" }
    var darkModeLabel: String { zh ? "夜间模式（与网页实时联动）" : "Dark Mode (synced with web)" }
    var languageLabel: String { zh ? "界面语言" : "Language" }
    var langSystem: String { zh ? "跟随系统" : "System" }
    var langZh: String { "简体中文" }
    var langEn: String { "English" }
    var keepAwakeSection: String { zh ? "前台运行" : "Foreground" }
    var keepAwakeLabel: String { zh ? "保持屏幕常亮（适合长任务监控）" : "Keep Screen Awake (for long tasks)" }
    var backupSection: String { zh ? "账号备份（兼容 Android 版 JSON）" : "Account Backup (Android JSON compatible)" }
    var includeProxyCreds: String { zh ? "导出包含代理账密（请妥善保管）" : "Include proxy credentials in export" }
    var exportBackup: String { zh ? "导出账号 JSON" : "Export Accounts JSON" }
    var importBackup: String { zh ? "导入账号 JSON" : "Import Accounts JSON" }
    var updateSection: String { zh ? "版本与更新" : "Version & Updates" }
    var checkUpdate: String { zh ? "检查 GitHub 新版本" : "Check GitHub Releases" }
    var upToDate: String { zh ? "已是最新版本" : "Up to date" }
    var openReleasePage: String { zh ? "打开 Release 页面下载 IPA" : "Open Release Page (.ipa)" }

    // Phase 2-4
    var autoApproveSection: String { zh ? "自动审批助手（iOS 前台模式）" : "Auto-Approve Assistant (iOS Foreground)" }
    var autoApproveOff: String { zh ? "L0 · 关闭" : "L0 · Off" }
    var autoApproveFg: String { zh ? "L1 · 仅当前页" : "L1 · Active Page" }
    var autoApproveMulti: String { zh ? "L2 · 应用内多账号同步" : "L2 · Multi-Account Sync" }
    var taskBoardLabel: String { zh ? "跨账号主任务面板（闲置零轮询）" : "Cross-Account Task Board (zero idle polling)" }
    var tasksTab: String { zh ? "任务" : "Tasks" }
    var clearAllTasks: String { zh ? "清空" : "Clear" }
    var noTasksEmpty: String { zh ? "暂无进行中或待审核任务" : "No active or pending review tasks" }
    var encryptedCredSection: String { zh ? "加密凭证迁移（兼容 Windows .musecred）" : "Encrypted Migration (Windows .musecred)" }
    var exportMuseCred: String { zh ? "导出 .musecred（含登录态）" : "Export .musecred (with sessions)" }
    var importMuseCred: String { zh ? "导入 .musecred" : "Import .musecred" }
    var setupGuideSection: String { zh ? "安装、续签与诊断" : "Setup, Refresh & Diagnostics" }
    var setupGuideTitle: String { zh ? "首次使用与续签指南" : "Setup & Refresh Guide" }
    var setupGuideSub: String { zh ? "小火箭、SideStore、AltLoad 与 7 天签名说明" : "Shadowrocket, SideStore, AltLoad, and 7-day signing" }
    var openAccountList: String { zh ? "打开账号列表" : "Open Accounts" }
    var closeAccountList: String { zh ? "关闭账号列表" : "Close Accounts" }
    var clearSearch: String { zh ? "清除搜索" : "Clear Search" }
    var editAccount: String { zh ? "编辑账号" : "Edit Account" }
    var mergedPoolsTitle: String { zh ? "合并工作组" : "Merged Workgroups" }
    var pluginsTitle: String { zh ? "扩展插件" : "Plugins" }
    var sharedSpaceTitle: String { zh ? "共享空间" : "Shared Space" }

    // Account health & notifications (phase 1)
    var healthTitle: String { zh ? "账号健康" : "Account Health" }
    var healthShortTitle: String { zh ? "健康" : "Health" }
    var healthGood: String { zh ? "正常" : "Healthy" }
    var healthAttention: String { zh ? "注意" : "Attention" }
    var healthBad: String { zh ? "失效" : "Action Needed" }
    var weeklyQuotaLabel: String { zh ? "周额用量" : "Weekly Quota" }
    var quotaExhaustedLabel: String { zh ? "周额已耗尽，等待重置或使用余额" : "Weekly quota exhausted; wait for reset or use balance" }
    var quotaUnknownLabel: String { zh ? "额度未检测（打开该账号后自动探测）" : "Quota not checked yet (open the account to probe)" }
    var quotaUnknownShort: String { zh ? "额度未检测" : "Quota not checked" }
    var platformBadge: String { zh ? "Muse · 网页" : "Muse · Web" }
    var openConversationHint: String { zh ? "点击打开会话" : "Tap to open" }
    var copySelection: String { zh ? "复制选中文字" : "Copy Selection" }
    var proxyConfiguredLabel: String { zh ? "独立代理已配置" : "Per-account proxy configured" }
    var proxySystemLabel: String { zh ? "跟随系统网络 / VPN" : "Following system network / VPN" }
    var healthFootnote: String { zh ? "点任意账号卡片即可切换到该账号。额度打开账号后自动探测，未检测时不显示。" : "Tap a card to switch to that account. Quota is probed after opening an account and hidden until checked." }
    var notificationsSection: String { zh ? "账号通知" : "Account Notifications" }
    var notificationsLabel: String { zh ? "登录失效 / 额度 / 任务提醒" : "Login, quota & task alerts" }
    var notificationsSub: String { zh ? "标注账号名，点击通知直达该账号" : "Labeled by account; tap to open that account" }
    var notificationPermissionButton: String { zh ? "开启通知权限" : "Enable Notification Permission" }
    var notificationPermissionDenied: String { zh ? "通知权限已被拒绝，请到系统设置里开启" : "Notification permission denied; enable it in iOS Settings" }
    var notificationTestButton: String { zh ? "发送测试通知" : "Send Test Notification" }
    var openHealthButton: String { zh ? "查看账号健康" : "View Account Health" }

    // AI group chat (phase 2)
    var groupChatTitle: String { zh ? "AI 群聊" : "AI Group Chat" }
    var groupChatShortTitle: String { zh ? "群聊" : "Group" }
    var groupChatSub: String { zh ? "同一问题同时问多个账号，并排对比回复" : "Ask several accounts at once and compare replies" }
    var groupChatSelectAccounts: String { zh ? "选择账号（至少 2 个已登录）" : "Select accounts (at least 2 signed in)" }
    var groupChatPromptPlaceholder: String { zh ? "输入要群发的问题…" : "Type a question for all selected accounts…" }
    var groupChatSend: String { zh ? "群发" : "Send to All" }
    var groupChatStop: String { zh ? "停止" : "Stop" }
    var groupChatWaiting: String { zh ? "等待中" : "Waiting" }
    var groupChatGenerating: String { zh ? "生成中" : "Generating" }
    var groupChatDone: String { zh ? "完成" : "Done" }
    var groupChatFailed: String { zh ? "失败" : "Failed" }
    var groupChatTimeout: String { zh ? "超时" : "Timed Out" }
    var groupChatRetry: String { zh ? "重试" : "Retry" }
    var groupChatCopyReply: String { zh ? "复制回复" : "Copy Reply" }
    var groupChatOpenAccount: String { zh ? "打开账号" : "Open Account" }
    var groupChatNoReplyYet: String { zh ? "还没有回复，可打开该账号查看" : "No reply captured yet; open the account to check" }
    var groupChatNeedTwo: String { zh ? "至少选择 2 个已登录账号" : "Select at least 2 signed-in accounts" }
    var groupChatHistory: String { zh ? "历史记录" : "History" }
    var groupChatNoHistory: String { zh ? "暂无群聊记录" : "No group chat history yet" }
    var groupChatClearHistory: String { zh ? "清空历史" : "Clear History" }
    var groupChatFootnote: String { zh ? "每个账号在独立旁聊中回答，互不影响；最多同时运行 2 个，单个超时 120 秒。" : "Each account answers in its own side chat. Up to 2 run at once; each times out after 120s." }

    // AI group chat modes (phase 3)
    var groupModeParallel: String { zh ? "并行" : "Parallel" }
    var groupModeRelay: String { zh ? "接力" : "Relay" }
    var groupModeReview: String { zh ? "评审" : "Review" }
    var groupModeCommander: String { zh ? "指挥官" : "Commander" }
    func groupModeDesc(_ mode: String) -> String {
        switch mode {
        case "relay": return zh ? "账号按顺序接力，后一个补充完善前一个的回答" : "Accounts take turns; each improves the previous answer"
        case "review": return zh ? "全部账号先回答，再由评审账号综合结论" : "All accounts answer, then a reviewer synthesizes"
        case "commander": return zh ? "指挥官拆解任务，分发执行后汇总" : "Commander splits the task, others execute, then summary"
        default: return zh ? "同一问题同时问多个账号，并排对比回复" : "Ask several accounts at once and compare replies"
        }
    }
    var groupReviewerLabel: String { zh ? "评审账号" : "Reviewer" }
    var groupCommanderLabel: String { zh ? "指挥官账号" : "Commander" }
    var groupFinalBadge: String { zh ? "最终" : "Final" }
    var groupSkippedNote: String { zh ? "该棒失败，已跳过继续接力" : "This leg failed; skipped and relay continued" }
    var groupParseFailedNote: String { zh ? "任务拆解解析失败，已降级为并行回答" : "Task split parsing failed; fell back to parallel answers" }
    var groupReviewFailedNote: String { zh ? "评审失败，仅显示第一轮回答" : "Review failed; showing first-round answers only" }
}
