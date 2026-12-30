import SwiftUI
import MuseCore

/// Per-account health summary derived from existing signals only:
/// login cookie state, merged-pool quota stats, and proxy configuration.
/// Missing data degrades to "unknown / not checked" instead of guessing.
struct AccountHealth: Identifiable {
    enum Level: Int {
        case good = 0
        case attention = 1
        case bad = 2
    }

    let account: Account
    let quota: MergedPoolStore.PoolMemberStats?
    let level: Level

    var id: Int64 { account.id }

    var hasProxy: Bool { !account.proxy.trimmingCharacters(in: .whitespaces).isEmpty }

    var weeklyPercentUsed: Int? {
        guard let quota, quota.weeklyPercentUsed >= 0 else { return nil }
        return min(100, quota.weeklyPercentUsed)
    }

    var isQuotaExhausted: Bool {
        guard let quota else { return false }
        return MergedPoolStore.isWeeklyExhausted(quota, nowMs: Int64(Date().timeIntervalSince1970 * 1000))
    }

    var resetDate: Date? {
        guard let quota, quota.weeklyResetAtMs > 0 else { return nil }
        return Date(timeIntervalSince1970: Double(quota.weeklyResetAtMs) / 1000)
    }

    static func evaluate(account: Account, quota: MergedPoolStore.PoolMemberStats?) -> AccountHealth {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let level: Level
        if !account.logged {
            level = .bad
        } else if let quota, MergedPoolStore.isWeeklyExhausted(quota, nowMs: nowMs) {
            level = quota.topupBalance > 0 ? .attention : .bad
        } else if let quota, quota.weeklyPercentUsed >= 85 {
            level = .attention
        } else {
            level = .good
        }
        return AccountHealth(account: account, quota: quota, level: level)
    }
}

/// Compact weekly-quota progress bar. Renders nothing when quota data is unknown,
/// so account rows stay clean for accounts outside merged workgroups.
struct QuotaBarView: View {
    let percentUsed: Int
    let resetDate: Date?
    let palette: ThemePalette
    let zh: Bool
    var compact: Bool = false

    private var barColor: Color {
        if percentUsed >= 100 { return palette.deleteRed }
        if percentUsed >= 85 { return palette.warning }
        return palette.green
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(palette.line.opacity(0.55))
                        Capsule()
                            .fill(barColor)
                            .frame(width: max(4, geo.size.width * CGFloat(min(100, max(0, percentUsed))) / 100))
                    }
                }
                .frame(height: compact ? 4 : 6)

                Text("\(percentUsed)%")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(barColor)
            }
            if !compact, let resetDate {
                Text(resetText(resetDate))
                    .font(.caption2)
                    .foregroundStyle(palette.textDim)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(zh ? "周额已用 \(percentUsed)%" : "Weekly quota \(percentUsed)% used")
    }

    private func resetText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: zh ? "zh_CN" : "en_US")
        formatter.dateFormat = zh ? "M月d日 HH:mm 重置" : "Resets MMM d, HH:mm"
        return formatter.string(from: date)
    }
}

struct AccountHealthSheet: View {
    @ObservedObject var vm: LauncherViewModel
    @Environment(\.dismiss) private var dismiss

    private var palette: ThemePalette { vm.palette }
    private var l10n: L10n { vm.l10n }

