import SwiftUI
import UIKit
import MuseCore

/// AI group chat (phase 2): send one prompt to several signed-in accounts
/// through the existing side-chat text channel and compare replies side by
/// side. Every account answers in its own isolated side chat, so turns never
/// leak between accounts. All failures degrade per-card; one account failing
/// never affects the others or the main multi-account UI.
@MainActor
final class GroupChatSession: ObservableObject {

    enum CardStatus: String, Codable {
        case waiting
        case generating
        case done
        case failed
        case timeout

        var isTerminal: Bool { self == .done || self == .failed || self == .timeout }
    }

    enum Mode: String, Codable, CaseIterable {
        case parallel
        case relay
        case review
        case commander
    }

    struct ReplyCard: Identifiable {
        var id: UUID = UUID()
        let accountId: Int64
        var status: CardStatus = .waiting
        var text: String = ""
        var errorMessage: String?
        /// Role/round label, e.g. 接力第2棒 / 评审 / 指挥官·拆解. Empty in parallel mode.
        var roleLabel: String = ""
        /// Exact prompt sent for this card (retry resends this).
        var promptText: String = ""
        /// Highlight as the final answer (last relay leg, review, summary).
        var isFinal: Bool = false
        /// Internal phase tag for mode advancement: main/relay/review/decompose/subtask/summary.
        var phase: String = "main"
    }

    struct HistoryRecord: Identifiable, Codable {
        struct Reply: Codable {
            var accountId: Int64
            var accountName: String
            var status: CardStatus
            var text: String
            var errorMessage: String?
            var roleLabel: String?
            var isFinal: Bool?
        }
        var id: UUID = UUID()
        var date: Date = Date()
        var prompt: String
        var replies: [Reply]
        /// Optional so phase-2 history (no mode field) still decodes.
        var mode: Mode?
    }

    /// At most this many accounts generate at once; the rest queue in-sheet
    /// so we never wake every WebView simultaneously.
    static let maxConcurrent = 2
    static let perAccountTimeoutSeconds: UInt64 = 120
    private static let historyKey = "muse_group_chat_history_v1"
    private static let historyLimit = 20
    private static let historyTextLimit = 20_000

    @Published var selectedIds: Set<Int64> = []
    @Published var prompt: String = ""
    @Published var mode: Mode = .parallel
    /// Reviewer / commander account; nil means first selected.
    @Published var leadAccountId: Int64?
    @Published private(set) var cards: [ReplyCard] = []
    @Published private(set) var history: [HistoryRecord] = []
    @Published private(set) var isRunning: Bool = false
    @Published var copiedCardId: UUID?

    private weak var vm: LauncherViewModel?
    private var queue: [UUID] = []
    private var activeCount: Int = 0
    private var requestIds: [UUID: String] = [:]
    private var timeoutTasks: [UUID: Task<Void, Never>] = [:]
    private var lastPrompt: String = ""
    private var savedCurrentRound: Bool = true
    private var didInitialSelection: Bool = false
    // Mode state machine flags (reset each send).
    private var runMode: Mode = .parallel
    private var relayOrder: [Int64] = []
    private var relayIndex: Int = 0
    private var reviewStarted: Bool = false
    private var commanderStage: Int = 0 // 0 decompose, 1 subtasks, 2 summary, 3 done/fallback
    private var subtaskTitles: [String] = []

    static let maxSubtasks = 6
    static let promptSnippetLimit = 6_000

    func attach(vm: LauncherViewModel) {
        self.vm = vm
        if history.isEmpty {
            history = Self.loadHistory()
        }
        if !didInitialSelection {
            didInitialSelection = true
            selectedIds = Set(vm.accounts.filter { $0.logged }.map { $0.id })
        } else {
            // Drop selections for accounts that were deleted meanwhile.
            selectedIds = selectedIds.intersection(Set(vm.accounts.map { $0.id }))
        }
    }

