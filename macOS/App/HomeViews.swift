import SwiftUI
import AppKit
import StreamDriveCore

/// Callbacks into MenuModel. The views below hold no app state of their own, so the
/// same code renders in the app and in the offscreen snapshot harness.
struct HomeActions {
    var perform: (HomePresentation.Action) -> Void = { _ in }
    /// Setup's answer to where the files are: Settings, on that page.
    var addStorage: (StorageFocus) -> Void = { _ in }
    /// Settings, on the page a thing is managed on.
    var openSettings: (SettingsPage) -> Void = { _ in }
    /// A drive row's action, by the row's id (HomePresentation.selectedDriveID or the drive's state folder).
    var drive: (String, HomePresentation.Action) -> Void = { _, _ in }
    var checkAgain: () -> Void = {}
    var showHome: () -> Void = {}
    var editAppearance: () -> Void = {}
    var openExtensionSettings: () -> Void = {}
    var chooseStateFolder: () -> Void = {}
    var addToSidebar: () -> Void = {}
    /// One entry per drive that keeps its metadata URI in Keychain (CLI-created profiles).
    var credentialTargets: [CredentialTarget] = []
    var refresh: () -> Void = {}
    var quit: () -> Void = {}
    /// ParaAir Cloud plan actions; they run in Settings, where the plan sheet and errors show.
    var billing: (CloudBillingPresentation.Action) -> Void = { _ in }
    /// Sparkle's "Check for Updates…"; nil where the updater isn't available.
    var checkForUpdates: (() -> Void)?
    /// Get Help…, Copy Diagnostics and About ParaAir (Support.swift).
    var support = SupportActions()
}

struct CredentialTarget: Identifiable {
    let id: String
    let action: () -> Void
}

/// Values the views display beside the presentation.
struct HomeDetails {
    var driveIcon: NSImage?
    var storageSummary: String?
    var mountPath: String?
    var stateFolder: String
    var canEditAppearance = true
    var canChangeStateFolder = true
    var version = AppVersionText.current.line
}

// MARK: - Home window

/// One drive at a glance: the plane over its valley, what it is, how it is, and the one thing to do. The words and the
/// button sit at the bottom and the valley takes whatever room is left, so the window never has an empty part. What needs
/// attention is one line that opens its own step; everything that is set once lives in Settings.
struct DriveHomeContent: View {
    let input: HomeInputs
    let details: HomeDetails
    let actions: HomeActions
    /// ParaAir Cloud's sign-in for setup; without it, setup opens Settings for that too.
    var cloud: SetupCloud?
    /// The snapshot harness renders setup's steps without its welcome.
    var skipsWelcome = false
    @State private var showsDetails = false
    @State private var showsAttention = false
    /// What a sheet's button asked for. It runs once the sheet is gone: it may open another one (Review, the plan), and a
    /// window presents one at a time.
    @State private var afterSheet: (() -> Void)?

    static let width: CGFloat = 400
    /// More drives than this scroll.
    private static let listLimit = 4

    var body: some View {
        let presentation = HomePresentation.make(input)
        let glance = HomeGlance.make(presentation, input)
        // A Mac with no drive yet, or one whose drive waits for a step before it opens, is being set up; that has its own screens.
        Group {
            if presentation.steps.isEmpty, !glance.isNextStep {
                home(presentation, glance)
            } else {
                SetupView(input: input, presentation: presentation, glance: glance, actions: actions, cloud: cloud, skipsWelcome: skipsWelcome)
            }
        }
        .airSurface()
        .frame(minWidth: 400, minHeight: 520)
    }

