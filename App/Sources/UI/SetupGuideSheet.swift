import SwiftUI
import UIKit

/// First-run and sideloading help.
///
/// This intentionally contains no account names, proxy credentials, cookies,
/// or other secrets. The diagnostics text is safe to paste into an issue.
struct SetupGuideSheet: View {
    @ObservedObject var vm: LauncherViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var copiedDiagnostics = false

    private var l10n: L10n { vm.l10n }
    private var palette: ThemePalette { vm.palette }
    private var zh: Bool { l10n.zh }

    var body: some View {
        NavigationStack {
            List {
                guideSection(
                    title: zh ? "1. 添加并登录账号" : "1. Add and sign in to accounts",
                    systemImage: "person.crop.circle.badge.plus",
                    items: zh ? [
                        "每个账号都有独立的 Cookie 与网页存储容器；请在 muse.ai 页面内完成登录，不要把邮箱密码交给第三方应用。",
                        "账号独立代理留空时跟随系统 VPN；填写独立代理后，先测活通过再保存。",
                        "建议先登录一个账号确认可用，再逐个添加其他账号，避免混淆登录状态。"
                    ] : [
                        "Each account has isolated cookies and web storage. Sign in on the muse.ai page itself; never give your password to a third-party app.",
                        "Leave the per-account proxy empty to follow the system VPN, or test a custom proxy before saving it.",
                        "Sign in to one account first, confirm it works, then add the rest one by one."
                    ]
                )

                guideSection(
                    title: zh ? "2. 小火箭 + SideStore 续签" : "2. Shadowrocket + SideStore refresh",
                    systemImage: "arrow.triangle.2.circlepath",
                    items: zh ? [
                        "小火箭：开启「包含路由 10.7.0.1/32」，关闭「强制路由」和「包含所有网络」，修改后把小火箭总开关关掉再打开。",
                        "SideStore：Settings → Connection Config，关闭 Use Local VPN，Device IP 填 10.7.0.1，RemotePair Port 留空；保存后彻底退出并重开 SideStore。",
                        "续签时保持 Wi-Fi 与小火箭开启。SideStore 开启 Background Refresh，并可用快捷指令自动化每天运行 Refresh All Apps。",
                        "免费 Apple ID 同时最多 3 个侧载应用、签名有效期 7 天；过期应用只要还装着，也会占用名额。"
                    ] : [
                        "Shadowrocket: enable the included route 10.7.0.1/32, disable Force Routing and Include All Networks, then restart Shadowrocket's main switch.",
                        "SideStore: Settings → Connection Config, turn Use Local VPN off, set Device IP to 10.7.0.1, leave RemotePair Port empty, save, then fully quit and reopen SideStore.",
                        "Keep Wi-Fi and Shadowrocket on while refreshing. Enable SideStore Background Refresh, and optionally run Refresh All Apps daily from a Shortcuts automation.",
                        "A free Apple ID allows 3 sideloaded apps at once and each signature lasts 7 days. An expired app still uses a slot while installed."
                    ]
                )

                guideSection(
                    title: zh ? "3. AltLoad 说明" : "3. AltLoad notes",
                    systemImage: "wrench.and.screwdriver",
                    items: zh ? [
                        "AltLoad 可以自动续签，但续签时通常需要它自己的 WireGuard 回环隧道；它不一定识别小火箭的包含路由。",
                        "iOS 同时只能启用一个 VPN，开 WireGuard 隧道会顶掉小火箭。只需在安装或续签的几分钟临时开启，完成后切回小火箭。",
                        "如果 SideStore 已能稳定续签，可删除 AltLoad 腾出免费账号名额；a-Shell + altpair 可保留作救援通道。"
                    ] : [
                        "AltLoad can refresh automatically, but refreshing usually requires its own WireGuard loopback tunnel; it may not recognize Shadowrocket's included route.",
                        "iOS allows one active VPN at a time, so the WireGuard tunnel replaces Shadowrocket. Enable it only for the few minutes needed to install or refresh.",
                        "Once SideStore refresh is reliable, AltLoad can be removed to free a free-account slot. Keep a-Shell + altpair as a rescue path."
                    ]
                )

                guideSection(
                    title: zh ? "4. 常见问题排查" : "4. Troubleshooting",
                    systemImage: "stethoscope",
                    items: zh ? [
                        "SideStore 添加源失败：确认源地址完整，并更新到包含 iconURL 的最新源文件；仍失败时可先直接安装 IPA。",
                        "无法连接设备：检查 Wi-Fi、小火箭包含路由、SideStore Device IP，并彻底重启小火箭与 SideStore。",
                        "Apple 登录 503 或 anisette 报错：通常是节点或认证服务器问题，换节点/地区后重试，不要反复撤销证书。",
                        "证书上限：先确认当前应用由哪张证书签名，再撤销旧证书；撤销正在使用的证书会让对应应用打不开。"
                    ] : [
                        "If adding the SideStore source fails, verify the full source URL and use the latest source file containing iconURL; installing the IPA directly is a fallback.",
                        "If the device endpoint is unreachable, check Wi-Fi, Shadowrocket's included route, and SideStore's Device IP, then fully restart both apps.",
                        "Apple sign-in 503 or anisette errors are usually node/auth-server issues. Change node or region before revoking certificates.",
                        "For certificate limits, identify which certificate signs the current apps first. Revoking an in-use certificate makes those apps stop opening."
                    ]
                )

                Section(zh ? "安全诊断信息" : "Safe Diagnostics") {
                    Text(diagnosticsText)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(palette.textMuted)
                        .textSelection(.enabled)

                    Button {
                        UIPasteboard.general.string = diagnosticsText
                        copiedDiagnostics = true
                    } label: {
                        Label(
                            copiedDiagnostics
                                ? (zh ? "已复制" : "Copied")
                                : (zh ? "复制诊断信息" : "Copy Diagnostics"),
                            systemImage: copiedDiagnostics ? "checkmark.circle.fill" : "doc.on.doc"
                        )
                    }
                }
            }
            .navigationTitle(l10n.setupGuideTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(l10n.done) { dismiss() }
                }
            }
        }
    }

    private func guideSection(title: String, systemImage: String, items: [String]) -> some View {
        Section {
            ForEach(items, id: \.self) { item in
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "checkmark.circle")
                        .foregroundStyle(palette.blue)
                        .padding(.top, 2)
                    Text(item)
                        .font(.subheadline)
                        .foregroundStyle(palette.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 2)
            }
        } header: {
            Label(title, systemImage: systemImage)
        }
    }

    private var diagnosticsText: String {
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        let loggedCount = vm.accounts.filter(\.logged).count
        let proxyCount = vm.accounts.filter { !$0.proxy.isEmpty }.count
        return """
        Muse Launcher iOS v\(vm.currentAppVersion) (\(build))
        iOS \(UIDevice.current.systemVersion) · \(UIDevice.current.model)
        Accounts: \(vm.accounts.count) · Signed in: \(loggedCount) · Custom proxy: \(proxyCount)
        Language: \(vm.language.rawValue) · Dark mode: \(vm.isDarkMode)
        """
    }
}
