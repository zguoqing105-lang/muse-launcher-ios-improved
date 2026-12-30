import SwiftUI
import WebKit
import MuseCore

@MainActor
final class LauncherViewModel: ObservableObject {

    static let shared = LauncherViewModel()

    private static let keyDarkMode = "muse_dark_mode"
    private static let keyLanguage = "muse_app_language"
    private static let keyKeepAwake = "muse_keep_awake"
    private static let keyAutoApprove = "muse_auto_approve_level"
    private static let keyTaskBoardEnabled = "muse_task_board_enabled"
    private static let keyNotificationsEnabled = "muse_notifications_enabled"
    private static let keyQuotaByAccount = "muse_quota_by_account_v1"
    private static let keyQuotaDiagByAccount = "muse_quota_diag_by_account_v1"

    let store: AccountsStore
    let webPool: WebViewPoolManager
    let avatarStore: AvatarStore
    let taskBoard: TaskBoardStore
    let mergedPoolStore: MergedPoolStore
    let pluginManager: PluginManager
    let sharedSpaceStore: SharedSpaceStore
    let workflowEngine = WorkflowEngine()
    let textChannelRouter = MuseTextChannelRouter()

    private struct TextChannelCallback {
        let onChunk: (String) -> Void
        let completion: (Result<String, Error>) -> Void
    }
    private var textChannelCallbacks: [String: TextChannelCallback] = [:]
    private var pendingFuelNavAccountIds: Set<Int64> = []
    private var fuelNavWatchdogs: [Int64: Task<Void, Never>] = [:]

    @Published var accounts: [Account] = []
    @Published var activeAccountId: Int64 = 0
    @Published var activeWebView: WKWebView?
    @Published var isDarkMode: Bool
    @Published var language: AppLanguage
    @Published var keepScreenAwake: Bool
    @Published var autoApproveLevel: AutoApproveLevel
    @Published var taskBoardEnabled: Bool
    @Published var notificationsEnabled: Bool
    @Published var isHealthSheetPresented: Bool = false
    @Published var isGroupChatPresented: Bool = false
    /// Accounts currently sending a group-chat turn; pool auto-handoff is
    /// suppressed for these so a quota signal cannot switch accounts mid-send.
    private(set) var groupChatAccountIds: Set<Int64> = []
    @Published var taskSnapshot: TaskBoardStore.Snapshot = TaskBoardStore.Snapshot(tasks: [], runningCount: 0, needsReviewCount: 0, completedCount: 0)
    @Published var mergedPools: [MergedPoolStore.MergedAccountPool] = []
    @Published var pendingBalanceApprovalPool: MergedPoolStore.MergedAccountPool?
    @Published var installedPlugins: [PluginManager.InstalledPlugin] = []
    @Published var sharedWorkspaces: [SharedSpaceStore.WorkspaceManifest] = []
    @Published var isMergedPoolSheetPresented: Bool = false
    @Published var isPluginsSheetPresented: Bool = false
    @Published var isSharedSpaceSheetPresented: Bool = false
    @Published var activePluginController: PluginSandboxController?
    @Published var activePluginTitle: String = ""
    @Published var isFullscreen: Bool = false
    @Published var isDrawerOpen: Bool = false
    @Published var searchQuery: String = ""
    @Published var loadProgress: Double = 0
    @Published var isShowingExternalPage: Bool = false
    @Published var activePopupWebView: WKWebView?
    @Published var activeDownload: ActiveDownloadState?
    @Published var editingAccount: Account?
    @Published var isGlobalSettingsPresented: Bool = false
    @Published var latestRelease: AppReleaseInfo?
    @Published var isCheckingUpdate: Bool = false
    @Published var updateMessage: String?
    /// Per-account quota from active/passive probing (ordinary accounts included).
    @Published var quotaByAccount: [Int64: MergedPoolStore.PoolMemberStats] = [:]
    /// Last quota-probe diagnostic stage per account (shown in health sheet).
    @Published var quotaDiagByAccount: [Int64: String] = [:]
    /// Currently selected web text on the active account (copy-button fallback).
    @Published var selectedWebText: String = ""
    @Published var copyToastVisible: Bool = false
    private var lastQuotaProbeAt: [Int64: Date] = [:]
    private var quotaProbeInFlight: Set<Int64> = []
    private var quotaRefreshTask: Task<Void, Never>?

    var palette: ThemePalette { ThemePalette(isDark: isDarkMode) }
    var l10n: L10n { L10n(language: language) }

    var filteredAccounts: [Account] {
        accounts.filter { $0.matches(query: searchQuery) }
    }

    var activeAccount: Account? {
        accounts.first { $0.id == activeAccountId }
    }