    var canSend: Bool {
        guard let vm, !isRunning else { return false }
        let loggedSelected = vm.accounts.filter { $0.logged && selectedIds.contains($0.id) }
        return loggedSelected.count >= 2
            && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func toggleSelection(_ account: Account) {
        guard account.logged, !isRunning else { return }
        if selectedIds.contains(account.id) {
            selectedIds.remove(account.id)
        } else {
            selectedIds.insert(account.id)
        }
    }

    /// Selected signed-in accounts in account-list order.
    private var targets: [Int64] {
        guard let vm else { return [] }
        return vm.accounts.filter { $0.logged && selectedIds.contains($0.id) }.map { $0.id }
    }

    private var leadId: Int64? {
        if let leadAccountId, targets.contains(leadAccountId) { return leadAccountId }
        return targets.first
    }

    func send() {
        guard let vm, canSend else { return }
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let targets = self.targets
        guard targets.count >= 2 else { return }
        lastPrompt = text
        savedCurrentRound = false
        runMode = mode
        relayOrder = targets
        relayIndex = 0
        reviewStarted = false
        commanderStage = 0
        subtaskTitles = []
        let zh = vm.l10n.zh

        switch runMode {
        case .parallel:
            cards = targets.map { ReplyCard(accountId: $0, promptText: text) }
            queue = cards.map { $0.id }
        case .relay:
            cards = targets.enumerated().map { i, id in
                ReplyCard(
                    accountId: id,
                    roleLabel: zh ? "接力第\(i + 1)棒" : "Relay leg \(i + 1)",
                    promptText: i == 0 ? text : "",
                    isFinal: i == targets.count - 1,
                    phase: "relay"
                )
            }
            queue = cards.first.map { [$0.id] } ?? []
        case .review:
            cards = targets.map {
                ReplyCard(accountId: $0, roleLabel: zh ? "第一轮" : "Round 1", promptText: text, phase: "main")
            }
            queue = cards.map { $0.id }
        case .commander:
            guard let lead = leadId else { return }
            let card = ReplyCard(
                accountId: lead,
                roleLabel: zh ? "指挥官 · 拆解任务" : "Commander · Split task",
                promptText: Self.decomposePrompt(task: text, zh: zh),
                phase: "decompose"
            )
            cards = [card]
            queue = [card.id]
        }
        isRunning = true
        vm.pinGroupChatAccounts(targets)
        startNextIfPossible()
    }

    func retry(cardId: UUID) {
        guard let vm,
              let idx = cards.firstIndex(where: { $0.id == cardId }),
              cards[idx].status.isTerminal,
              !cards[idx].promptText.isEmpty,
              vm.accounts.contains(where: { $0.id == cards[idx].accountId && $0.logged }) else { return }
        cards[idx].status = .waiting
        cards[idx].text = ""
        cards[idx].errorMessage = nil
        savedCurrentRound = false
        if !queue.contains(cardId) {
            queue.insert(cardId, at: 0)
        }
        isRunning = true
        vm.pinGroupChatAccounts(cards.map { $0.accountId })
        startNextIfPossible()
    }

    func stopAll() {
        queue.removeAll()
        // Prevent mode advancement from spawning further rounds after stop.
        reviewStarted = true
        commanderStage = 3
        relayIndex = relayOrder.count
        for (cardId, requestId) in requestIds {
            timeoutTasks.removeValue(forKey: cardId)?.cancel()
            // Mark terminal first; the cancellation completion then sees a
            // terminal card in finishCard and ignores it.
            if let idx = cards.firstIndex(where: { $0.id == cardId }),
               !cards[idx].status.isTerminal {
                cards[idx].status = .failed
                cards[idx].errorMessage = vm?.l10n.zh == true ? "已停止" : "Stopped"
            }
            vm?.cancelGroupChatRequest(requestId)
        }
        requestIds.removeAll()
        activeCount = 0
        for idx in cards.indices where !cards[idx].status.isTerminal {
            cards[idx].status = .failed
            cards[idx].errorMessage = vm?.l10n.zh == true ? "已停止" : "Stopped"
        }
        finishRoundIfNeeded()
    }

    /// Called when the sheet disappears: never leave orphan requests running
    /// against accounts the user can no longer see.
    func teardown() {
        if isRunning {
            stopAll()
        }
        vm?.releaseGroupChatPins()
    }

    func loadHistoryRecord(_ record: HistoryRecord) {
        guard !isRunning else { return }
        lastPrompt = record.prompt
        prompt = record.prompt
        mode = record.mode ?? .parallel
        runMode = mode
        cards = record.replies.map {
            ReplyCard(
                accountId: $0.accountId,
                status: $0.status,
                text: $0.text,
                errorMessage: $0.errorMessage,
                roleLabel: $0.roleLabel ?? "",
                promptText: record.prompt,
                isFinal: $0.isFinal ?? false
            )
        }
        savedCurrentRound = true
    }

    func deleteHistoryRecord(_ record: HistoryRecord) {
        history.removeAll { $0.id == record.id }
        Self.saveHistory(history)
    }

    func clearHistory() {
        history.removeAll()
        Self.saveHistory(history)
    }

    func copyReply(_ card: ReplyCard) {
        guard !card.text.isEmpty else { return }
        UIPasteboard.general.string = card.text
        copiedCardId = card.id
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if self?.copiedCardId == card.id {
                self?.copiedCardId = nil
            }
        }
    }

