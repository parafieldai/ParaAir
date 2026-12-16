import SwiftUI
import AppKit
import StreamDriveCore

/// Where a person keeps their files: setup's question.
enum StorageFocus { case cloud, own }

/// ParaAir Cloud's sign-in, for setup to run in its own window: the app's account model, and what happens once its drive
/// is ready. The same model and calls as Settings.
struct SetupCloud {
    let account: CloudAccountModel
    let driveReady: (URL) -> Void
    /// ParaAir Cloud is already chosen, for the snapshot harness.
    var chosen = false
}

/// Setting up a Mac with no drive yet, or a drive's last step before it opens (Login Items, the free trial), as a new iPhone does it: one question on a screen, one button to answer it, and
/// dots for how far along it is. `HomePresentation` still decides what comes next and what each button does; this only
/// gives each of its steps a screen. What isn't part of setup stays in the toolbar's menu.
struct SetupView: View {
    let input: HomeInputs
    let presentation: HomePresentation
    let glance: HomeGlance
    let actions: HomeActions
    var cloud: SetupCloud?
    /// Setup's first screen, shown once on a Mac.
    static let welcomedKey = "setupWelcomed"
    @AppStorage(Self.welcomedKey) private var welcomed = false
    /// The snapshot harness renders the step behind the welcome.
    var skipsWelcome = false

    enum Screen: Equatable { case welcome, turnOn, storage, signIn, create, other }

    var body: some View {
        if let cloud {
            CloudWatcher(account: cloud.account) { SetupScreens(setup: self, cloudStarted: $0) }
        } else {
            SetupScreens(setup: self, cloudStarted: false)
        }
    }

    fileprivate var greets: Bool { !welcomed && !skipsWelcome && !input.hasDrive && input.readyConnectionName == nil }
    fileprivate func start() { welcomed = true }

    /// Follows the account model, so a sign-in under way keeps its screen.
    private struct CloudWatcher<Content: View>: View {
        @ObservedObject var account: CloudAccountModel
        @ViewBuilder let content: (Bool) -> Content

        var body: some View {
            // One view whatever the phase: two branches would be two views, and the first one leaving would end the sign-in.
            content(started)
        }

        private var started: Bool {
            switch account.phase {
            // Only a sign-in under way or its drive choice: an account already signed in with no drive here is a fresh
            // start, whose question (and its Back) comes first.
            case .signingIn, .choosingDrive: true
            case .notConfigured, .signedOut, .failed, .signedIn: false
            }
        }
    }
}

private struct SetupScreens: View {
    let setup: SetupView
    let cloudStarted: Bool
    @State private var choseCloud: Bool
    @State private var showsMore = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(setup: SetupView, cloudStarted: Bool) {
        self.setup = setup; self.cloudStarted = cloudStarted
        _choseCloud = State(initialValue: setup.cloud?.chosen ?? false)
    }

    private var input: HomeInputs { setup.input }
    private var actions: HomeActions { setup.actions }
    private var glance: HomeGlance { setup.glance }
    private var primary: HomePresentation.Primary { setup.presentation.primary }

    private var screen: SetupView.Screen {
        if setup.greets { return .welcome }
        switch primary.action {
        case .openSystemSettings: return .turnOn
        case .addStorage: return setup.cloud != nil && (choseCloud || cloudStarted) ? .signIn : .storage
        case .createDrive: return .create
        default: return .other
        }
    }

