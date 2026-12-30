import SwiftUI
import MuseCore

struct MainView: View {
    @ObservedObject var vm: LauncherViewModel
    @State private var deleteCandidate: Account?
    @State private var backBtnOffset: CGSize = .zero
    @State private var showingTasksTab: Bool = false
    @State private var isSetupGuidePresented: Bool = false
    @State private var drawerDragOffset: CGFloat = 0
    private let drawerWidth: CGFloat = 320

    private var palette: ThemePalette { vm.palette }
    private var l10n: L10n { vm.l10n }

    var body: some View {
        ZStack(alignment: .leading) {
            palette.bg.ignoresSafeArea()

            HStack(spacing: 0) {
                if !vm.isFullscreen {
                    leftRail
                        .transition(.move(edge: .leading))
                }
                mainWebArea
            }

            // Fullscreen edge-reveal handle
            if vm.isFullscreen && !vm.isDrawerOpen {
                fullscreenRevealHandle
            }

            // Drawer dim backdrop & panel (follow-finger edge swipe)
            if vm.isDrawerOpen || drawerDragOffset > 0 {
                Color.black.opacity(0.42 * drawerProgress)
                    .ignoresSafeArea()
                    .onTapGesture {
                        withAnimation(.easeOut(duration: 0.2)) {
                            vm.isDrawerOpen = false
                            drawerDragOffset = 0
                        }
                    }

                drawerPanel
                    .frame(width: drawerWidth)
                    .offset(x: drawerOffsetX)
                    .gesture(drawerCloseGesture)
            }

            // Native copy fallback: shown whenever web text is selected,
            // even if the page suppresses the system edit menu.
            if (!vm.selectedWebText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || vm.copyToastVisible) && !vm.isDrawerOpen {
                VStack {
                    Spacer()
                    Button {
                        vm.copySelectedWebText()
                    } label: {
                        Label(vm.copyToastVisible ? l10n.copied : l10n.copySelection,
                              systemImage: vm.copyToastVisible ? "checkmark" : "doc.on.doc")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 11)
                            .background(palette.blue)
                            .clipShape(Capsule())
                            .shadow(color: .black.opacity(0.25), radius: 8, y: 3)
                    }
                    .disabled(vm.copyToastVisible)
                    .padding(.bottom, 28)
                }
                // Center horizontally; without this the leading-aligned ZStack
                // pins the button over the left rail / composer corner.
                .frame(maxWidth: .infinity)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .simultaneousGesture(edgeOpenGesture)
        .onChange(of: vm.isDrawerOpen) { _, open in
            if open { vm.probeMissingQuotas() }
        }
        .animation(.easeInOut(duration: 0.2), value: vm.isFullscreen)
        .animation(.easeInOut(duration: 0.2), value: vm.isDrawerOpen)
        .sheet(item: $vm.editingAccount) { account in
            AccountConfigSheet(vm: vm, account: account)
        }
        .sheet(isPresented: $vm.isGlobalSettingsPresented) {
            GlobalSettingsSheet(vm: vm)
        }
        .sheet(isPresented: $isSetupGuidePresented) {
            SetupGuideSheet(vm: vm)
        }
        .sheet(isPresented: $vm.isHealthSheetPresented) {
            AccountHealthSheet(vm: vm)
        }
        .sheet(isPresented: $vm.isGroupChatPresented) {
            GroupChatSheet(vm: vm)
        }
        .sheet(isPresented: $vm.isMergedPoolSheetPresented) {
            MergedPoolSheet(vm: vm)
        }
        .sheet(isPresented: $vm.isPluginsSheetPresented) {
            PluginsSheet(vm: vm)
        }
        .sheet(isPresented: $vm.isSharedSpaceSheetPresented) {
            SharedSpaceSheet(vm: vm)
        }
        .sheet(isPresented: Binding(
            get: { vm.activePluginController != nil },
            set: { if !$0 { vm.activePluginController = nil } }
        )) {
            if let ctrl = vm.activePluginController {
                PluginRuntimeSheet(controller: ctrl, title: vm.activePluginTitle) {
                    vm.activePluginController = nil
                }
            }
        }
        .alert(
            l10n.zh ? "周额已耗尽 · 确认消耗余额" : "Weekly Quota Exhausted",
            isPresented: Binding(
                get: { vm.pendingBalanceApprovalPool != nil },
                set: { if !$0 { vm.pendingBalanceApprovalPool = nil } }
            ),
            presenting: vm.pendingBalanceApprovalPool
        ) { _ in
            Button(l10n.cancel, role: .cancel) { vm.pendingBalanceApprovalPool = nil }
            Button(l10n.zh ? "允许使用余额" : "Use Balance") {
                vm.approvePendingBalancePool()
            }
        } message: { pool in
            Text(l10n.zh
                 ? "合并工作组「\(pool.name)」全员周额已耗尽，是否切换到有余额的成员继续对话（至周额重置自动复原）？"
                 : "All weekly quotas in \"\(pool.name)\" are exhausted. Switch to a member with paid balance until weekly reset?")
        }
        .sheet(isPresented: Binding(
            get: { vm.activePopupWebView != nil },
            set: { if !$0 { vm.activePopupWebView = nil } }
        )) {
            if let popup = vm.activePopupWebView {
                PopupWebViewSheet(webView: popup, title: l10n.appName) {
                    vm.activePopupWebView = nil
                }
            }
        }
        .alert(
            l10n.deleteAccountTitle,
            isPresented: Binding(
                get: { deleteCandidate != nil },
                set: { if !$0 { deleteCandidate = nil } }
            ),
            presenting: deleteCandidate
        ) { target in
            Button(l10n.cancel, role: .cancel) {}
            Button(l10n.delete, role: .destructive) {
                vm.deleteAccount(id: target.id)
            }
        } message: { _ in
            Text(l10n.deleteAccountMessage)
        }
    }

    private var drawerProgress: CGFloat {
        if vm.isDrawerOpen { return 1 - min(1, abs(drawerDragOffset) / drawerWidth) }
        return min(1, drawerDragOffset / drawerWidth)
    }

    private var drawerOffsetX: CGFloat {
        vm.isDrawerOpen ? min(0, drawerDragOffset) : -drawerWidth + drawerDragOffset
    }

    /// Right-swipe from the left edge opens the drawer (follow-finger).
    /// Edge-only + horizontal-dominant so web scroll/back gestures stay intact.
    private var edgeOpenGesture: some Gesture {
        DragGesture(minimumDistance: 12, coordinateSpace: .global)
            .onChanged { val in
                guard !vm.isDrawerOpen, !vm.isFullscreen else { return }
                guard val.startLocation.x < 28 else { return }
                guard abs(val.translation.width) > abs(val.translation.height) * 1.4 else { return }
                drawerDragOffset = min(drawerWidth, max(0, val.translation.width))
            }
            .onEnded { val in
                guard !vm.isDrawerOpen else { return }
                let shouldOpen = val.startLocation.x < 28
                    && (val.translation.width > 70 || val.predictedEndTranslation.width > 140)
                withAnimation(.easeOut(duration: 0.22)) {
                    vm.isDrawerOpen = shouldOpen
                    drawerDragOffset = 0
                }
            }
    }

    /// Left-swipe on the open drawer closes it (follow-finger).
    private var drawerCloseGesture: some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { val in
                guard vm.isDrawerOpen else { return }
                guard abs(val.translation.width) > abs(val.translation.height) * 1.2 else { return }
                drawerDragOffset = min(0, val.translation.width)
            }
            .onEnded { val in
                guard vm.isDrawerOpen else { return }
                let shouldClose = val.translation.width < -70 || val.predictedEndTranslation.width < -140
                withAnimation(.easeOut(duration: 0.22)) {
                    if shouldClose { vm.isDrawerOpen = false }
                    drawerDragOffset = 0
                }
            }
    }