    private var healthList: [AccountHealth] {
        vm.accounts.map { AccountHealth.evaluate(account: $0, quota: vm.quotaStats(for: $0.id)) }
            .sorted { $0.level.rawValue > $1.level.rawValue }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    summaryCard
                    if healthList.isEmpty {
                        Text(l10n.emptyTitle)
                            .font(.subheadline)
                            .foregroundStyle(palette.textMuted)
                            .padding(.top, 32)
                    } else {
                        ForEach(healthList) { health in
                            healthCard(health)
                        }
                    }
                    Text(l10n.healthFootnote)
                        .font(.caption2)
                        .foregroundStyle(palette.textDim)
                        .multilineTextAlignment(.center)
                        .padding(.top, 4)
                }
                .padding(16)
            }
            .background(palette.bg.ignoresSafeArea())
            .onAppear { vm.probeMissingQuotas() }
            .navigationTitle(l10n.healthTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(l10n.done) { dismiss() }
                }
            }
        }
    }

    private var summaryCard: some View {
        let list = healthList
        let good = list.filter { $0.level == .good }.count
        let attention = list.filter { $0.level == .attention }.count
        let bad = list.filter { $0.level == .bad }.count
        return HStack(spacing: 0) {
            summaryCell(count: good, label: l10n.healthGood, color: palette.green)
            summaryCell(count: attention, label: l10n.healthAttention, color: palette.warning)
            summaryCell(count: bad, label: l10n.healthBad, color: palette.deleteRed)
        }
        .padding(.vertical, 14)
        .museCard(palette)
    }

    private func summaryCell(count: Int, label: String, color: Color) -> some View {
        VStack(spacing: 3) {
            Text("\(count)")
                .font(.title3.weight(.bold).monospacedDigit())
                .foregroundStyle(color)
            Text(label)
                .font(.caption2)
                .foregroundStyle(palette.textMuted)
        }
        .frame(maxWidth: .infinity)
    }

    private func healthCard(_ health: AccountHealth) -> some View {
        let acct = health.account
        return Button {
            vm.selectAccount(id: acct.id)
            vm.isDrawerOpen = false
            dismiss()
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    AccountAvatarView(
                        account: acct,
                        avatarStore: vm.avatarStore,
                        palette: palette,
                        size: 38,
                        isActive: acct.id == vm.activeAccountId
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        Text(acct.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(palette.textPrimary)
                            .lineLimit(1)
                        Text(acct.logged ? l10n.loggedIn : l10n.notLoggedIn)
                            .font(.caption2)
                            .foregroundStyle(acct.logged ? palette.green : palette.deleteRed)
                    }
                    Spacer()
                    levelBadge(health.level)
                }

                if let percent = health.weeklyPercentUsed {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(l10n.weeklyQuotaLabel)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(palette.textMuted)
                        QuotaBarView(
                            percentUsed: percent,
                            resetDate: health.resetDate,
                            palette: palette,
                            zh: l10n.zh
                        )
                        if health.isQuotaExhausted {
                            Text(l10n.quotaExhaustedLabel)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(palette.deleteRed)
                        }
                    }
                } else {
                    infoRow(icon: "gauge.with.needle", text: l10n.quotaUnknownLabel)
                }

                infoRow(
                    icon: "stethoscope",
                    text: (l10n.zh ? "额度探测: " : "Quota probe: ")
                        + (vm.quotaDiagByAccount[acct.id] ?? (l10n.zh ? "未触发" : "not triggered"))
                )
                infoRow(
                    icon: health.hasProxy ? "network" : "wifi",
                    text: health.hasProxy ? l10n.proxyConfiguredLabel : l10n.proxySystemLabel
                )
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .museCard(palette)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(acct.name), \(levelText(health.level))")
    }

    private func infoRow(icon: String, text: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.caption2)
                .foregroundStyle(palette.textDim)
            Text(text)
                .font(.caption2)
                .foregroundStyle(palette.textMuted)
        }
    }

    private func levelText(_ level: AccountHealth.Level) -> String {
        switch level {
        case .good: return l10n.healthGood
        case .attention: return l10n.healthAttention
        case .bad: return l10n.healthBad
        }
    }

    private func levelBadge(_ level: AccountHealth.Level) -> some View {
        let color: Color = level == .good ? palette.green : (level == .attention ? palette.warning : palette.deleteRed)
        return HStack(spacing: 4) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(levelText(level))
                .font(.caption2.weight(.semibold))
                .foregroundStyle(color)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(color.opacity(0.13))
        .clipShape(Capsule())
    }
}