    var currentAppVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"
    }

    private var downloadDismissTask: Task<Void, Never>?

    init() {
        let kv = UserDefaultsKeyValueStore()
        let secrets = KeychainSecretStore()
        self.store = AccountsStore(kv: kv, secrets: secrets)
        self.webPool = WebViewPoolManager(secretStore: secrets)
        self.avatarStore = AvatarStore()
        self.taskBoard = TaskBoardStore()

        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("MuseLauncher", isDirectory: true)
        self.mergedPoolStore = MergedPoolStore(rootDirectory: appSupport.appendingPathComponent("MergedPools", isDirectory: true))
        self.pluginManager = PluginManager(baseDir: appSupport)
        self.sharedSpaceStore = SharedSpaceStore(rootDirectory: appSupport.appendingPathComponent("SharedSpaces", isDirectory: true))

        let defaults = UserDefaults.standard
        if defaults.object(forKey: Self.keyDarkMode) == nil {
            self.isDarkMode = true
        } else {
            self.isDarkMode = defaults.bool(forKey: Self.keyDarkMode)
        }
        let savedLang = defaults.string(forKey: Self.keyLanguage) ?? AppLanguage.system.rawValue
        self.language = AppLanguage(rawValue: savedLang) ?? .system
        self.keepScreenAwake = defaults.bool(forKey: Self.keyKeepAwake)
        self.autoApproveLevel = AutoApproveLevel.clamped(defaults.integer(forKey: Self.keyAutoApprove))
        self.taskBoardEnabled = defaults.bool(forKey: Self.keyTaskBoardEnabled)
        // Default ON; permission itself is only requested from Settings, never at launch.
        self.notificationsEnabled = defaults.object(forKey: Self.keyNotificationsEnabled) == nil
            ? true
            : defaults.bool(forKey: Self.keyNotificationsEnabled)

        self.webPool.delegate = self
        self.webPool.protectedAccountIdsProvider = { [weak self] in
            self?.textChannelRouter.protectedAccountIds ?? []
        }
        self.webPool.setDarkMode(isDarkMode)
        self.webPool.setAutoApproveLevel(autoApproveLevel)
        self.webPool.setTaskBoardEnabled(taskBoardEnabled)
        // Task probe also feeds notifications, so it runs when either feature is on.
        self.webPool.setTaskProbeEnabled(taskBoardEnabled || notificationsEnabled)
        UIApplication.shared.isIdleTimerDisabled = keepScreenAwake

        if let data = defaults.data(forKey: Self.keyQuotaByAccount),
           let decoded = try? JSONDecoder().decode([String: MergedPoolStore.PoolMemberStats].self, from: data) {
            self.quotaByAccount = Dictionary(uniqueKeysWithValues: decoded.compactMap { k, v in
                Int64(k).map { ($0, v) }
            })
        }
        if let diag = defaults.dictionary(forKey: Self.keyQuotaDiagByAccount) as? [String: String] {
            self.quotaDiagByAccount = Dictionary(uniqueKeysWithValues: diag.compactMap { k, v in
                Int64(k).map { ($0, v) }
            })
        }
        syncFromStore()
        refreshExtendedStores()
        startQuotaRefreshLoop()
        if let first = activeAccount ?? accounts.first {
            selectAccount(id: first.id)
        }
        refreshHomeQuickActions()
        cleanupStaleTempDownloads()
    }

    // MARK: - Account Lifecycle

    func addAccount() {
        let count = accounts.count + 1
        let defaultName = language.isChinese ? "账号 \(count)" : "Account \(count)"
        let created = store.addAccount(name: defaultName)
        syncFromStore()
        selectAccount(id: created.id)
        isDrawerOpen = false
        refreshHomeQuickActions()
    }

    func selectAccount(id: Int64) {
        guard let account = accounts.first(where: { $0.id == id }) else { return }
        activeAccountId = id
        store.activeAccountId = id
        let wv = webPool.webView(for: account)
        activeWebView = wv
        isShowingExternalPage = MuseUrlHelper.isExternalPage(wv.url?.absoluteString)
        loadProgress = wv.estimatedProgress
        selectedWebText = ""
        probeQuotaIfStale(accountId: id)
    }

    /// Records + persists the last probe stage so the health sheet always
    /// shows something (previously diag only arrived from JS, so a probe
    /// that never injected left no trace at all).
    func setQuotaDiag(_ stage: String, for accountId: Int64) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        quotaDiagByAccount[accountId] = stage + " @" + f.string(from: Date())
        let dict = Dictionary(uniqueKeysWithValues: quotaDiagByAccount.map { (String($0.key), $0.value) })
        UserDefaults.standard.set(dict, forKey: Self.keyQuotaDiagByAccount)
    }

    /// Probes quota at most every 5 minutes per account (60s while unknown).
    func probeQuotaIfStale(accountId: Int64, force: Bool = false) {
        guard let account = accounts.first(where: { $0.id == accountId }) else { return }
        guard account.logged else {
            setQuotaDiag("未登录跳过", for: accountId)
            return
        }
        let cooldown: TimeInterval = quotaByAccount[accountId] == nil ? 60 : 300
        if !force, let last = lastQuotaProbeAt[accountId], Date().timeIntervalSince(last) < cooldown {
            if quotaByAccount[accountId] == nil {
                setQuotaDiag("冷却中", for: accountId)
            }
            return
        }
        guard !quotaProbeInFlight.contains(accountId) else { return }
        quotaProbeInFlight.insert(accountId)
        setQuotaDiag("探测中", for: accountId)
        // Non-active accounts often have no WebView in the pool (never
        // opened / evicted): probeQuota used to fail silently for them.
        // Create one in the background (isolated store, start URL) so the
        // probe can actually run; it stays pooled for later switching.
        var createdWebView = false
        if webPool.existingWebView(for: accountId) == nil {
            _ = webPool.webView(for: account)
            createdWebView = true
            setQuotaDiag("后台加载账号页", for: accountId)
        }
        Task { @MainActor [weak self] in
            defer { self?.quotaProbeInFlight.remove(accountId) }
            // Cold background page needs longer to reach muse.ai.
            let delays: [UInt64] = createdWebView
                ? [4_000_000_000, 6_000_000_000, 10_000_000_000]
                : [1_500_000_000, 4_000_000_000, 10_000_000_000]
            for (i, delay) in delays.enumerated() {
                try? await Task.sleep(nanoseconds: delay)
                guard !Task.isCancelled, let self else { return }
                if await self.injectQuotaProbe(accountId: accountId) {
                    self.setQuotaDiag("已注入等待结果", for: accountId)
                    // Injection into a provisional (still-loading) document
                    // reports success but is discarded by the pending
                    // navigation, and its diag posts are lost. Only trust
                    // the probe once JS actually answers (diag changes or
                    // quota arrives); otherwise retry instead of cooling down.
                    try? await Task.sleep(nanoseconds: 12_000_000_000)
                    guard !Task.isCancelled else { return }
                    let diag = self.quotaDiagByAccount[accountId] ?? ""
                    if self.quotaByAccount[accountId] != nil || !diag.hasPrefix("已注入等待结果") {
                        self.lastQuotaProbeAt[accountId] = Date()
                        return
                    }
                    self.setQuotaDiag("注入无响应重试\(i + 1)/\(delays.count)", for: accountId)
                    continue
                }
                self.setQuotaDiag("注入失败重试\(i + 1)/\(delays.count):" + self.webPool.probeQuotaState(accountId: accountId), for: accountId)
            }
            // All attempts failed: do not start cooldown, next trigger retries.
            self?.setQuotaDiag("探测失败:JS无响应或页面未就绪", for: accountId)
        }
    }

    private func injectQuotaProbe(accountId: Int64) async -> Bool {
        await withCheckedContinuation { continuation in
            webPool.probeQuota(accountId: accountId) { injected in
                continuation.resume(returning: injected)
            }
        }
    }

    /// Force-probe accounts with no quota yet; stale-check the rest.
    /// Used when opening the drawer / health sheet.
    func probeMissingQuotas() {
        for acct in accounts where acct.logged {
            probeQuotaIfStale(accountId: acct.id, force: quotaByAccount[acct.id] == nil)
        }
    }

    func probeAllQuotas(force: Bool = false) {
        for acct in accounts where acct.logged {
            probeQuotaIfStale(accountId: acct.id, force: force)
        }
    }

    private func startQuotaRefreshLoop() {
        quotaRefreshTask?.cancel()
        quotaRefreshTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 600_000_000_000) // 10 min
                guard !Task.isCancelled, let self else { return }
                if UIApplication.shared.applicationState == .active {
                    self.probeAllQuotas()
                }
            }
        }
    }

    func copySelectedWebText() {
        // Copy verbatim (keep leading/trailing whitespace and indentation);
        // only reject an all-whitespace selection.
        guard !selectedWebText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        UIPasteboard.general.string = selectedWebText
        selectedWebText = ""
        copyToastVisible = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            self?.copyToastVisible = false
        }
    }

    func saveAccountConfig(_ updated: Account, newAvatarImage: UIImage?, removeAvatarImage: Bool) {
        var finalAccount = updated
        if removeAvatarImage {
            avatarStore.deleteImage(for: updated.id)
            finalAccount.hasImage = false
        } else if let img = newAvatarImage {
            if avatarStore.saveImage(img, for: updated.id) {
                finalAccount.hasImage = true
            }
        }
        store.updateAccount(finalAccount)
        syncFromStore()
        if activeAccountId == finalAccount.id {
            // Re-fetch WebView in case proxy changed
            activeWebView = webPool.webView(for: finalAccount)
        }
        refreshHomeQuickActions()
    }

    func deleteAccount(id: Int64) {
        avatarStore.deleteImage(for: id)
        quotaByAccount.removeValue(forKey: id)
        persistQuotaByAccount()
        webPool.wipeAccountData(accountId: id)
        store.deleteAccount(id: id)
        syncFromStore()
        if let next = activeAccount ?? accounts.first {
            selectAccount(id: next.id)
        } else {
            activeAccountId = 0
            activeWebView = nil
            isShowingExternalPage = false
        }
        refreshHomeQuickActions()
    }

    func moveAccounts(fromOffsets: IndexSet, toOffset: Int) {
        store.moveAccount(fromOffsets: fromOffsets, toOffset: toOffset)
        syncFromStore()
        refreshHomeQuickActions()
    }

    func moveAccount(id: Int64, toPosition position: Int) {
        store.moveAccount(id: id, toPosition: position)
        syncFromStore()
        refreshHomeQuickActions()
    }

    // MARK: - Appearance & Settings

    func toggleDarkMode() {
        setDarkMode(!isDarkMode)
    }

    func setDarkMode(_ dark: Bool) {
        isDarkMode = dark
        UserDefaults.standard.set(dark, forKey: Self.keyDarkMode)
        webPool.setDarkMode(dark)
    }

    func setLanguage(_ lang: AppLanguage) {
        language = lang
        UserDefaults.standard.set(lang.rawValue, forKey: Self.keyLanguage)
    }

    func setKeepScreenAwake(_ enabled: Bool) {
        keepScreenAwake = enabled
        UserDefaults.standard.set(enabled, forKey: Self.keyKeepAwake)
        UIApplication.shared.isIdleTimerDisabled = enabled
    }

    func setAutoApproveLevel(_ level: AutoApproveLevel) {
        autoApproveLevel = level
        UserDefaults.standard.set(level.rawValue, forKey: Self.keyAutoApprove)
        webPool.setAutoApproveLevel(level)
    }

    func setTaskBoardEnabled(_ enabled: Bool) {
        taskBoardEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.keyTaskBoardEnabled)
        webPool.setTaskBoardEnabled(enabled)
        webPool.setTaskProbeEnabled(enabled || notificationsEnabled)
        if !enabled {
            taskBoard.clearAll()
            taskSnapshot = taskBoard.snapshot()
        }
    }

    func setNotificationsEnabled(_ enabled: Bool) {
        notificationsEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.keyNotificationsEnabled)
        webPool.setTaskProbeEnabled(taskBoardEnabled || enabled)
        if enabled {
            Task { await NotificationManager.shared.requestAuthorization() }
        }
    }

    /// Freshest quota stats for an account (probe store or merged pool), or nil.
    func quotaStats(for accountId: Int64) -> MergedPoolStore.PoolMemberStats? {
        var best = quotaByAccount[accountId]
        for pool in mergedPoolStore.pools where pool.memberAccountIds.contains(accountId) {
            guard let stats = pool.memberStats[String(accountId)] else { continue }
            if best == nil || stats.quotaCheckedAtMs > (best?.quotaCheckedAtMs ?? 0) {
                best = stats
            }
        }
        return best
    }

    private func persistQuotaByAccount() {
        let dict = Dictionary(uniqueKeysWithValues: quotaByAccount.map { (String($0.key), $0.value) })
        if let data = try? JSONEncoder().encode(dict) {
            UserDefaults.standard.set(data, forKey: Self.keyQuotaByAccount)
        }
    }

    private func accountName(for accountId: Int64) -> String {
        accounts.first(where: { $0.id == accountId })?.name ?? (l10n.zh ? "账号" : "Account")
    }

    /// True when the user is already looking at this account in the foreground,
    /// in which case a banner would only be noise.
    private func isViewingAccount(_ accountId: Int64) -> Bool {
        accountId == activeAccountId && UIApplication.shared.applicationState == .active
    }

    func openTask(_ brief: TaskBoardStore.TaskBrief) {
        guard let acct = accounts.first(where: { $0.id == brief.accountId }) else { return }
        activeAccountId = acct.id
        store.activeAccountId = acct.id
        if let url = URL(string: brief.chatUrl) {
            activeWebView = webPool.navigate(account: acct, to: url)
        } else {
            activeWebView = webPool.webView(for: acct)
        }
        taskBoard.removeTask(key: brief.key)
        taskSnapshot = taskBoard.snapshot()
        isDrawerOpen = false
    }

    func clearAllTasks() {
        taskBoard.clearAll()
        taskSnapshot = taskBoard.snapshot()
    }

    // MARK: - Encrypted .musecred Migration (Windows-compatible)

    func exportEncryptedCredentials(password: String) async throws -> Data {
        var credAccounts: [CredentialAccount] = []
        for acct in accounts {
            let cookies = await webPool.exportCookies(for: acct.id)
            var avatarData: Data?
            var avatarExt = ""
            if acct.hasImage, let img = avatarStore.loadImage(for: acct.id), let png = img.pngData() {
                avatarData = png
                avatarExt = ".png"
            }
            credAccounts.append(CredentialAccount(
                name: acct.name,
                avatar: acct.avatar,
                proxy: acct.proxy,
                forceProxy: false,
                tags: acct.tags,
                avatarImage: avatarData,
                avatarExtension: avatarExt,
                cookiesCaptured: true,
                cookies: cookies
            ))
        }
        let bundle = CredentialBundle(accounts: credAccounts)
        return try CredentialArchive.encrypt(bundle, password: password)
    }

    func importEncryptedCredentials(data: Data, password: String) async throws -> Int {
        let bundle = try CredentialArchive.decrypt(data, password: password)
        for cred in bundle.Accounts {
            var created = store.addAccount(name: cred.Name)
            created.avatar = cred.Avatar
            created.proxy = cred.Proxy
            created.tags = cred.Tags
            if let imgData = cred.AvatarImage, let img = UIImage(data: imgData) {
                if avatarStore.saveImage(img, for: created.id) {
                    created.hasImage = true
                }
            }
            store.updateAccount(created)
            if cred.CookiesCaptured && !cred.Cookies.isEmpty {
                await webPool.importCookies(cred.Cookies, for: created.id)
            }
        }
        syncFromStore()
        refreshHomeQuickActions()
        if activeAccount == nil, let first = accounts.first {
            selectAccount(id: first.id)
        }
        return bundle.Accounts.count
    }

    // MARK: - Merged Pools, Plugins & Shared Space

    func refreshExtendedStores() {
        mergedPools = mergedPoolStore.pools
        installedPlugins = pluginManager.listInstalled()
        sharedWorkspaces = sharedSpaceStore.listWorkspaces()
    }

    func launchPlugin(_ plugin: PluginManager.InstalledPlugin) {
        let acct = activeAccount
        let ownerTag = "plugin:\(plugin.manifest.id)"
        let accountsJson = MuseFuelHelper.buildTextChannelAccountsJson(
            accounts: accounts,
            currentId: activeAccountId,
            defaultFuelId: acct?.id ?? -1
        )
        let controller = PluginSandboxController(
            plugin: plugin,
            manager: pluginManager,
            accountName: acct?.name ?? "Demo",
            accountLoggedIn: acct?.logged ?? false,
            textChannelSupported: true,
            textChannelAccountsJson: accountsJson,
            onFuelTurn: { [weak self] reqId, prompt, newChat, stopMarker, onChunk, completion in
                guard let self, let active = self.activeAccount, active.logged else {
                    completion(.failure(Self.fuelError("No signed-in Muse account selected", code: "NOT_LOGGED_IN")))
                    return
                }
                self.enqueueTextChannelRequest(
                    requestId: reqId,
                    accountId: active.id,
                    prompt: prompt,
                    newChat: newChat,
                    stopMarker: stopMarker,
                    ownerTag: ownerTag,
                    onChunk: onChunk,
                    completion: completion
                )
            },
            onCancelTurn: { [weak self] in
                guard let self else { return }
                let bulk = self.textChannelRouter.cancelOwner(ownerTag)
                self.finishCancelledRequests(bulk)
            },
            onPeekAccountChat: { [weak self] accountId in
                guard let self else { return }
                let targetId = accountId > 0 ? accountId : self.activeAccountId
                guard self.accounts.contains(where: { $0.id == targetId }) else { return }
                self.activePluginController?.teardown()
                self.activePluginController = nil
                self.selectAccount(id: targetId)
            },
            onWarmUpAccounts: { [weak self] accountIds, done in
                guard let self else { done(false, 0); return }
                let validIds = accountIds.filter { id in self.accounts.contains(where: { $0.id == id }) }
                self.textChannelRouter.pinAccounts(ownerTag: ownerTag, accountIds: validIds)
                for id in validIds {
                    if let acc = self.accounts.first(where: { $0.id == id }) {
                        _ = self.webPool.webViewForTextChannel(for: acc, initialURL: MuseTextChannelRouter.sideChatNewURL)
                    }
                }
                done(true, validIds.count)
            },
            onSendTextChannelTurn: { [weak self] reqId, accountId, prompt, newChat, stopMarker, onChunk, completion in
                guard let self else { return }
                self.enqueueTextChannelRequest(
                    requestId: reqId,
                    accountId: accountId,
                    prompt: prompt,
                    newChat: newChat,
                    stopMarker: stopMarker,
                    ownerTag: ownerTag,
                    onChunk: onChunk,
                    completion: completion
                )
            },
            onCancelTextChannelRequest: { [weak self] reqId in
                guard let self,
                      let target = self.textChannelRouter.findRequest(reqId),
                      target.ownerTag == ownerTag else { return }
                let res = self.textChannelRouter.cancelRequest(reqId)
                if res.wasActive, let c = res.cancelled {
                    self.stopFuelOnAccount(c.accountId)
                }
                if let c = res.cancelled {
                    self.textChannelCallbacks.removeValue(forKey: c.requestId)?.completion(.failure(Self.fuelError("Cancelled", code: "CANCELLED")))
                }
                if let next = res.nextToStart {
                    self.startTextChannelRequest(next)
                }
            },
            onCancelTextChannelAccount: { [weak self] accountId in
                guard let self,
                      let active = self.textChannelRouter.activeRequest(for: accountId),
                      active.ownerTag == ownerTag else { return }
                let res = self.textChannelRouter.cancelRequest(active.requestId)
                if res.wasActive {
                    self.stopFuelOnAccount(accountId)
                }
                if let c = res.cancelled {
                    self.textChannelCallbacks.removeValue(forKey: c.requestId)?.completion(.failure(Self.fuelError("Cancelled", code: "CANCELLED")))
                }
                if let next = res.nextToStart {
                    self.startTextChannelRequest(next)
                }
            },
            onReleaseTextChannel: { [weak self] in
                guard let self else { return }
                let bulk = self.textChannelRouter.cancelOwner(ownerTag)
                self.finishCancelledRequests(bulk)
            }
        )
        activePluginTitle = plugin.manifest.name
        activePluginController = controller
    }

    private static func fuelError(_ message: String, code: String) -> NSError {
        NSError(domain: "MuseFuel", code: 1, userInfo: [NSLocalizedDescriptionKey: message, "code": code])
    }

    private func enqueueTextChannelRequest(
        requestId: String,
        accountId: Int64,
        prompt: String,
        newChat: Bool,
        stopMarker: String,
        ownerTag: String,
        onChunk: @escaping (String) -> Void,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        guard accounts.contains(where: { $0.id == accountId }) else {
            completion(.failure(Self.fuelError("Account not found", code: "ACCOUNT_NOT_FOUND")))
            return
        }
        let req = MuseTextChannelRouter.Request(
            requestId: requestId,
            accountId: accountId,
            prompt: prompt,
            newChat: newChat,
            sideChatOnly: true,
            stopMarker: stopMarker,
            ownerTag: ownerTag
        )
        let enq = textChannelRouter.enqueue(req)
        guard enq.accepted else {
            completion(.failure(Self.fuelError("Failed to enqueue text-channel request", code: "ENQUEUE_FAILED")))
            return
        }
        textChannelCallbacks[req.requestId] = TextChannelCallback(onChunk: onChunk, completion: completion)
        if enq.startNow {
            startTextChannelRequest(req)
        }
    }

    private func startTextChannelRequest(_ req: MuseTextChannelRouter.Request) {
        guard let account = accounts.first(where: { $0.id == req.accountId }) else {
            completeTextChannelError(accountId: req.accountId, requestId: req.requestId, message: "Account not found", code: "ACCOUNT_NOT_FOUND")
            return
        }
        let wv = webPool.webViewForTextChannel(for: account, initialURL: MuseTextChannelRouter.sideChatNewURL)
        let currentUrl = wv.url?.absoluteString ?? ""
        let needsSideNav = req.sideChatOnly && !MuseTextChannelRouter.isSideChatUrl(currentUrl)
        let isLoading = wv.isLoading || currentUrl.isEmpty

        if isLoading {
            beginFuelNavigationWait(accountId: req.accountId, requestId: req.requestId)
            return
        }
        if needsSideNav {
            beginFuelNavigationWait(accountId: req.accountId, requestId: req.requestId)
            wv.load(URLRequest(url: MuseTextChannelRouter.sideChatNewURL))
            return
        }
        if req.newChat {
            let bridge = MuseFuelHelper.buildFuelBridgeScript()
            let navJs = MuseFuelHelper.buildStartNewSideChatScript()
            wv.evaluateJavaScript(bridge + "\n" + navJs) { [weak self] res, _ in
                Task { @MainActor [weak self] in
                    guard let self, self.textChannelRouter.isActiveRequest(accountId: req.accountId, requestId: req.requestId) else { return }
                    let action = (res as? String) ?? "missing"
                    if action == "stay" {
                        self.injectAndSendFuel(req, in: wv)
                    } else {
                        self.beginFuelNavigationWait(accountId: req.accountId, requestId: req.requestId)
                    }
                }
            }
            return
        }
        injectAndSendFuel(req, in: wv)
    }

    private func beginFuelNavigationWait(accountId: Int64, requestId: String) {
        pendingFuelNavAccountIds.insert(accountId)
        fuelNavWatchdogs[accountId]?.cancel()
        fuelNavWatchdogs[accountId] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 18_000_000_000)
            guard !Task.isCancelled, let self else { return }
            guard self.pendingFuelNavAccountIds.remove(accountId) != nil,
                  self.textChannelRouter.isActiveRequest(accountId: accountId, requestId: requestId) else { return }
            self.completeTextChannelError(accountId: accountId, requestId: requestId, message: "Timed out loading Muse side chat", code: "NAV_TIMEOUT")
        }
    }

    private func injectAndSendFuel(_ req: MuseTextChannelRouter.Request, in webView: WKWebView) {
        fuelNavWatchdogs.removeValue(forKey: req.accountId)?.cancel()
        pendingFuelNavAccountIds.remove(req.accountId)
        let bridgeJs = MuseFuelHelper.buildFuelBridgeScript()
        let sendJs = MuseFuelHelper.buildSendPromptScript(
            requestId: req.requestId,
            prompt: req.prompt,
            stopMarker: req.stopMarker,
            requireSideChat: req.sideChatOnly
        )
        webView.evaluateJavaScript(bridgeJs + "\n" + sendJs) { [weak self] _, err in
            guard let err else { return }
            Task { @MainActor [weak self] in
                self?.completeTextChannelError(accountId: req.accountId, requestId: req.requestId, message: err.localizedDescription, code: "INJECT_FAILED")
            }
        }
    }

    // MARK: - Group Chat (phase 2, reuses the text channel)

    /// Sends one prompt to one account through the existing side-chat text
    /// channel (injected composer send + DOM reply capture with streaming
    /// deltas). Returns the request id for cancellation. Each group-chat
    /// round uses a fresh side chat so accounts never see each other's turns.
    @discardableResult
    func sendGroupChatMessage(
        accountId: Int64,
        prompt: String,
        onChunk: @escaping (String) -> Void,
        completion: @escaping (Result<String, Error>) -> Void
    ) -> String {
        let requestId = "groupchat-\(UUID().uuidString)"
        groupChatAccountIds.insert(accountId)
        enqueueTextChannelRequest(
            requestId: requestId,
            accountId: accountId,
            prompt: prompt,
            newChat: true,
            stopMarker: "",
            ownerTag: "groupchat",
            onChunk: onChunk,
            completion: { [weak self] result in
                self?.groupChatAccountIds.remove(accountId)
                completion(result)
            }
        )
        return requestId
    }

    func cancelGroupChatRequest(_ requestId: String) {
        guard let target = textChannelRouter.findRequest(requestId),
              target.ownerTag == "groupchat" else { return }
        let res = textChannelRouter.cancelRequest(requestId)
        if res.wasActive, let c = res.cancelled {
            stopFuelOnAccount(c.accountId)
        }
        if let c = res.cancelled {
            groupChatAccountIds.remove(c.accountId)
            textChannelCallbacks.removeValue(forKey: c.requestId)?
                .completion(.failure(Self.fuelError("Cancelled", code: "CANCELLED")))
        }
        if let next = res.nextToStart {
            startTextChannelRequest(next)
        }
    }

    /// Pins group-chat accounts so LRU eviction cannot kill their WebViews
    /// while a round is queued or running.
    func pinGroupChatAccounts(_ accountIds: [Int64]) {
        textChannelRouter.pinAccounts(ownerTag: "groupchat", accountIds: accountIds)
    }

    func releaseGroupChatPins() {
        textChannelRouter.releasePins(ownerTag: "groupchat")
    }

    private func stopFuelOnAccount(_ accountId: Int64) {
        pendingFuelNavAccountIds.remove(accountId)
        fuelNavWatchdogs.removeValue(forKey: accountId)?.cancel()
        webPool.existingWebView(for: accountId)?.evaluateJavaScript(MuseFuelHelper.buildFuelStopScript(), completionHandler: nil)
    }

    private func finishCancelledRequests(_ bulk: MuseTextChannelRouter.BulkCancelResult) {
        for accId in bulk.stoppedActiveAccounts {
            stopFuelOnAccount(accId)
        }
        for req in bulk.cancelledRequests {
            textChannelCallbacks.removeValue(forKey: req.requestId)?.completion(.failure(Self.fuelError("Cancelled", code: "CANCELLED")))
        }
        for next in bulk.nextToStart {
            startTextChannelRequest(next)
        }
    }

    private func completeTextChannelError(accountId: Int64, requestId: String, message: String, code: String) {
        let done = textChannelRouter.complete(accountId: accountId, requestId: requestId)
        guard done.finished != nil else { return }
        pendingFuelNavAccountIds.remove(accountId)
        fuelNavWatchdogs.removeValue(forKey: accountId)?.cancel()
        textChannelCallbacks.removeValue(forKey: requestId)?.completion(.failure(Self.fuelError(message, code: code)))
        if let next = done.nextToStart {
            startTextChannelRequest(next)
        }
    }

    func approvePendingBalancePool() {
        guard let pool = pendingBalanceApprovalPool else { return }
        mergedPoolStore.approveBalanceConsumption(poolId: pool.id)
        let decision = mergedPoolStore.evaluateQuotaDecision(poolId: pool.id)
        if decision.recommendedAccountId > 0 {
            mergedPoolStore.setActiveMember(poolId: pool.id, accountId: decision.recommendedAccountId)
            selectAccount(id: decision.recommendedAccountId)
        }
        pendingBalanceApprovalPool = nil
        refreshExtendedStores()
    }

    func backToMuse() {
        guard activeAccountId > 0 else { return }
        webPool.navigateBackToMuse(for: activeAccountId)
    }

    func reloadActivePage() {
        guard activeAccountId > 0 else { return }
        webPool.reload(accountId: activeAccountId)
    }

    func reconnectActiveAccount() {
        guard let active = activeAccount else { return }
        activeWebView = webPool.reconnect(account: active)
    }

    // MARK: - Backup & Restore

    func exportBackupJson(includeCredentials: Bool) -> String? {
        AccountBackup.exportJson(accounts, includeCredentials: includeCredentials)
    }

    @discardableResult
    func importBackupAccounts(_ imported: [Account]) -> AccountBackup.ImportSummary {
        let summary = store.importAccounts(imported)
        syncFromStore()
        if activeAccount == nil, let first = accounts.first {
            selectAccount(id: first.id)
        }
        refreshHomeQuickActions()
        return summary
    }

    // MARK: - Updates

    func checkForUpdates() {
        guard !isCheckingUpdate else { return }
        isCheckingUpdate = true
        updateMessage = nil
        let proxy = activeAccount?.proxy
        Task {
            defer { isCheckingUpdate = false }
            do {
                if let release = try await AppUpdateHelper.fetchLatestRelease(proxyUrl: proxy) {
                    if AppUpdateHelper.isNewerVersion(release.version, than: currentAppVersion) {
                        latestRelease = release
                        updateMessage = nil
                    } else {
                        latestRelease = nil
                        updateMessage = l10n.upToDate
                    }
                } else {
                    updateMessage = l10n.upToDate
                }
            } catch {
                updateMessage = error.localizedDescription
            }
        }
    }

    // MARK: - Deep Links & Lifecycle

    /// Supports `muselauncher://open?account=<id>&fullscreen=1`
    func handleIncomingURL(_ url: URL) {
        guard url.scheme?.lowercased() == "muselauncher" else { return }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let queryItems = components?.queryItems ?? []

        if let idStr = queryItems.first(where: { $0.name == "account" })?.value,
           let id = Int64(idStr),
           accounts.contains(where: { $0.id == id }) {
            selectAccount(id: id)
            isDrawerOpen = false
        }
        if let fs = queryItems.first(where: { $0.name == "fullscreen" })?.value {
            isFullscreen = (fs == "1" || fs.lowercased() == "true")
        }
    }

    func deepLinkString(for account: Account) -> String {
        "muselauncher://open?account=\(account.id)&fullscreen=1"
    }

    func handleScenePhaseChange(_ phase: ScenePhase) {
        switch phase {
        case .active:
            webPool.cancelBackgroundEviction()
            UIApplication.shared.isIdleTimerDisabled = keepScreenAwake
        case .background:
            webPool.persistAllCookies()
            webPool.scheduleBackgroundEviction(keeping: activeAccountId)
        case .inactive:
            webPool.persistAllCookies()
        @unknown default:
            break
        }
    }

    func handleMemoryWarning() {
        avatarStore.clearMemoryCache()
        webPool.handleMemoryWarning(keeping: activeAccountId)
    }

    private func syncFromStore() {
        accounts = store.accounts
        activeAccountId = store.activeAccountId
    }

    private func refreshHomeQuickActions() {
        let items = accounts.prefix(4).map { acct in
            UIApplicationShortcutItem(
                type: "com.seekstars.muselauncher.openAccount",
                localizedTitle: acct.name,
                localizedSubtitle: acct.proxy.isEmpty ? nil : ProxyParser.sanitizeForLog(acct.proxy),
                icon: UIApplicationShortcutIcon(systemImageName: "person.crop.circle"),
                userInfo: ["accountId": NSNumber(value: acct.id)]
            )
        }
        UIApplication.shared.shortcutItems = items
    }

    private func cleanupStaleTempDownloads() {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("MuseDownloads", isDirectory: true)
        ResourcePolicy.cleanupStaleFiles(in: tempDir)
    }
}