    private func home(_ presentation: HomePresentation, _ glance: HomeGlance) -> some View {
        let listsDrives = !presentation.drives.isEmpty
        return VStack(spacing: 0) {
            AirScene(mood: StatusLabel.mood(presentation.status.tone), planeShare: 0.26)
                // The switch's picture takes room the valley gives up, so the drives below it still fit.
                .frame(minHeight: glance.pictured ? 110 : 180, maxHeight: .infinity).airHorizonFade()
            VStack(spacing: Air.Space.section) {
                DriveHero(name: listsDrives ? "ParaAir" : input.driveName ?? "ParaAir", icon: listsDrives ? nil : details.driveIcon,
                          // Every drive's state is on its own row; a summary over them would only say it twice.
                          showsStatus: !listsDrives || presentation.showsPrimary,
                          presentation: presentation, glance: glance, actions: actions) { showsDetails = true }
                if listsDrives { drives(presentation.drives) }
                attention(glance)
            }
            .frame(maxWidth: Self.width)
            .padding(.horizontal, Air.Space.page)
            .padding(.top, Air.Space.md)
            .padding(.bottom, Air.Space.page)
        }
        .ignoresSafeArea(edges: .top)
        .airAnimation(value: Self.motionKey(presentation))
        .toolbar {
            // With the title gone, only a spacer keeps the button on the trailing edge.
            if #available(macOS 26.0, *) { ToolbarSpacer(.flexible) } else { ToolbarItem { Spacer() } }
            ToolbarItem(placement: .primaryAction) {
                Button { actions.openSettings(.general) } label: { Label("Settings", systemImage: "gearshape") }.help("Settings")
            }
        }
        .sheet(isPresented: $showsDetails, onDismiss: runAfterSheet) {
            DetailsSheet(presentation: presentation, glance: glance, actions: actions) { afterSheet = $0 }
        }
        .sheet(isPresented: $showsAttention, onDismiss: runAfterSheet) { AttentionSheet(items: glance.items, actions: actions) { afterSheet = $0 } }
    }

    private func runAfterSheet() {
        let next = afterSheet
        afterSheet = nil
        next?()
    }

    @ViewBuilder private func drives(_ rows: [HomePresentation.DriveRow]) -> some View {
        let list = AirRows { ForEach(rows) { DriveListRow(row: $0, perform: actions.drive) } }
        if rows.count > Self.listLimit {
            ScrollView { list }.frame(height: CGFloat(Self.listLimit) * 66 + 33).scrollBounceBehavior(.basedOnSize)
        } else {
            list
        }
    }

    @ViewBuilder private func attention(_ glance: HomeGlance) -> some View {
        let updates = input.updateTitle != nil && actions.checkForUpdates != nil
        if !glance.items.isEmpty || updates {
            AirRows(symbols: true) {
                if !glance.items.isEmpty {
                    AttentionLine(items: glance.items) {
                        if glance.items.count == 1, glance.items[0].pageExplains, let page = glance.items[0].page { actions.openSettings(page) } else { showsAttention = true }
                    }
                }
                if updates { UpdateReadyRow(title: input.updateTitle ?? "", install: actions.checkForUpdates ?? {}) }
            }
            .airArrival()
        }
    }

    /// What changes the layout: the status and the lists' members.
    static func motionKey(_ presentation: HomePresentation) -> [String] {
        [presentation.status.title, presentation.status.detail, presentation.primary.title]
            + presentation.drives.map { "\($0.id):\($0.stateTitle)" } + presentation.notices.map(\.id)
    }
}

/// The name, the state, one line at most, and the action, each with room around it.
private struct DriveHero: View {
    let name: String
    let icon: NSImage?
    let showsStatus: Bool
    let presentation: HomePresentation
    let glance: HomeGlance
    let actions: HomeActions
    let explain: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            // Someone's own drive icon sits with the name; the plane above is ParaAir's.
            if icon != nil { DriveMark(icon: icon, mood: .calm, size: 52).padding(.bottom, Air.Space.lg) }
            VStack(spacing: 10) {
                Text(name).airDisplay(Air.Size.hero)
                    .lineLimit(1).truncationMode(.middle).minimumScaleFactor(0.8)
                if showsStatus { StatusLine(title: glance.title, tone: presentation.status.tone).font(.title3) }
            }
            .accessibilityElement(children: .combine)
            if showsStatus, let line = glance.line {
                Text(line).foregroundStyle(Air.quiet).fixedSize(horizontal: false, vertical: true).padding(.top, Air.Space.sm)
            }
            // "Use the switch pictured here": the picture is here.
            if showsStatus, glance.pictured { SwitchPicture().padding(.top, Air.Space.md) }
            if let note = glance.note {
                Text(note).font(.callout).foregroundStyle(Air.quiet).fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled).padding(.top, Air.Space.sm)
            }
            if presentation.showsPrimary {
                ActionRow(presentation: presentation, actions: actions, explain: glance.more == nil ? nil : explain)
                    .controlSize(.extraLarge).padding(.top, Air.Space.page)
            }
            // The full wording is one click away whenever there is more than the words above, whatever buttons the row has.
            if glance.more != nil, !(presentation.showsPrimary && ActionRow.drawsExplain(presentation)) {
                AirButton("What’s wrong, and what to do", label: glance.moreTitle, action: explain).buttonStyle(.airText)
                    .padding(.top, Air.Space.md)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
    }
}