    // MARK: - Scheduling

    private func startNextIfPossible() {
        while activeCount < Self.maxConcurrent, !queue.isEmpty {
            let cardId = queue.removeFirst()
            start(cardId: cardId)
        }
        finishRoundIfNeeded()
    }

    private func start(cardId: UUID) {
        guard let vm, let idx = cards.firstIndex(where: { $0.id == cardId }) else { return }
        if cards[idx].promptText.isEmpty {
            // Defensive: never leave a waiting card stuck with no prompt.
            cards[idx].status = .failed
            cards[idx].errorMessage = vm.l10n.zh ? "无可发送内容" : "Nothing to send"
            advanceMode(afterCardId: cardId)
            return
        }
        let accountId = cards[idx].accountId
        let promptText = cards[idx].promptText
        cards[idx].status = .generating
        cards[idx].text = ""
        cards[idx].errorMessage = nil
        activeCount += 1

        let requestId = vm.sendGroupChatMessage(
            accountId: accountId,
            prompt: promptText,
            onChunk: { [weak self] text in
                Task { @MainActor [weak self] in
                    guard let self,
                          let i = self.cards.firstIndex(where: { $0.id == cardId }),
                          self.cards[i].status == .generating,
                          !text.isEmpty else { return }
                    self.cards[i].text = text
                }
            },
            completion: { [weak self] result in
              Task { @MainActor [weak self] in
                guard let self else { return }
                switch result {
                case .success(let text):
                    self.finishCard(cardId: cardId, status: .done, text: text, errorMessage: nil)
                case .failure(let error):
                    let nsError = error as NSError
                    let code = (nsError.userInfo["code"] as? String) ?? ""
                    if code == "TIMEOUT" {
                        self.finishCard(cardId: cardId, status: .timeout, text: nil, errorMessage: nil)
                    } else if code == "CANCELLED" {
                        self.finishCard(cardId: cardId, status: .failed, text: nil, errorMessage: nil)
                    } else {
                        self.finishCard(
                            cardId: cardId,
                            status: .failed,
                            text: nil,
                            errorMessage: Self.friendlyError(code: code, fallback: nsError.localizedDescription, zh: vm.l10n.zh)
                        )
                    }
                }
              }
            }
        )
        requestIds[cardId] = requestId

        timeoutTasks[cardId]?.cancel()
        timeoutTasks[cardId] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.perAccountTimeoutSeconds * 1_000_000_000)
            guard !Task.isCancelled, let self,
                  let i = self.cards.firstIndex(where: { $0.id == cardId }),
                  self.cards[i].status == .generating else { return }
            self.cards[i].status = .timeout
            if let rid = self.requestIds.removeValue(forKey: cardId) {
                self.vm?.cancelGroupChatRequest(rid)
            }
            self.activeCount = max(0, self.activeCount - 1)
            self.advanceMode(afterCardId: cardId)
            self.startNextIfPossible()
        }
    }

    private func finishCard(cardId: UUID, status: CardStatus, text: String?, errorMessage: String?) {
        guard let idx = cards.firstIndex(where: { $0.id == cardId }),
              !cards[idx].status.isTerminal else { return }
        timeoutTasks.removeValue(forKey: cardId)?.cancel()
        requestIds.removeValue(forKey: cardId)
        if let text, !text.isEmpty {
            cards[idx].text = text
        }
        cards[idx].status = status
        cards[idx].errorMessage = errorMessage
        activeCount = max(0, activeCount - 1)
        advanceMode(afterCardId: cardId)
        startNextIfPossible()
    }

    // MARK: - Mode advancement (all defensive; failures degrade, never crash)

    private func advanceMode(afterCardId cardId: UUID) {
        guard isRunning, let vm else { return }
        let zh = vm.l10n.zh
        switch runMode {
        case .parallel:
            break
        case .relay:
            guard let idx = cards.firstIndex(where: { $0.id == cardId }),
                  cards[idx].phase == "relay",
                  idx == relayIndex else { return }
            // Build next leg from the latest successful answer so far.
            let next = relayIndex + 1
            relayIndex = next
            guard next < cards.count else { return }
            if cards[idx].status != .done {
                cards[idx].errorMessage = (cards[idx].errorMessage ?? "") + (zh ? "（已跳过）" : " (skipped)")
            }
            let previous = cards[..<next].last(where: { $0.status == .done && !$0.text.isEmpty })?.text
            cards[next].promptText = Self.relayPrompt(question: lastPrompt, previous: previous, zh: zh)
            if !queue.contains(cards[next].id) {
                queue.append(cards[next].id)
            }
        case .review:
            guard !reviewStarted,
                  cards.filter({ $0.phase == "main" }).allSatisfy({ $0.status.isTerminal }),
                  queue.isEmpty, activeCount == 0 else { return }
            reviewStarted = true
            let answers = cards.filter { $0.phase == "main" && $0.status == .done && !$0.text.isEmpty }
            guard !answers.isEmpty, let lead = leadId else { return }
            let named = answers.map { card in
                (name: vm.accounts.first(where: { $0.id == card.accountId })?.name ?? "?", text: card.text)
            }
            let card = ReplyCard(
                accountId: lead,
                roleLabel: zh ? "评审 · 综合结论" : "Reviewer · Synthesis",
                promptText: Self.reviewPrompt(question: lastPrompt, answers: named, zh: zh),
                isFinal: true,
                phase: "review"
            )
            cards.append(card)
            queue.append(card.id)
            vm.pinGroupChatAccounts([lead])
        case .commander:
            advanceCommander(zh: zh)
        }
    }

    private func advanceCommander(zh: Bool) {
        guard let vm, queue.isEmpty, activeCount == 0 else { return }
        if commanderStage == 0 {
            guard let decompose = cards.first(where: { $0.phase == "decompose" }),
                  decompose.status.isTerminal else { return }
            let subtasks = decompose.status == .done ? Self.parseSubtasks(decompose.text) : []
            if subtasks.isEmpty {
                // Degrade to parallel answers from the other accounts.
                commanderStage = 3
                decomposeNote(zh: zh)
                let others = targets.filter { $0 != decompose.accountId }
                let fallback = (others.isEmpty ? targets : others).map {
                    ReplyCard(accountId: $0, roleLabel: zh ? "并行回答" : "Parallel answer",
                              promptText: lastPrompt, phase: "main")
                }
                cards.append(contentsOf: fallback)
                queue.append(contentsOf: fallback.map { $0.id })
                return
            }
            commanderStage = 1
            subtaskTitles = subtasks
            let executors = targets.filter { $0 != decompose.accountId }
            let pool = executors.isEmpty ? targets : executors
            guard !pool.isEmpty else { commanderStage = 3; return }
            let subCards = subtasks.enumerated().map { i, title in
                ReplyCard(
                    accountId: pool[i % pool.count],
                    roleLabel: zh ? "执行者 · 子任务\(i + 1)" : "Executor · Subtask \(i + 1)",
                    promptText: Self.subtaskPrompt(task: lastPrompt, subtask: title, zh: zh),
                    phase: "subtask"
                )
            }
            cards.append(contentsOf: subCards)
            queue.append(contentsOf: subCards.map { $0.id })
            vm.pinGroupChatAccounts(pool)
        } else if commanderStage == 1 {
            let subs = cards.filter { $0.phase == "subtask" }
            guard !subs.isEmpty, subs.allSatisfy({ $0.status.isTerminal }) else { return }
            commanderStage = 2
            guard let lead = leadId else { commanderStage = 3; return }
            let results = subs.enumerated().map { i, card in
                (title: i < subtaskTitles.count ? subtaskTitles[i] : "\(i + 1)",
                 text: card.status == .done ? card.text : (zh ? "（执行失败）" : "(failed)"))
            }
            let card = ReplyCard(
                accountId: lead,
                roleLabel: zh ? "指挥官 · 汇总" : "Commander · Summary",
                promptText: Self.summaryPrompt(task: lastPrompt, results: results, zh: zh),
                isFinal: true,
                phase: "summary"
            )
            cards.append(card)
            queue.append(card.id)
            vm.pinGroupChatAccounts([lead])
        } else if commanderStage == 2 {
            if cards.first(where: { $0.phase == "summary" })?.status.isTerminal == true {
                commanderStage = 3
            }
        }
    }

    private func decomposeNote(zh: Bool) {
        guard let idx = cards.firstIndex(where: { $0.phase == "decompose" }) else { return }
        let note = zh ? "任务拆解解析失败，已降级为并行回答" : "Task split parsing failed; fell back to parallel"
        cards[idx].errorMessage = ((cards[idx].errorMessage ?? "") + " " + note)
            .trimmingCharacters(in: .whitespaces)
    }

    // MARK: - Prompt templates (bilingual, truncated snippets)

    private static func snippet(_ text: String) -> String {
        String(text.prefix(promptSnippetLimit))
    }

    static func relayPrompt(question: String, previous: String?, zh: Bool) -> String {
        guard let previous, !previous.isEmpty else { return question }
        return zh
            ? "问题：\(question)\n\n上一位参与者的回答：\n\(snippet(previous))\n\n请在此基础上补充、纠正并完善，给出更完整的最终回答，不要重复无关内容。"
            : "Question: \(question)\n\nPrevious participant's answer:\n\(snippet(previous))\n\nPlease build on it: add what's missing, fix errors, and give a more complete final answer."
    }

    static func reviewPrompt(question: String, answers: [(name: String, text: String)], zh: Bool) -> String {
        let body = answers.enumerated().map { i, a in
            zh ? "【回答\(i + 1) · \(a.name)】\n\(snippet(a.text))"
               : "[Answer \(i + 1) · \(a.name)]\n\(snippet(a.text))"
        }.joined(separator: "\n\n")
        return zh
            ? "问题：\(question)\n\n以下是多个参与者的回答：\n\n\(body)\n\n请评审这些回答：指出共识、分歧和明显错误，最后给出综合结论。"
            : "Question: \(question)\n\nAnswers from several participants:\n\n\(body)\n\nPlease review them: note consensus, disagreements and clear errors, then give a synthesized conclusion."
    }

    static func decomposePrompt(task: String, zh: Bool) -> String {
        zh
            ? "请把下面的任务拆解为最多\(maxSubtasks)个可独立执行的子任务。只输出编号列表，每行一条，格式如「1. 子任务」，不要输出其他内容。\n\n任务：\(task)"
            : "Split the task below into at most \(maxSubtasks) independently executable subtasks. Output only a numbered list, one per line like \"1. subtask\", nothing else.\n\nTask: \(task)"
    }

    static func subtaskPrompt(task: String, subtask: String, zh: Bool) -> String {
        zh
            ? "总任务：\(task)\n\n请只完成这个子任务并给出结果：\(subtask)"
            : "Overall task: \(task)\n\nComplete only this subtask and give the result: \(subtask)"
    }

    static func summaryPrompt(task: String, results: [(title: String, text: String)], zh: Bool) -> String {
        let body = results.enumerated().map { i, r in
            zh ? "【子任务\(i + 1)：\(r.title)】\n\(snippet(r.text))"
               : "[Subtask \(i + 1): \(r.title)]\n\(snippet(r.text))"
        }.joined(separator: "\n\n")
        return zh
            ? "总任务：\(task)\n\n各子任务结果：\n\n\(body)\n\n请汇总成最终交付结果，结构清晰，不要遗漏关键结论。"
            : "Overall task: \(task)\n\nSubtask results:\n\n\(body)\n\nSynthesize the final deliverable, clearly structured, without dropping key conclusions."
    }

    /// Defensive numbered-list parser: accepts "1." "1、" "1)" "- " lines,
    /// ignores prose, caps count and line length. Empty result = parse failed.
    static func parseSubtasks(_ text: String) -> [String] {
        var result: [String] = []
        for rawLine in text.components(separatedBy: .newlines) {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            // Strip markdown emphasis/bullets.
            line = line.replacingOccurrences(of: "**", with: "")
            var stripped: String?
            if line.hasPrefix("- ") || line.hasPrefix("• ") {
                stripped = String(line.dropFirst(2))
            } else {
                // Leading number followed by . 、 ) ： or :
                let digits = line.prefix(while: { $0.isNumber })
                if !digits.isEmpty, digits.count <= 2 {
                    let rest = line.dropFirst(digits.count)
                    if let first = rest.first, ".、)：:".contains(first) {
                        stripped = String(rest.dropFirst())
                    }
                }
            }
            guard let item = stripped?.trimmingCharacters(in: .whitespaces),
                  item.count >= 2, item.count <= 300 else { continue }
            result.append(item)
            if result.count >= maxSubtasks { break }
        }
        return result.count >= 2 ? result : []
    }

    private func finishRoundIfNeeded() {
        guard isRunning, queue.isEmpty, activeCount == 0,
              cards.allSatisfy({ $0.status.isTerminal }) else { return }
        isRunning = false
        vm?.releaseGroupChatPins()
        guard !savedCurrentRound, !cards.isEmpty else { return }
        savedCurrentRound = true
        let record = HistoryRecord(
            prompt: lastPrompt,
            replies: cards.map { card in
                HistoryRecord.Reply(
                    accountId: card.accountId,
                    accountName: vm?.accounts.first(where: { $0.id == card.accountId })?.name ?? "",
                    status: card.status,
                    text: String(card.text.prefix(Self.historyTextLimit)),
                    errorMessage: card.errorMessage,
                    roleLabel: card.roleLabel.isEmpty ? nil : card.roleLabel,
                    isFinal: card.isFinal ? true : nil
                )
            },
            mode: runMode
        )
        history.insert(record, at: 0)
        history = Array(history.prefix(Self.historyLimit))
        Self.saveHistory(history)
    }

    private static func friendlyError(code: String, fallback: String, zh: Bool) -> String {
        switch code {
        case "NOT_LOGGED_IN":
            return zh ? "该账号未登录，请先打开账号登录" : "Not signed in; open the account to sign in"
        case "COMPOSER_NOT_FOUND", "NOT_IN_SIDE_CHAT":
            return zh ? "没找到输入框，可打开该账号查看" : "Input box not found; open the account to check"
        case "NAV_TIMEOUT":
            return zh ? "页面加载超时，可打开该账号查看" : "Page load timed out; open the account to check"
        default:
            return fallback
        }
    }

    // MARK: - History persistence (local only, capped)

    private static func loadHistory() -> [HistoryRecord] {
        guard let data = UserDefaults.standard.data(forKey: historyKey),
              let records = try? JSONDecoder().decode([HistoryRecord].self, from: data) else {
            return []
        }
        return Array(records.prefix(historyLimit))
    }

    private static func saveHistory(_ records: [HistoryRecord]) {
        if let data = try? JSONEncoder().encode(Array(records.prefix(historyLimit))) {
            UserDefaults.standard.set(data, forKey: historyKey)
        }
    }
}