// MARK: - WebViewPoolDelegate

extension LauncherViewModel: WebViewPoolDelegate {

    func webPool(_ pool: WebViewPoolManager, didUpdateLoginState logged: Bool, for accountId: Int64) {
        let wasLogged = accounts.first(where: { $0.id == accountId })?.logged ?? false
        store.setLogged(logged, for: accountId)
        if let idx = accounts.firstIndex(where: { $0.id == accountId }) {
            accounts[idx].logged = logged
        }
        if logged, !wasLogged {
            lastQuotaProbeAt.removeValue(forKey: accountId)
            probeQuotaIfStale(accountId: accountId, force: true)
        }
        // Only notify on a real logged-in -> logged-out transition observed this session,
        // never for accounts that simply start out signed out.
        if notificationsEnabled, wasLogged, !logged, !isViewingAccount(accountId) {
            NotificationManager.shared.notify(
                title: l10n.zh ? "登录已失效" : "Session Expired",
                body: l10n.zh
                    ? "「\(accountName(for: accountId))」需要重新登录，点击打开该账号。"
                    : "\"\(accountName(for: accountId))\" needs to sign in again. Tap to open it.",
                accountId: accountId,
                throttleKey: "login-expired-\(accountId)",
                throttleInterval: 30 * 60
            )
        }
    }