/// The first thing that needs attention, or how many there are: one line that leads to where it is dealt with.
private struct AttentionLine: View {
    let items: [HomeGlance.Item]
    let open: () -> Void

    var body: some View {
        let worst = items.first { $0.tone == .problem } ?? items.first { $0.tone == .attention } ?? items[0]
        Button(action: open) {
            HStack(spacing: 0) {
                AirRowSymbol(name: StatusLabel.symbol(worst.tone), color: StatusLabel.color(worst.tone))
                Text(items.count == 1 ? worst.title : "\(items.count) things need attention")
                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: Air.Space.md)
                AirChevron(open: false)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Sheets

/// Why the drive is in this state and how to get it out of it: the picture, the steps, and the button that starts them.
struct DetailsSheet: View {
    let presentation: HomePresentation
    let glance: HomeGlance
    let actions: HomeActions
    /// Runs something once this sheet has closed.
    var then: (@escaping () -> Void) -> Void = { $0() }
    @Environment(\.dismiss) private var dismiss

    /// The full text; with steps, only what macOS said about this attempt, since the steps are the rest of it.
    private var explanation: String? {
        guard !glance.steps.isEmpty else { return glance.more }
        let said = glance.more?.replacingOccurrences(of: HomeGlance.named(presentation.status.detail), with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        return said?.isEmpty == false ? said : nil
    }

    var body: some View {
        AirSheet(title: glance.steps.isEmpty ? glance.title : "Let’s get you connected", width: 440) {
            if presentation.showsSwitchPicture { SwitchPicture() }
            if !glance.steps.isEmpty {
                VStack(alignment: .leading, spacing: Air.Space.md) {
                    ForEach(Array(glance.steps.enumerated()), id: \.offset) { index, step in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Image(systemName: "\(index + 1).circle.fill").foregroundStyle(Air.accent).accessibilityLabel("Step \(index + 1)")
                            Text(step).fixedSize(horizontal: false, vertical: true).help(HomeGlance.named(presentation.status.detail))
                        }
                    }
                }
            }
            if let more = explanation {
                Text(more).foregroundStyle(Air.quiet).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
        } actions: {
            Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            let primary = presentation.primary
            if presentation.showsPrimary, primary.enabled {
                let short = HomeGlance.button(primary.action, primary.title)
                AirButton(primary.title, label: short.label) { then { actions.perform(primary.action) }; dismiss() }
                    .buttonStyle(.airProminent).keyboardShortcut(.defaultAction)
            }
        }
    }
}

/// Everything that needs attention, one after another: what it is, why, and its fix.
struct AttentionSheet: View {
    let items: [HomeGlance.Item]
    let actions: HomeActions
    /// Runs something once this sheet has closed.
    var then: (@escaping () -> Void) -> Void = { $0() }
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        AirSheet(title: items.count == 1 ? items[0].title : "Needs attention", width: 460) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                if index > 0 { AirHairline() }
                HStack(alignment: .top, spacing: 0) {
                    AirRowSymbol(name: StatusLabel.symbol(item.tone), color: StatusLabel.color(item.tone)).padding(.top, 1)
                    VStack(alignment: .leading, spacing: 6) {
                        if items.count > 1 || item.more == nil { Text(item.title).fontWeight(.medium).fixedSize(horizontal: false, vertical: true) }
                        if let more = item.more {
                            Text(more).foregroundStyle(Air.quiet).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                        }
                        fix(item)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        } actions: {
            Button("Done") { dismiss() }.buttonStyle(.airProminent).keyboardShortcut(.defaultAction)
        }
    }

    @ViewBuilder private func fix(_ item: HomeGlance.Item) -> some View {
        if let action = item.action, let title = item.actionTitle {
            AirButton(title, label: HomeGlance.button(action, title).label) { then { actions.perform(action) }; dismiss() }.padding(.top, 6)
        } else if let page = item.page {
            AirButton("Open \(page.title) in Settings", label: "Manage") { then { actions.openSettings(page) }; dismiss() }.padding(.top, 6)
        }
    }
}

// MARK: - Menu bar panel

/// The same drive as a Control Center module: its state, the action it needs, and a row into the window. Its menu holds
/// Settings, help and Quit. The background is the system's own.
struct MenuBarPanel: View {
    let input: HomeInputs
    let details: HomeDetails
    let actions: HomeActions

    var body: some View {
        let presentation = HomePresentation.make(input)
        let glance = HomeGlance.make(presentation, input)
        let listsDrives = !presentation.drives.isEmpty
        let urgent = glance.items.filter { $0.tone == .problem || $0.tone == .attention }
        // One thing that needs attention, with its own button: its words and the button are here, as in the window.
        let inline = urgent.count == 1 && urgent[0].action != nil && urgent[0].actionTitle != nil ? urgent.first : nil
        VStack(alignment: .leading, spacing: Air.Space.lg) {
            HStack(spacing: Air.Space.md) {
                DriveMark(icon: listsDrives ? nil : details.driveIcon, mood: StatusLabel.mood(presentation.status.tone), size: 42)
                VStack(alignment: .leading, spacing: 3) {
                    Text(listsDrives ? "ParaAir" : input.driveName ?? "ParaAir")
                        .font(.headline).lineLimit(1).truncationMode(.middle)
                    if listsDrives, !presentation.showsPrimary {
                        Text("\(presentation.drives.count) drives").font(.subheadline).foregroundStyle(Air.quiet)
                    } else {
                        // A new drive's next step reads calmly; a drive that worked and needs its switch, its OK or a reopen warns.
                        StatusLine(title: glance.title, tone: glance.isNewDriveStep ? .neutral : presentation.status.tone).font(.subheadline)
                    }
                }
                .accessibilityElement(children: .combine)
                Spacer(minLength: Air.Space.sm)
                menu
            }
            if let line = glance.line {
                Text(line).foregroundStyle(Air.quiet).fixedSize(horizontal: false, vertical: true).help(glance.more ?? "")
            }
            if glance.pictured { SwitchPicture() }
            // macOS's own words about the mount that failed: they say what to fix, so they are read, not hovered.
            if let said = glance.said {
                Text(said).font(.callout).foregroundStyle(Air.quiet).lineLimit(5).fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled).help(said)
            }
            if let note = glance.note {
                Text(note).font(.callout).foregroundStyle(Air.quiet).fixedSize(horizontal: false, vertical: true)
            }
            if presentation.showsPrimary { ActionRow(presentation: presentation, actions: actions, fills: true).controlSize(.large) }
            if listsDrives {
                VStack(spacing: 14) { ForEach(presentation.drives) { DriveListRow(row: $0, perform: actions.drive) } }
            }
            VStack(alignment: .leading, spacing: Air.Space.md) {
                AirHairline()
                if let inline {
                    PanelNotice(item: inline, actions: actions)
                } else if !urgent.isEmpty {
                    // Several, or one with no button of its own: the window explains each and has its fix.
                    AttentionLine(items: urgent, open: actions.showHome)
                }
                if input.updateTitle != nil, let install = actions.checkForUpdates {
                    UpdateReadyRow(title: input.updateTitle ?? "", install: install)
                }
                Button("Open ParaAir", action: actions.showHome).buttonStyle(.airRow)
                    .padding(.horizontal, -Air.Space.sm).padding(.vertical, -5)
            }
        }
        .padding(18)
        .frame(width: 308)
        .airSurface(paper: false)
    }

    private var menu: some View {
        Menu { AppMenuItems(actions: actions) } label: { Image(systemName: "ellipsis").frame(width: 12, height: 12) }
            .menuStyle(.button)
            .buttonStyle(.airGlass)
            .buttonBorderShape(.circle)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("More")
            .help("More")
    }
}

/// The one thing that needs attention, in the panel: what it is, a line on why, and its button.
private struct PanelNotice: View {
    let item: HomeGlance.Item
    let actions: HomeActions

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            AirRowSymbol(name: StatusLabel.symbol(item.tone), color: StatusLabel.color(item.tone)).padding(.top, 1)
            VStack(alignment: .leading, spacing: 6) {
                Text(item.title).fixedSize(horizontal: false, vertical: true)
                if let text = item.line ?? item.more {
                    Text(text).font(.callout).foregroundStyle(Air.quiet).lineLimit(4).fixedSize(horizontal: false, vertical: true)
                        .help(item.more ?? text)
                }
                if let action = item.action, let title = item.actionTitle {
                    AirButton(title, label: HomeGlance.button(action, title).label) { actions.perform(action) }
                        .controlSize(.small).padding(.top, 2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .airArrival()
        .accessibilityElement(children: .contain)
    }
}

/// What is always one click away, from the menu bar panel and from setup.
struct AppMenuItems: View {
    let actions: HomeActions

    var body: some View {
        Button("Settings…", systemImage: "gearshape") { actions.openSettings(.general) }.keyboardShortcut(",")
        if let check = actions.checkForUpdates { Button("Check for Updates…", systemImage: "arrow.down.circle", action: check) }
        Divider()
        Button("Get Help…", systemImage: "questionmark.circle", action: actions.support.getHelp)
        Button("About ParaAir", systemImage: "info.circle", action: actions.support.showAbout)
        Divider()
        Button("Quit ParaAir", action: actions.quit).keyboardShortcut("q")
    }
}

// MARK: - Shared pieces

/// The drive's own icon when someone chose one, else a small window onto the plane and its valley.
private struct DriveMark: View {
    let icon: NSImage?
    let mood: AirScene.Mood
    let size: CGFloat

    var body: some View {
        Group {
            if let icon {
                Image(nsImage: icon).resizable().scaledToFit()
            } else {
                let shape = RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
                AirScene(mood: mood, tile: true, planeShare: 0.56)
                    .clipShape(shape)
                    .overlay(shape.strokeBorder(.white.opacity(0.22), lineWidth: 0.5))
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// The state: its tone's symbol, or the system's spinner while work is under way, then a few words.
private struct StatusLine: View {
    let title: String
    let tone: HomePresentation.Tone

    var body: some View {
        HStack(spacing: 5) {
            if tone == .working {
                ProgressView().controlSize(.mini).accessibilityHidden(true)
            } else if tone != .neutral {
                Image(systemName: StatusLabel.symbol(tone))
                    .imageScale(.small)
                    .foregroundStyle(StatusLabel.color(tone))
                    .contentTransition(.symbolEffect(.replace))
                    .accessibilityHidden(true)
            }
            Text(title).foregroundStyle(Air.quiet).contentTransition(.opacity)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A tone's symbol, colour and light.
enum StatusLabel {
    static func symbol(_ tone: HomePresentation.Tone) -> String {
        switch tone {
        case .good: return "checkmark.circle.fill"
        case .working: return "clock.fill"
        case .attention: return "exclamationmark.triangle.fill"
        case .problem: return "exclamationmark.octagon.fill"
        case .neutral: return "info.circle"
        }
    }

    static func color(_ tone: HomePresentation.Tone) -> Color {
        switch tone {
        case .good: return Air.good
        case .working, .neutral: return Air.quiet
        case .attention: return Air.attention
        case .problem: return Air.problem
        }
    }

    static func mood(_ tone: HomePresentation.Tone) -> AirScene.Mood {
        switch tone {
        case .good: return .good
        case .working, .neutral: return .calm
        case .attention: return .attention
        case .problem: return .problem
        }
    }
}

/// The one main action, and at most one beside it. `fills` spreads them over the panel's width. After a mount that failed,
/// trying again leads, and the fix (System Settings, step by step) is the action beside it.
struct ActionRow: View {
    let presentation: HomePresentation
    let actions: HomeActions
    var fills = false
    /// Opens the details sheet, where the screen has one.
    var explain: (() -> Void)?

    var body: some View {
        if presentation.offersTryAgain { retry } else { actionsFor(presentation.primary) }
    }

    /// The row draws `explain` itself (Fix beside Retry, Details beside a lone main button); otherwise the screen offers it.
    static func drawsExplain(_ presentation: HomePresentation) -> Bool {
        presentation.offersTryAgain || presentation.primary.enabled && !presentation.offersCheckAgain && !presentation.offersOpenInFinder
    }

    private var retry: some View {
        AirGlassGroup {
            HStack(spacing: 10) {
                AirButton("Try Again", label: "Retry", symbol: "arrow.clockwise", fills: fills) { actions.perform(.connectDrive) }
                    .buttonStyle(.airProminent).keyboardShortcut(.defaultAction)
                if let explain {
                    AirButton("Show how to fix it", label: "Fix", symbol: "wrench.and.screwdriver", fills: fills, action: explain).buttonStyle(.airGlass)
                } else {
                    let short = HomeGlance.button(presentation.primary.action, presentation.primary.title)
                    AirButton(presentation.primary.title, label: "Settings", symbol: short.symbol, fills: fills) { actions.perform(presentation.primary.action) }
                        .buttonStyle(.airGlass)
                }
            }
        }
    }

    @ViewBuilder private func actionsFor(_ primary: HomePresentation.Primary) -> some View {
        // Under way, the state above already says so with a spinner: a disabled button would only repeat it.
        if primary.enabled || presentation.offersCheckAgain || presentation.offersOpenInFinder {
            AirGlassGroup {
                HStack(spacing: 10) {
                    if primary.enabled {
                        let short = HomeGlance.button(primary.action, primary.title)
                        AirButton(primary.title, label: short.label, symbol: short.symbol, fills: fills) { actions.perform(primary.action) }
                            .buttonStyle(.airProminent)
                            .keyboardShortcut(.defaultAction)
                    }
                    Group {
                        if presentation.offersCheckAgain {
                            AirButton("Check Again", label: "Check", symbol: "arrow.clockwise", fills: fills, action: actions.checkAgain)
                        }
                        if presentation.offersOpenInFinder {
                            AirButton("Open in Finder", label: "Open", symbol: "folder", fills: fills) { actions.perform(.openInFinder) }
                        }
                        if let explain, Self.drawsExplain(presentation) {
                            AirButton("Why, and what to do", label: "Details", fills: fills, action: explain)
                        }
                    }
                    .buttonStyle(.airGlass)
                }
            }
        }
    }
}

/// Opens an explanation in place.
struct MoreButton: View {
    let title: String
    @Binding var open: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button { withAnimation(reduceMotion ? nil : AirMotion.settle) { open.toggle() } } label: {
            HStack(spacing: 5) { Text(title); AirChevron(open: open) }
        }
        .buttonStyle(.airText)
        .accessibilityValue(open ? "Expanded" : "Collapsed")
    }
}

/// One drive: its name, its state, and the one action that state needs. Why it needs attention opens from its state; where it
/// is stored is its tooltip and in its menu.
struct DriveListRow: View {
    let row: HomePresentation.DriveRow
    let perform: (String, HomePresentation.Action) -> Void
    @State private var confirmingRemoval = false
    @State private var showsIssue = false

    var body: some View {
        HStack(spacing: Air.Space.md) {
            VStack(alignment: .leading, spacing: Air.Space.xs) {
                Text(row.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                state
            }
            .help(row.storage)
            Spacer(minLength: Air.Space.sm)
            action
        }
        .airArrival()
        .accessibilityElement(children: .contain)
        .contextMenu {
            Text(row.storage)
            if row.removable { Button("Remove from List…") { confirmingRemoval = true } }
        }
        .confirmationDialog("Remove \(row.name) from ParaAir?", isPresented: $confirmingRemoval, titleVisibility: .visible) {
            Button("Remove from List", role: .destructive) { perform(row.id, .removeFromList) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("ParaAir stops listing, connecting and renewing this drive. Its files in storage and its state folder on this Mac stay; "
                 + "choosing that folder in Settings > Advanced brings it back.")
        }
    }

    @ViewBuilder private var state: some View {
        let line = StatusLine(title: row.stateTitle, tone: row.tone).font(.subheadline).lineLimit(1)
        if let issue = row.issue {
            Button { showsIssue = true } label: {
                HStack(spacing: 5) { line; AirChevron(open: false) }.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Shows why")
            .popover(isPresented: $showsIssue, arrowEdge: .bottom) {
                Text(HomeGlance.named(issue)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled).padding(18).frame(width: 280, alignment: .leading)
            }
        } else {
            line
        }
    }

    @ViewBuilder private var action: some View {
        if row.removable {
            Menu {
                Button("Remove from List…") { confirmingRemoval = true }
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.button).buttonStyle(.airText).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("More for \(row.name)")
        }
        if let action = row.action, let title = row.actionTitle {
            Group {
                if action == .openInFinder {
                    Button { perform(row.id, action) } label: { Image(systemName: "folder") }
                        .buttonBorderShape(.circle)
                        .help(title)
                } else {
                    Button(HomeGlance.button(action, title).label) { perform(row.id, action) }
                        .help(row.switchesFolder ? "Shows \(row.name)’s state folder in ParaAir, then opens Settings." : title)
                }
            }
            .accessibilityLabel("\(title): \(row.name)")
            .controlSize(.small)
            .disabled(!row.enabled)
        }
    }
}

/// A gentle update reminder: the update a scheduled check found, and the button that brings Sparkle's install window to
/// the front.
struct UpdateReadyRow: View {
    let title: String
    let install: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            AirRowSymbol(name: "arrow.down.circle.fill", color: Air.good)
            Text("Update available").help("\(title) is ready to install.")
            Spacer(minLength: 0)
            AirButton("Install \(title)", label: "Update", action: install).controlSize(.small)
        }
        .airArrival()
        .accessibilityElement(children: .contain)
    }
}

/// The top of every Settings page while the drive needs something: the home window's few words and its main button, so a
/// problem shows wherever someone is looking.
struct SettingsBanner: View {
    let banner: HomeGlance.Banner
    let actions: HomeActions
    /// A page of this window.
    let openPage: (SettingsPage) -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Air.Radius.sheet, style: .continuous)
        HStack(alignment: .center, spacing: Air.Space.md) {
            Image(systemName: StatusLabel.symbol(banner.tone)).font(.title3).foregroundStyle(StatusLabel.color(banner.tone))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(banner.title).fontWeight(.medium).fixedSize(horizontal: false, vertical: true)
                if let line = banner.line {
                    Text(line).font(.callout).foregroundStyle(Air.quiet).fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: Air.Space.sm)
            button
        }
        .padding(.horizontal, Air.Space.lg).padding(.vertical, Air.Space.md)
        .background(Air.card, in: shape)
        .overlay(shape.strokeBorder(Air.cardEdge))
        .accessibilityElement(children: .contain)
        .airArrival()
    }

    @ViewBuilder private var button: some View {
        if let action = banner.action, let title = banner.actionTitle {
            let label = action == .connectDrive && title == "Try Again" ? "Retry" : HomeGlance.button(action, title).label
            AirButton(title, label: label) { actions.perform(action) }.buttonStyle(.airProminent)
        } else if let page = banner.page {
            AirButton("Open \(page.title) in Settings", label: "Manage") { openPage(page) }
        } else if banner.showsHome {
            AirButton("Show in the ParaAir window", label: "Show", action: actions.showHome)
        }
    }
}

/// A full notice, for the settings screens, where someone came to read it.
struct NoticeRow: View {
    let notice: HomePresentation.Notice

    var body: some View {
        Label {
            Text(notice.text).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        } icon: {
            Image(systemName: StatusLabel.symbol(notice.tone)).foregroundStyle(StatusLabel.color(notice.tone))
        }
        .font(.callout)
        .airArrival()
    }
}

/// Pictures the home window shows. The snapshot harness points them at the repository's copies.
enum HomeImages {
    /// The owner's screenshot of System Settings (macOS 27): File System Extensions with ParaAir file system on.
    static var extensionSwitch: NSImage? = Bundle.main.url(forResource: "ExtensionSwitch", withExtension: "png").flatMap(load)

    /// A 2x screenshot shown at its point size.
    static func load(_ url: URL) -> NSImage? {
        guard let image = NSImage(contentsOf: url), let rep = image.representations.first else { return nil }
        image.size = NSSize(width: CGFloat(rep.pixelsWide) / 2, height: CGFloat(rep.pixelsHigh) / 2)
        return image
    }
}