    var body: some View {
        let screen = self.screen
        VStack(spacing: 0) {
            // The valley takes the room the question leaves, so the question and its answer always sit together below it.
            AirScene(mood: screen == .welcome ? .good : StatusLabel.mood(setup.presentation.status.tone), planeShare: 0.27)
                .frame(minHeight: 130, maxHeight: screen == .signIn ? 150 : .infinity).airHorizonFade()
            VStack(spacing: Air.Space.page) {
                VStack(spacing: 10) {
                    Text(title(screen)).airDisplay(Air.Size.hero)
                    if let line = line(screen) {
                        Text(line).font(.title3).foregroundStyle(Air.quiet).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .multilineTextAlignment(.center)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
                content(screen)
                notices
            }
            .frame(maxWidth: DriveHomeContent.width, maxHeight: screen == .signIn ? .infinity : nil, alignment: .top)
            .padding(.horizontal, Air.Space.page)
            .padding(.top, Air.Space.md)
            .id(screen)
            // The next question comes from where reading goes, and the answered one leaves the other way.
            .transition(reduceMotion ? .opacity : .asymmetric(insertion: .offset(x: 40).combined(with: .opacity),
                                                              removal: .offset(x: -40).combined(with: .opacity)))
            footer(screen)
        }
        .ignoresSafeArea(edges: .top)
        .airAnimation(.smooth(duration: 0.45), value: screen)
        .airAnimation(value: showsMore)
        // A step tried once that didn't take opens its directions, unless its picture says it: the picture comes first, and
        // both don't fit the window.
        .onAppear { if glance.opensDetails, !glance.pictured { showsMore = true } }
        // Closing the window gives up on a sign-in started here and still waiting for the browser, as closing Settings does.
        .onDisappear { setup.cloud?.account.cancelSignIn(startedIn: .setup) }
        .onChange(of: glance.title) { showsMore = glance.opensDetails && !glance.pictured }
        .toolbar {
            if #available(macOS 26.0, *) { ToolbarSpacer(.flexible) } else { ToolbarItem { Spacer() } }
            ToolbarItem(placement: .primaryAction) {
                Menu { AppMenuItems(actions: actions) } label: { Label("More", systemImage: "ellipsis") }.menuIndicator(.hidden)
            }
        }
    }

    // MARK: - Words

    private func title(_ screen: SetupView.Screen) -> String {
        switch screen {
        case .welcome: "Welcome to ParaAir"
        case .storage: "Where are your files?"
        case .signIn: "ParaAir Cloud"
        case .create: "Create your drive"
        case .turnOn, .other: glance.title
        }
    }

    private func line(_ screen: SetupView.Screen) -> String? {
        switch screen {
        case .welcome: "Open huge files in Finder, without downloading them first."
        case .storage: "You can change this later."
        case .signIn: nil
        case .create: input.readyConnectionName.map { "\($0) is ready." }
        case .turnOn, .other: glance.line
        }
    }

    // MARK: - The question

    @ViewBuilder private func content(_ screen: SetupView.Screen) -> some View {
        switch screen {
        case .welcome, .create:
            EmptyView()
        case .turnOn:
            VStack(spacing: Air.Space.lg) {
                if setup.presentation.showsSwitchPicture { SwitchPicture() }
                if let more = glance.more {
                    MoreButton(title: "Need help?", open: $showsMore)
                    if showsMore { explanation(more) }
                }
            }
        case .storage:
            VStack(spacing: Air.Space.md) {
                SetupChoice(title: "ParaAir Cloud", line: "Ready in a minute. Nothing to configure.", symbol: "cloud.fill") {
                    if setup.cloud != nil { choseCloud = true } else { actions.addStorage(.cloud) }
                }
                SetupChoice(title: "My Storage", line: "R2, B2, Amazon S3 or a NAS.", symbol: "externaldrive.fill") {
                    actions.addStorage(.own)
                }
            }
        case .signIn:
            if let cloud = setup.cloud {
                ScrollView { CloudAccountSection(model: cloud.account, window: .setup, onDriveReady: cloud.driveReady) }.scrollBounceBehavior(.basedOnSize)
            }
        case .other:
            if let more = glance.more {
                MoreButton(title: glance.moreTitle, open: $showsMore)
                if showsMore { explanation(more) }
            }
        }
    }

    private func explanation(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(Air.quiet)
            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            .padding(Air.Space.lg)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Air.card, in: .rect(cornerRadius: Air.Radius.sheet, style: .continuous))
            .airArrival()
    }

    /// Something else that needs attention during setup (another copy of ParaAir, an update): each says what it is, and its
    /// own button deals with it.
    @ViewBuilder private var notices: some View {
        let update = input.updateTitle != nil && actions.checkForUpdates != nil
        if !glance.items.isEmpty || update {
            AirRows(symbols: true) {
                ForEach(glance.items) { SetupNotice(item: $0, actions: actions) }
                if update { UpdateReadyRow(title: input.updateTitle ?? "", install: actions.checkForUpdates ?? {}) }
            }
        }
    }

    // MARK: - The answer

    private func footer(_ screen: SetupView.Screen) -> some View {
        VStack(spacing: Air.Space.xl) {
            Group {
                switch screen {
                case .welcome:
                    AirButton("Get started", label: "Get Started", action: setup.start)
                        .buttonStyle(.airProminent).keyboardShortcut(.defaultAction)
                case .storage:
                    EmptyView()
                case .signIn:
                    if !cloudStarted { Button("Back") { choseCloud = false }.buttonStyle(.airText) }
                case .turnOn, .create, .other:
                    if setup.presentation.status.tone == .working, !primary.enabled || primary.busy {
                        ProgressView().controlSize(.small).accessibilityLabel(setup.presentation.status.title)
                    }
                    ActionRow(presentation: setup.presentation, actions: actions)
                }
            }
            .controlSize(.extraLarge)
            dots(screen)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, Air.Space.page)
    }

    /// One dot for each of setup's steps: filled up to the one on screen.
    @ViewBuilder private func dots(_ screen: SetupView.Screen) -> some View {
        // Once the drive exists only the last step is left: opening it in Finder.
        let steps = setup.presentation.steps, count = steps.isEmpty ? 4 : steps.count
        let current = steps.isEmpty ? count - 1 : steps.firstIndex { $0.state == .current } ?? 0
        // A drive that worked before and needs its switch again isn't partway through setup.
        if screen != .welcome, !(screen == .turnOn && input.hasDrive) {
            HStack(spacing: 7) {
                ForEach(0..<count, id: \.self) { index in
                    Capsule().fill(index <= current ? AnyShapeStyle(Air.accent) : AnyShapeStyle(Air.track))
                        .frame(width: index == current ? 18 : 6, height: 6)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Step \(current + 1) of \(count)")
        }
    }
}

/// One answer to a setup question: what it is and what it is for, in a whole row that can be pressed.
private struct SetupChoice: View {
    let title: String
    let line: String
    let symbol: String
    let choose: () -> Void

    var body: some View {
        Button(action: choose) {
            HStack(spacing: 14) {
                Image(systemName: symbol).font(.title2).foregroundStyle(Air.accent).frame(width: 32).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline)
                    Text(line).font(.callout).foregroundStyle(Air.quiet).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: Air.Space.sm)
                AirChevron(open: false)
            }
        }
        .buttonStyle(.airCard)
        .accessibilityElement(children: .combine)
    }
}

/// One notice during setup: what it is, the full text under it when opened, and its button.
private struct SetupNotice: View {
    let item: HomeGlance.Item
    let actions: HomeActions
    @State private var open = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            AirRowSymbol(name: StatusLabel.symbol(item.tone), color: StatusLabel.color(item.tone))
            VStack(alignment: .leading, spacing: Air.Space.sm) {
                HStack(spacing: Air.Space.md) {
                    Button { withAnimation(reduceMotion ? nil : AirMotion.settle) { open.toggle() } } label: {
                        HStack(spacing: 6) {
                            Text(item.title).multilineTextAlignment(.leading)
                            if item.more != nil { AirChevron(open: open) }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(item.more == nil)
                    Spacer(minLength: 0)
                    if let action = item.action, let title = item.actionTitle {
                        AirButton(title, label: HomeGlance.button(action, title).label) { actions.perform(action) }.controlSize(.small)
                    } else if let page = item.page {
                        AirButton("Open \(page.title) in Settings", label: "Manage") { actions.openSettings(page) }.controlSize(.small)
                    }
                }
                if open, let more = item.more {
                    Text(more).font(.callout).foregroundStyle(Air.quiet).fixedSize(horizontal: false, vertical: true).textSelection(.enabled).airArrival()
                }
            }
        }
    }
}

/// System Settings with ParaAir's switch on: one picture instead of a paragraph of directions.
struct SwitchPicture: View {
    var body: some View {
        if let picture = HomeImages.extensionSwitch {
            let shape = RoundedRectangle(cornerRadius: Air.Radius.inset, style: .continuous)
            Image(nsImage: picture)
                .resizable().aspectRatio(contentMode: .fit)
                .clipShape(shape)
                .overlay(shape.strokeBorder(Air.cardEdge))
                // Its full height at the width it has: a tight window shrinks the valley above, never the picture.
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
                .accessibilityLabel("System Settings, File System Extensions: \(ExtensionSetupGuidance.switchName), switched on")
        }
    }
}