struct GroupChatSheet: View {
    @ObservedObject var vm: LauncherViewModel
    @StateObject private var session = GroupChatSession()
    @Environment(\.dismiss) private var dismiss
    @State private var showHistory: Bool = false

    private var palette: ThemePalette { vm.palette }
    private var l10n: L10n { vm.l10n }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(l10n.groupModeDesc(session.mode.rawValue))
                        .font(.caption)
                        .foregroundStyle(palette.textMuted)

                    modePicker
                    accountPicker
                    if session.mode == .review || session.mode == .commander {
                        leadPicker
                    }
                    composer

                    if !session.cards.isEmpty {
                        ForEach(session.cards) { card in
                            replyCard(card)
                        }
                    }

                    historySection

                    Text(l10n.groupChatFootnote)
                        .font(.caption2)
                        .foregroundStyle(palette.textDim)
                }
                .padding(16)
            }
            .background(palette.bg.ignoresSafeArea())
            .navigationTitle(l10n.groupChatTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(l10n.done) { dismiss() }
                }
            }
            .onAppear { session.attach(vm: vm) }
            .onDisappear { session.teardown() }
        }
    }

    private var modePicker: some View {
        Picker("", selection: $session.mode) {
            Text(l10n.groupModeParallel).tag(GroupChatSession.Mode.parallel)
            Text(l10n.groupModeRelay).tag(GroupChatSession.Mode.relay)
            Text(l10n.groupModeReview).tag(GroupChatSession.Mode.review)
            Text(l10n.groupModeCommander).tag(GroupChatSession.Mode.commander)
        }
        .pickerStyle(.segmented)
        .disabled(session.isRunning)
    }

    private var leadPicker: some View {
        HStack(spacing: 8) {
            Text(session.mode == .review ? l10n.groupReviewerLabel : l10n.groupCommanderLabel)
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.textMuted)
            Menu {
                ForEach(vm.accounts.filter { $0.logged && session.selectedIds.contains($0.id) }) { acct in
                    Button(acct.name) { session.leadAccountId = acct.id }
                }
            } label: {
                HStack(spacing: 4) {
                    Text(leadName)
                        .font(.caption.weight(.medium))
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption2)
                }
                .foregroundStyle(palette.blue)
            }
            .disabled(session.isRunning)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .museCard(palette, radius: 12)
    }

    private var leadName: String {
        let selected = vm.accounts.filter { $0.logged && session.selectedIds.contains($0.id) }
        if let id = session.leadAccountId,
           let acct = selected.first(where: { $0.id == id }) {
            return acct.name
        }
        return selected.first?.name ?? "—"
    }

    private var accountPicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(l10n.groupChatSelectAccounts)
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.textMuted)
            if vm.accounts.isEmpty {
                Text(l10n.emptyTitle)
                    .font(.subheadline)
                    .foregroundStyle(palette.textMuted)
            } else {
                ForEach(vm.accounts) { acct in
                    Button {
                        session.toggleSelection(acct)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: session.selectedIds.contains(acct.id) ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(acct.logged ? palette.blue : palette.dotOff)
                            AccountAvatarView(
                                account: acct,
                                avatarStore: vm.avatarStore,
                                palette: palette,
                                size: 30,
                                isActive: acct.id == vm.activeAccountId
                            )
                            Text(acct.name)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(palette.textPrimary)
                                .lineLimit(1)
                            Spacer()
                            Text(acct.logged ? l10n.loggedIn : l10n.notLoggedIn)
                                .font(.caption2)
                                .foregroundStyle(acct.logged ? palette.green : palette.deleteRed)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .opacity(acct.logged ? 1 : 0.55)
                    }
                    .buttonStyle(.plain)
                    .disabled(!acct.logged || session.isRunning)
                    .museCard(palette, radius: 12)
                }
            }
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextEditor(text: $session.prompt)
                .font(.subheadline)
                .foregroundStyle(palette.textPrimary)
                .scrollContentBackground(.hidden)
                .frame(minHeight: 72, maxHeight: 140)
                .padding(8)
                .background(palette.inputBg)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(palette.cardStroke, lineWidth: 0.8)
                )
                .disabled(session.isRunning)
                .accessibilityLabel(l10n.groupChatPromptPlaceholder)

            if session.prompt.isEmpty {
                Text(l10n.groupChatPromptPlaceholder)
                    .font(.caption2)
                    .foregroundStyle(palette.textDim)
            }

            HStack(spacing: 10) {
                if session.isRunning {
                    Button(role: .destructive) {
                        session.stopAll()
                    } label: {
                        Label(l10n.groupChatStop, systemImage: "stop.circle.fill")
                            .font(.subheadline.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Button {
                        session.send()
                    } label: {
                        Label(l10n.groupChatSend, systemImage: "paperplane.fill")
                            .font(.subheadline.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!session.canSend)
                    if !session.canSend,
                       !session.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(l10n.groupChatNeedTwo)
                            .font(.caption2)
                            .foregroundStyle(palette.warning)
                    }
                }
                Spacer()
            }
        }
    }

    private func replyCard(_ card: GroupChatSession.ReplyCard) -> some View {
        let acct = vm.accounts.first(where: { $0.id == card.accountId })
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                if let acct {
                    AccountAvatarView(
                        account: acct,
                        avatarStore: vm.avatarStore,
                        palette: palette,
                        size: 34,
                        isActive: acct.id == vm.activeAccountId
                    )
                }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(acct?.name ?? (l10n.zh ? "账号" : "Account"))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(palette.textPrimary)
                            .lineLimit(1)
                        if card.isFinal {
                            Text(l10n.groupFinalBadge)
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(palette.blue)
                                .clipShape(Capsule())
                        }
                    }
                    if !card.roleLabel.isEmpty {
                        Text(card.roleLabel)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(palette.blue)
                    }
                    statusLabel(card.status)
                }
                Spacer()
                if card.status == .generating || card.status == .waiting {
                    ProgressView()
                        .controlSize(.small)
                }
            }

            if !card.text.isEmpty {
                Text(card.text)
                    .font(.subheadline)
                    .foregroundStyle(palette.textPrimary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if card.status.isTerminal {
                Text(card.errorMessage ?? l10n.groupChatNoReplyYet)
                    .font(.caption)
                    .foregroundStyle(card.status == .failed ? palette.deleteRed : palette.textMuted)
            }

            if card.status.isTerminal, let error = card.errorMessage, !card.text.isEmpty {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(palette.warning)
            }

            HStack(spacing: 14) {
                if !card.text.isEmpty {
                    Button {
                        session.copyReply(card)
                    } label: {
                        Label(
                            session.copiedCardId == card.id ? l10n.copied : l10n.groupChatCopyReply,
                            systemImage: "doc.on.doc"
                        )
                        .font(.caption.weight(.medium))
                    }
                }
                if card.status == .failed || card.status == .timeout {
                    Button {
                        session.retry(cardId: card.id)
                    } label: {
                        Label(l10n.groupChatRetry, systemImage: "arrow.clockwise")
                            .font(.caption.weight(.medium))
                    }
                }
                Spacer()
                Button {
                    vm.selectAccount(id: card.accountId)
                    vm.isDrawerOpen = false
                    dismiss()
                } label: {
                    Label(l10n.groupChatOpenAccount, systemImage: "arrow.up.forward.app")
                        .font(.caption.weight(.medium))
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .museCard(palette)
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(card.isFinal ? palette.blue : Color.clear, lineWidth: 1.6)
        )
    }

    private func statusLabel(_ status: GroupChatSession.CardStatus) -> some View {
        let (text, color): (String, Color) = switch status {
        case .waiting: (l10n.groupChatWaiting, palette.textMuted)
        case .generating: (l10n.groupChatGenerating, palette.blue)
        case .done: (l10n.groupChatDone, palette.green)
        case .failed: (l10n.groupChatFailed, palette.deleteRed)
        case .timeout: (l10n.groupChatTimeout, palette.warning)
        }
        return HStack(spacing: 4) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(text)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(color)
        }
    }

    private var historySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.easeOut(duration: 0.2)) { showHistory.toggle() }
            } label: {
                HStack {
                    Label(l10n.groupChatHistory, systemImage: "clock.arrow.circlepath")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.textMuted)
                    Spacer()
                    Image(systemName: showHistory ? "chevron.up" : "chevron.down")
                        .font(.caption2)
                        .foregroundStyle(palette.textDim)
                }
            }
            .buttonStyle(.plain)

            if showHistory {
                if session.history.isEmpty {
                    Text(l10n.groupChatNoHistory)
                        .font(.caption)
                        .foregroundStyle(palette.textDim)
                } else {
                    ForEach(session.history) { record in
                        HStack(spacing: 8) {
                            Button {
                                session.loadHistoryRecord(record)
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(record.prompt)
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(palette.textPrimary)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)
                                    Text(historySubtitle(record))
                                        .font(.caption2)
                                        .foregroundStyle(palette.textDim)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(.plain)
                            .disabled(session.isRunning)

                            Button(role: .destructive) {
                                session.deleteHistoryRecord(record)
                            } label: {
                                Image(systemName: "trash")
                                    .font(.caption)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(10)
                        .museCard(palette, radius: 12)
                    }
                    Button(role: .destructive) {
                        session.clearHistory()
                    } label: {
                        Text(l10n.groupChatClearHistory)
                            .font(.caption.weight(.medium))
                    }
                }
            }
        }
    }

    private func historySubtitle(_ record: GroupChatSession.HistoryRecord) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: l10n.zh ? "zh_CN" : "en_US")
        formatter.dateFormat = l10n.zh ? "M月d日 HH:mm" : "MMM d, HH:mm"
        let done = record.replies.filter { $0.status == .done }.count
        let modeName: String = switch record.mode ?? .parallel {
        case .parallel: l10n.groupModeParallel
        case .relay: l10n.groupModeRelay
        case .review: l10n.groupModeReview
        case .commander: l10n.groupModeCommander
        }
        return "\(formatter.string(from: record.date)) · \(modeName) · \(done)/\(record.replies.count) \(l10n.groupChatDone)"
    }
}