    // MARK: - Left Narrow Avatar Rail

    private var leftRail: some View {
        VStack(spacing: 12) {
            Button {
                withAnimation(.easeOut(duration: 0.2)) {
                    vm.isDrawerOpen = true
                }
            } label: {
                Image(systemName: "sidebar.left")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(palette.iconPrimary)
                    .frame(width: 38, height: 38)
            }
            .padding(.top, 6)
            .accessibilityLabel(l10n.openAccountList)

            Divider().background(palette.line)

            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(spacing: 12) {
                    ForEach(vm.filteredAccounts) { acct in
                        HStack(spacing: 3) {
                            RoundedRectangle(cornerRadius: 2)
                                .fill(acct.id == vm.activeAccountId ? palette.blue : Color.clear)
                                .frame(width: 3, height: 22)

                            Button {
                                vm.selectAccount(id: acct.id)
                            } label: {
                                AccountAvatarView(
                                    account: acct,
                                    avatarStore: vm.avatarStore,
                                    palette: palette,
                                    size: 36,
                                    isActive: acct.id == vm.activeAccountId
                                )
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(acct.name)
                            .accessibilityValue(acct.logged ? l10n.loggedIn : l10n.notLoggedIn)
                            .accessibilityAddTraits(acct.id == vm.activeAccountId ? .isSelected : [])
                        }
                    }

                    Button {
                        vm.addAccount()
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(palette.iconPrimary)
                            .frame(width: 36, height: 36)
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                                    .foregroundStyle(palette.line)
                            )
                    }
                    .padding(.top, 4)
                    .accessibilityLabel(l10n.addAccount)
                }
                .padding(.vertical, 4)
            }

            Spacer(minLength: 4)

            Divider().background(palette.line)

            VStack(spacing: 10) {
                Button {
                    vm.isHealthSheetPresented = true
                } label: {
                    Image(systemName: "heart.text.square")
                        .font(.system(size: 17))
                        .foregroundStyle(palette.iconPrimary)
                        .frame(width: 36, height: 32)
                }
                .accessibilityLabel(l10n.healthTitle)

                Button {
                    vm.isGroupChatPresented = true
                } label: {
                    Image(systemName: "person.3.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(palette.iconPrimary)
                        .frame(width: 36, height: 32)
                }
                .accessibilityLabel(l10n.groupChatTitle)

                Button {
                    vm.toggleDarkMode()
                } label: {
                    Image(systemName: vm.isDarkMode ? "sun.max.fill" : "moon.fill")
                        .font(.system(size: 17))
                        .foregroundStyle(palette.iconPrimary)
                        .frame(width: 36, height: 32)
                }
                .accessibilityLabel(l10n.darkModeLabel)

                Button {
                    withAnimation { vm.isFullscreen = true }
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 16))
                        .foregroundStyle(palette.iconPrimary)
                        .frame(width: 36, height: 32)
                }
                .accessibilityLabel(l10n.zh ? "全屏" : "Full Screen")
            }
            .padding(.bottom, 8)
        }
        .frame(width: 54)
        .background(palette.railBg.ignoresSafeArea(edges: .vertical))
        .overlay(alignment: .trailing) {
            Rectangle().fill(palette.line).frame(width: 0.5).ignoresSafeArea(edges: .vertical)
        }
    }

    // MARK: - Main Web Area

    private var mainWebArea: some View {
        ZStack {
            palette.chatBg.ignoresSafeArea()

            if vm.accounts.isEmpty {
                emptyStateView
            } else {
                AccountWebViewContainer(webView: vm.activeWebView)
                    .ignoresSafeArea(edges: vm.isFullscreen ? .all : .bottom)
            }

            // Top loading progress bar
            if vm.loadProgress > 0.01 && vm.loadProgress < 0.99 {
                VStack {
                    ProgressView(value: vm.loadProgress)
                        .tint(palette.blue)
                        .scaleEffect(x: 1, y: 0.6, anchor: .top)
                    Spacer()
                }
            }

            // Floating draggable "Back to Muse" button on external URLs
            if vm.isShowingExternalPage {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        Button {
                            vm.backToMuse()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "arrow.uturn.backward")
                                    .font(.system(size: 13, weight: .semibold))
                                Text(l10n.backToMuse)
                                    .font(.system(size: 13, weight: .semibold))
                            }
                            .foregroundStyle(palette.textPrimary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(palette.fabBg)
                            .clipShape(Capsule())
                            .overlay(Capsule().strokeBorder(palette.blue, lineWidth: 1.2))
                            .shadow(color: .black.opacity(0.22), radius: 8, y: 4)
                        }
                        .offset(backBtnOffset)
                        .gesture(
                            DragGesture()
                                .onChanged { val in
                                    backBtnOffset = val.translation
                                }
                        )
                        .padding(.trailing, 16)
                        .padding(.bottom, 24)
                    }
                }
            }

            // Download progress banner
            if let dl = vm.activeDownload {
                VStack {
                    downloadBanner(dl)
                        .padding(.horizontal, 12)
                        .padding(.top, 8)
                    Spacer()
                }
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
    }

    private var emptyStateView: some View {
        VStack(spacing: 16) {
            ZStack {
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(palette.tileBg)
                    .frame(width: 72, height: 72)
                Text("m")
                    .font(.system(size: 36, weight: .bold, design: .rounded))
                    .foregroundStyle(palette.blue)
            }
            Text(l10n.emptyTitle)
                .font(.title3.weight(.semibold))
                .foregroundStyle(palette.textPrimary)
            Text(l10n.emptySub)
                .font(.subheadline)
                .foregroundStyle(palette.textMuted)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Button {
                vm.addAccount()
            } label: {
                Label(l10n.addAccount, systemImage: "plus")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 12)
                    .background(palette.blue)
                    .clipShape(Capsule())
            }
            .padding(.top, 6)

            Button {
                isSetupGuidePresented = true
            } label: {
                Label(l10n.setupGuideTitle, systemImage: "book.pages")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(palette.blue)
            }
        }
    }

    private var fullscreenRevealHandle: some View {
        VStack {
            Spacer()
            Button {
                withAnimation { vm.isFullscreen = false }
            } label: {
                RoundedRectangle(cornerRadius: 4)
                    .fill(palette.iconPrimary.opacity(0.45))
                    .frame(width: 6, height: 48)
                    .padding(.vertical, 16)
                    .padding(.horizontal, 6)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Spacer()
        }
        .gesture(
            DragGesture(minimumDistance: 16)
                .onEnded { val in
                    if val.translation.width > 24 {
                        withAnimation { vm.isFullscreen = false }
                    }
                }
        )
    }

    private func downloadBanner(_ dl: ActiveDownloadState) -> some View {
        HStack(spacing: 10) {
            Image(systemName: dl.isCompleted ? "checkmark.circle.fill" : (dl.errorMessage != nil ? "exclamationmark.triangle.fill" : "arrow.down.circle.fill"))
                .foregroundStyle(dl.isCompleted ? palette.green : (dl.errorMessage != nil ? palette.deleteRed : palette.blue))
                .font(.system(size: 18))

            VStack(alignment: .leading, spacing: 2) {
                Text(dl.fileName)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(1)
                if let err = dl.errorMessage {
                    Text(err)
                        .font(.caption2)
                        .foregroundStyle(palette.deleteRed)
                        .lineLimit(1)
                } else if let loc = dl.savedLocation {
                    Text(loc)
                        .font(.caption2)
                        .foregroundStyle(palette.textMuted)
                }
            }
            Spacer()
            if !dl.isCompleted && dl.errorMessage == nil {
                Button(l10n.cancel) {
                    vm.webPool.cancelCurrentDownload()
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(palette.deleteRed)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(palette.cardBg)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.line, lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
    }

    // MARK: - Slide-Over Account Drawer

    private var drawerPanel: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Text(l10n.accountsTitle)
                    .font(.headline)
                    .foregroundStyle(palette.textPrimary)
                Text("(\(vm.accounts.count))")
                    .font(.subheadline)
                    .foregroundStyle(palette.textMuted)
                Spacer()
                Button {
                    vm.toggleDarkMode()
                } label: {
                    Image(systemName: vm.isDarkMode ? "sun.max.fill" : "moon.fill")
                        .foregroundStyle(palette.iconPrimary)
                        .frame(width: 32, height: 32)
                }
                .accessibilityLabel(l10n.darkModeLabel)
                Button {
                    withAnimation { vm.isDrawerOpen = false }
                } label: {
                    Image(systemName: "chevron.left")
                        .foregroundStyle(palette.iconPrimary)
                        .frame(width: 32, height: 32)
                }
                .accessibilityLabel(l10n.closeAccountList)
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 10)

            // Search box
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(palette.textDim)
                    .font(.system(size: 14))
                TextField(l10n.searchPlaceholder, text: $vm.searchQuery)
                    .font(.subheadline)
                    .foregroundStyle(palette.textPrimary)
                    .autocorrectionDisabled()
                if !vm.searchQuery.isEmpty {
                    Button {
                        vm.searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(palette.textDim)
                            .font(.system(size: 14))
                    }
                    .accessibilityLabel(l10n.clearSearch)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(palette.inputBg)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(palette.line, lineWidth: 0.8)
            )
            .padding(.horizontal, 14)
            .padding(.bottom, 10)

            // Optional Accounts / Tasks segmented switch when Task Board is enabled
            if vm.taskBoardEnabled {
                HStack(spacing: 6) {
                    Button {
                        showingTasksTab = false
                    } label: {
                        Text(l10n.accountsTitle)
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(!showingTasksTab ? palette.blue.opacity(0.18) : palette.cardBg)
                            .foregroundStyle(!showingTasksTab ? palette.blue : palette.textMuted)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    Button {
                        showingTasksTab = true
                    } label: {
                        HStack(spacing: 4) {
                            Text(l10n.tasksTab)
                            if vm.taskSnapshot.activeCount > 0 {
                                Text("\(vm.taskSnapshot.activeCount)")
                                    .font(.caption2.weight(.bold))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(palette.blue)
                                    .foregroundStyle(.white)
                                    .clipShape(Capsule())
                            }
                        }
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .background(showingTasksTab ? palette.blue.opacity(0.18) : palette.cardBg)
                        .foregroundStyle(showingTasksTab ? palette.blue : palette.textMuted)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 8)
            }

            if vm.taskBoardEnabled && showingTasksTab {
                drawerTaskBoardList
            } else {
            // Account list with drag-to-reorder
            List {
                ForEach(vm.filteredAccounts) { acct in
                    drawerAccountRow(acct)
                        .listRowInsets(EdgeInsets(top: 4, leading: 10, bottom: 4, trailing: 10))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
                .onMove { from, to in
                    if vm.searchQuery.isEmpty {
                        vm.moveAccounts(fromOffsets: from, toOffset: to)
                    }
                }

                // Add Account Card
                Button {
                    vm.addAccount()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "plus")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(palette.blue)
                            .frame(width: 36, height: 36)
                            .background(palette.tileBg)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(l10n.addAccount)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(palette.textPrimary)
                            Text(l10n.addAccountSub)
                                .font(.caption)
                                .foregroundStyle(palette.textMuted)
                        }
                        Spacer()
                    }
                    .padding(10)
                    .background(palette.cardBg)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
                            .foregroundStyle(palette.line)
                    )
                }
                .buttonStyle(.plain)
                .listRowInsets(EdgeInsets(top: 6, leading: 10, bottom: 8, trailing: 10))
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            }

            Divider().background(palette.line)

            // Bottom Extended Tools, Global Settings & Footnote
            VStack(spacing: 8) {
                HStack(spacing: 6) {
                    drawerToolPill(icon: "heart.text.square", title: l10n.healthShortTitle) {
                        vm.isHealthSheetPresented = true
                    }
                    drawerToolPill(icon: "person.3.fill", title: l10n.groupChatShortTitle) {
                        vm.isGroupChatPresented = true
                    }
                    drawerToolPill(icon: "link", title: l10n.mergedPoolsTitle) {
                        vm.isMergedPoolSheetPresented = true
                    }
                }
                HStack(spacing: 6) {
                    drawerToolPill(icon: "puzzlepiece.extension", title: l10n.pluginsTitle) {
                        vm.isPluginsSheetPresented = true
                    }
                    drawerToolPill(icon: "folder.badge.person.crop", title: l10n.sharedSpaceTitle) {
                        vm.isSharedSpaceSheetPresented = true
                    }
                }
                Button {
                    vm.isGlobalSettingsPresented = true
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "gearshape.fill")
                            .foregroundStyle(palette.iconPrimary)
                        Text(l10n.globalSettings)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(palette.textPrimary)
                        Spacer()
                        if vm.latestRelease != nil {
                            Circle()
                                .fill(palette.deleteRed)
                                .frame(width: 8, height: 8)
                        }
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundStyle(palette.textDim)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(palette.cardBg)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)

                HStack(spacing: 5) {
                    Image(systemName: "lock.shield")
                        .font(.caption2)
                    Text(l10n.drawerFootnote)
                        .font(.caption2)
                }
                .foregroundStyle(palette.textDim)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .background(palette.drawerBg.ignoresSafeArea(edges: .vertical))
        .overlay(alignment: .trailing) {
            Rectangle().fill(palette.line).frame(width: 0.5).ignoresSafeArea(edges: .vertical)
        }
    }

    private var drawerTaskBoardList: some View {
        VStack(spacing: 0) {
            HStack {
                Text("\(l10n.tasksTab) (\(vm.taskSnapshot.totalCount))")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.textMuted)
                Spacer()
                if vm.taskSnapshot.totalCount > 0 {
                    Button(l10n.clearAllTasks) {
                        vm.clearAllTasks()
                    }
                    .font(.caption)
                    .foregroundStyle(palette.deleteRed)
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 6)

            if vm.taskSnapshot.tasks.isEmpty {
                Spacer()
                Text(l10n.noTasksEmpty)
                    .font(.caption)
                    .foregroundStyle(palette.textMuted)
                    .multilineTextAlignment(.center)
                    .padding()
                Spacer()
            } else {
                List(vm.taskSnapshot.tasks) { brief in
                    Button {
                        vm.openTask(brief)
                    } label: {
                        HStack(spacing: 8) {
                            Circle()
                                .fill(brief.state == .needsReview ? Color.orange : (brief.state == .running ? palette.blue : palette.green))
                                .frame(width: 8, height: 8)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(brief.title)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(palette.textPrimary)
                                    .lineLimit(1)
                                if let name = vm.accounts.first(where: { $0.id == brief.accountId })?.name {
                                    Text(name)
                                        .font(.caption2)
                                        .foregroundStyle(palette.textMuted)
                                }
                            }
                            Spacer()
                        }
                        .padding(8)
                        .background(palette.cardBg)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .listRowInsets(EdgeInsets(top: 3, leading: 10, bottom: 3, trailing: 10))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
        }
    }

    private func drawerToolPill(icon: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 13))
                    .foregroundStyle(palette.blue)
                Text(title)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 7)
            .background(palette.cardBg)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func drawerAccountRow(_ acct: Account) -> some View {
        let isActive = acct.id == vm.activeAccountId
        let health = AccountHealth.evaluate(account: acct, quota: vm.quotaStats(for: acct.id))
        let healthColor: Color = health.level == .good ? palette.green
            : (health.level == .attention ? palette.warning : palette.deleteRed)
        return HStack(alignment: .top, spacing: 11) {
            AccountAvatarView(
                account: acct,
                avatarStore: vm.avatarStore,
                palette: palette,
                size: 44,
                isActive: isActive
            )

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(acct.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(l10n.platformBadge)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(palette.blue)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(palette.blue.opacity(0.13))
                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                }

                HStack(spacing: 5) {
                    Circle().fill(healthColor).frame(width: 7, height: 7)
                    Text(acct.logged ? l10n.openConversationHint : l10n.notLoggedIn)
                        .font(.caption2)
                        .foregroundStyle(acct.logged ? palette.textMuted : palette.deleteRed)
                        .lineLimit(1)
                    if !acct.proxy.isEmpty {
                        Text(l10n.proxyBadge)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(palette.blue)
                    }
                    if !acct.tags.isEmpty {
                        Text(acct.tags.joined(separator: " / "))
                            .font(.caption2)
                            .foregroundStyle(palette.textDim)
                            .lineLimit(1)
                    }
                }

                if let percent = health.weeklyPercentUsed {
                    HStack(spacing: 7) {
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(palette.line.opacity(0.55))
                                Capsule()
                                    .fill(percent >= 100 ? palette.deleteRed
                                          : (percent >= 85 ? palette.warning : palette.green))
                                    .frame(width: max(4, geo.size.width * CGFloat(percent) / 100))
                            }
                        }
                        .frame(width: 64, height: 5)

                        Text(quotaLineText(health: health, percent: percent))
                            .font(.caption2.weight(.medium).monospacedDigit())
                            .foregroundStyle(percent >= 85 ? palette.warning : palette.textMuted)
                            .lineLimit(1)
                        Spacer(minLength: 2)
                        if let reset = health.resetDate {
                            Text(resetLineText(reset))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(palette.textDim)
                                .lineLimit(1)
                        }
                    }
                    .padding(.top, 1)
                } else {
                    Text(l10n.quotaUnknownShort)
                        .font(.caption2)
                        .foregroundStyle(palette.textDim)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .background(isActive ? palette.rowActive : palette.cardBg)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(isActive ? palette.blue.opacity(0.35) : palette.cardStroke, lineWidth: 0.8)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            vm.selectAccount(id: acct.id)
            withAnimation { vm.isDrawerOpen = false }
        }
        .contextMenu {
            Button {
                vm.editingAccount = acct
            } label: {
                Label(l10n.editAccount, systemImage: "slider.horizontal.3")
            }
            Button(role: .destructive) {
                deleteCandidate = acct
            } label: {
                Label(l10n.deleteAccountTitle, systemImage: "trash")
            }
        }
        .accessibilityLabel("\(acct.name), \(acct.logged ? l10n.loggedIn : l10n.notLoggedIn)")
    }

    private func quotaLineText(health: AccountHealth, percent: Int) -> String {
        var text = l10n.zh ? "已用 \(percent)%" : "\(percent)% used"
        if let topupLabel = health.quota?.topupLabel, !topupLabel.isEmpty {
            text += " · " + topupLabel
        } else if let balance = health.quota?.topupBalance, balance > 0 {
            text += l10n.zh ? " · +额外" : " · +extra"
        }
        return text
    }

    private func resetLineText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: l10n.zh ? "zh_CN" : "en_US")
        formatter.dateFormat = l10n.zh ? "M月d日重置" : "Resets MMM d"
        return formatter.string(from: date)
    }
}