    func webPool(_ pool: WebViewPoolManager, didUpdateExternalState isExternal: Bool, url: String?, for accountId: Int64) {
        guard accountId == activeAccountId else { return }
        isShowingExternalPage = isExternal
    }

    func webPool(_ pool: WebViewPoolManager, didUpdateProgress progress: Double, for accountId: Int64) {
        guard accountId == activeAccountId else { return }
        loadProgress = progress
    }

    func webPool(_ pool: WebViewPoolManager, didRequestOpenPopup webView: WKWebView) {
        activePopupWebView = webView
    }

    func webPool(_ pool: WebViewPoolManager, didClosePopup webView: WKWebView) {
        if activePopupWebView === webView {
            activePopupWebView = nil
        }
    }

    func webPool(_ pool: WebViewPoolManager, didUpdateDownload state: ActiveDownloadState?) {
        downloadDismissTask?.cancel()
        activeDownload = state
        if let state, state.isCompleted || state.errorMessage != nil {
            downloadDismissTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 3_500_000_000)
                guard !Task.isCancelled else { return }
                self?.activeDownload = nil
            }
        }
    }

    func webPool(_ pool: WebViewPoolManager, didReceiveTaskEvent rawJson: String, for accountId: Int64) {
        guard let ev = TaskBoardStore.parseEventJson(rawJson) else { return }
        if taskBoardEnabled, taskBoard.ingestEvent(accountId: accountId, event: ev) {
            taskSnapshot = taskBoard.snapshot()
        }
        guard notificationsEnabled, !isViewingAccount(accountId) else { return }
        let name = accountName(for: accountId)
        switch ev.type {
        case "needs_review", "review":
            NotificationManager.shared.notify(
                title: l10n.zh ? "待审批" : "Approval Needed",
                body: l10n.zh
                    ? "「\(name)」有操作等待你审批，点击查看。"
                    : "\"\(name)\" is waiting for your approval. Tap to review.",
                accountId: accountId,
                throttleKey: "task-review-\(accountId)-\(ev.url)",
                throttleInterval: 5 * 60
            )
        case "completed", "done":
            NotificationManager.shared.notify(
                title: l10n.zh ? "任务完成" : "Task Completed",
                body: l10n.zh
                    ? "「\(name)」的任务已完成，点击查看结果。"
                    : "A task on \"\(name)\" finished. Tap to see the result.",
                accountId: accountId,
                throttleKey: "task-done-\(accountId)-\(ev.url)",
                throttleInterval: 5 * 60
            )
        default:
            break
        }
    }

    func webPool(_ pool: WebViewPoolManager, didReceivePoolSignal detail: String, url: String, for accountId: Int64) {
        // Quota-exhausted alert fires regardless of workgroup auto-handoff settings.
        if notificationsEnabled, !isViewingAccount(accountId) {
            NotificationManager.shared.notify(
                title: l10n.zh ? "周额已耗尽" : "Weekly Quota Exhausted",
                body: l10n.zh
                    ? "「\(accountName(for: accountId))」周额已用完，点击切换账号或查看健康状态。"
                    : "\"\(accountName(for: accountId))\" used up its weekly quota. Tap to switch accounts.",
                accountId: accountId,
                throttleKey: "quota-exhausted-\(accountId)",
                throttleInterval: 60 * 60
            )
        }
        guard let matched = mergedPoolStore.pools.first(where: { $0.memberAccountIds.contains(accountId) }) else { return }
        mergedPoolStore.updateMemberQuota(
            poolId: matched.id,
            accountId: accountId,
            weeklyPercentUsed: 100,
            weeklyQuotaStatus: "EXHAUSTED"
        )
        // During a group-chat round, never auto-switch accounts or pop the
        // balance confirmation; the quota stats above are still recorded.
        guard matched.autoHandoffOnQuota, !groupChatAccountIds.contains(accountId) else {
            refreshExtendedStores()
            return
        }
        let decision = mergedPoolStore.evaluateQuotaDecision(poolId: matched.id)
        switch decision.action {
        case .switchWeekly, .switchBalance:
            if decision.recommendedAccountId > 0 && decision.recommendedAccountId != accountId {
                mergedPoolStore.setActiveMember(poolId: matched.id, accountId: decision.recommendedAccountId)
                selectAccount(id: decision.recommendedAccountId)
            }
        case .confirmBalance:
            pendingBalanceApprovalPool = matched
        case .ok, .allExhausted:
            break
        }
        refreshExtendedStores()
    }

    func webPool(_ pool: WebViewPoolManager, didReceiveQuota rawJson: String, for accountId: Int64) {
        guard let data = rawJson.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if let diag = obj["diag"] as? String {
            setQuotaDiag(diag, for: accountId)
            return
        }
        guard let pctRaw = obj["percentUsed"] as? NSNumber else { return }
        let pct = pctRaw.intValue
        guard pct >= 0, pct <= 100 else { return }
        var stats = quotaByAccount[accountId] ?? MergedPoolStore.PoolMemberStats()
        stats.weeklyPercentUsed = pct
        if let resets = (obj["resetsAtMs"] as? NSNumber)?.int64Value, resets > 0 {
            stats.weeklyResetAtMs = resets
        }
        if let topup = (obj["topupBalance"] as? NSNumber)?.int64Value, topup >= 0 {
            stats.topupBalance = topup
        }
        if let v = obj["quotaStatus"] as? String, !v.isEmpty { stats.weeklyQuotaStatus = v }
        if let v = obj["usageLabel"] as? String, !v.isEmpty { stats.usageLabel = v }
        if let v = obj["topupLabel"] as? String, !v.isEmpty { stats.topupLabel = v }
        stats.quotaCheckedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
        quotaByAccount[accountId] = stats
        persistQuotaByAccount()
        setQuotaDiag("成功:\(pct)%", for: accountId)
        // Keep merged-pool member stats in sync for auto-handoff decisions.
        for pool in mergedPoolStore.pools where pool.memberAccountIds.contains(accountId) {
            mergedPoolStore.updateMemberQuota(
                poolId: pool.id,
                accountId: accountId,
                weeklyPercentUsed: pct,
                weeklyQuotaStatus: stats.weeklyQuotaStatus,
                weeklyResetAtMs: stats.weeklyResetAtMs,
                topupBalance: stats.topupBalance
            )
        }
        refreshExtendedStores()
    }

    func webPool(_ pool: WebViewPoolManager, didChangeSelection text: String, for accountId: Int64) {
        guard accountId == activeAccountId else { return }
        selectedWebText = text
    }

    func webPool(_ pool: WebViewPoolManager, didFinishNavigationFor accountId: Int64, url: String?) {
        if MuseUrlHelper.isMusePage(url) {
            probeQuotaIfStale(accountId: accountId)
        }
        guard pendingFuelNavAccountIds.contains(accountId),
              let req = textChannelRouter.activeRequest(for: accountId),
              let wv = webPool.existingWebView(for: accountId) else { return }
        if req.sideChatOnly && !MuseTextChannelRouter.isSideChatUrl(url) {
            if MuseUrlHelper.isMusePage(url) {
                wv.load(URLRequest(url: MuseTextChannelRouter.sideChatNewURL))
            }
            return
        }
        injectAndSendFuel(req, in: wv)
    }

    func webPool(_ pool: WebViewPoolManager, didReceiveFuelEvent rawJson: String, for accountId: Int64) {
        guard let data = rawJson.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String,
              let requestId = obj["requestId"] as? String,
              textChannelRouter.isActiveRequest(accountId: accountId, requestId: requestId) else {
            return
        }
        switch type {
        case "delta":
            let text = (obj["text"] as? String) ?? ""
            textChannelCallbacks[requestId]?.onChunk(text)
        case "done":
            let text = (obj["text"] as? String) ?? ""
            let done = textChannelRouter.complete(accountId: accountId, requestId: requestId)
            if done.finished != nil {
                textChannelCallbacks.removeValue(forKey: requestId)?.completion(.success(text))
                if let next = done.nextToStart {
                    startTextChannelRequest(next)
                }
            }
        case "error":
            let message = (obj["message"] as? String) ?? "Muse request failed"
            let code = (obj["code"] as? String) ?? "FUEL_ERROR"
            completeTextChannelError(accountId: accountId, requestId: requestId, message: message, code: code)
        default:
            break
        }
    }
}
