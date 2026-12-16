import Foundation
import AppKit
import Combine
import Darwin
import os
import StreamDriveCore

/// ParaAir Cloud sign-in, drive choice and plan summary for one state folder. Every
/// network call goes through `ParaAirCloudBlocking.run`, so neither the main actor nor
/// the cooperative pool waits on I/O. Values shown come only from `/v1/me`.
@MainActor
final class CloudAccountModel: ObservableObject {
    enum Phase: Equatable {
        case notConfigured, signedOut, signingIn
        case choosingDrive([ParaAirCloudDrive])
        case signedIn(CloudAccount)
        case failed(String)
    }
    struct SummaryRequest: Sendable {
        let stateRoot: URL
        let account: CloudAccount
        let driveID: String?
        /// Known once a drive was chosen or looked up; the loader skips the lookup then.
        let workspaceID: String?
    }
    typealias SummaryLoader = @Sendable (SummaryRequest) throws -> (me: ParaAirCloudMe, workspaceID: String?)
    /// Uploads what it can and returns what is still waiting.
    typealias Uploader = @Sendable (URL, DriveProfile) throws -> UploadActivity
    /// The account's drives and summary, for choosing a drive in an already signed-in folder.
    typealias DriveLister = @Sendable (URL, CloudAccount) throws -> (drives: [ParaAirCloudDrive], me: ParaAirCloudMe)
    /// `POST /v1/billing/checkout` and `POST /v1/billing/portal`: the page to open in the browser.
    typealias CheckoutStarter = @Sendable (URL, CloudAccount, ParaAirCloudCheckoutRequest) throws -> URL
    typealias PortalStarter = @Sendable (URL, CloudAccount, String) throws -> URL
    /// `GET /v1/billing/offer`, with a quote for the selection when one is given.
    typealias OfferLoader = @Sendable (URL, CloudAccount, ParaAirCloudOfferRequest?) throws -> ParaAirCloudBillingOffer
    enum CheckoutState: Equatable { case idle, working, opened(URL), failed(String) }
    /// What the service sells: prices, merchant of record and disclosure version. The plan sheet shows nothing else.
    enum OfferState: Equatable { case idle, loading, loaded(ParaAirCloudBillingOffer), failed(String) }
    /// The terms for one selection, shown in the review step exactly as the service will record them.
    struct Quote: Equatable {
        var selection: ParaAirCloudOfferRequest
        var offer: ParaAirCloudBillingOffer
        var terms: ParaAirCloudCheckoutTerms
    }
    enum QuoteState: Equatable { case idle, loading(ParaAirCloudOfferRequest), loaded(Quote), failed(ParaAirCloudOfferRequest, String) }
    /// A payment page this folder's account opened that ParaAir has not seen paid. While it exists no other checkout
    /// starts (review 2026-10-13): the sheet shows it again, and only Start Over replaces it.
    struct PendingCheckout: Equatable {
        var workspaceID: String
        var url: URL
        var openedAt: Date
        /// The workspace's billing status when the page opened; a different status means the checkout was settled.
        var status: ParaAirCloudBilling.Status?
        /// The free trial the checkout starts (0 for none): the page then only collects a payment method.
        var trialDays = 0
    }

    /// The browser came back with an OAuth `error`. The service sends one only when the person clicks Deny (it answers an
    /// address it won't sign in with a decoy code, never an error), so this reads as a cancelled sign-in, not as an
    /// invite problem (audit OAUTH-3).
    nonisolated static let signInCancelled = "Sign-in was cancelled in the browser. Sign in again when you’re ready."

    @Published private(set) var phase: Phase = .signedOut
    @Published private(set) var summary: ParaAirCloudMe?
    @Published private(set) var summaryState: CloudSummaryState = .idle
    @Published var pendingUploads: UploadActivity?
    @Published private(set) var authorizationURL: URL?
    @Published var openDefaultBrowserAutomatically = true
    @Published private(set) var isBusy = false
    @Published private(set) var message: String?
    @Published private(set) var hasDrive = false
    @Published var signOutRequested = false
    @Published var developerAddress = ""
    @Published private(set) var planSheetPresented = false
    @Published private(set) var checkout: CheckoutState = .idle
    /// The workspace the last checkout was for, so the sheet can tell when its plan becomes active.
    @Published private(set) var checkoutWorkspaceID: String?
    @Published private(set) var billingBusy = false
    @Published private(set) var offer: OfferState = .idle
    @Published private(set) var quote: QuoteState = .idle
    @Published private(set) var pendingCheckout: PendingCheckout?
    /// The wait for the processor's webhook ran out without the plan changing: the sheet turns neutral (Check Again).
    @Published private(set) var paymentWaitTimedOut = false
    /// Seconds between `/v1/me` reloads while waiting for a payment or a portal change: quick at first, then wider,
    /// about 15 minutes in all. Tests shorten it.
    var billingWatchDelays: [Double] = [3, 5, 10, 15, 30, 30, 60, 60, 120, 120, 180, 240]
    /// How long an open payment page is remembered: an hour, as long as the service keeps a free-trial Checkout Session
    /// open (it expires it then, so the trial the page shows is never shorter than promised; cloud README "Billing").
    /// Other sessions last 24 hours at Stripe, but any older page is closed by the service when the next checkout starts,
    /// so forgetting one sooner cannot cause a second charge; it only means Choose a Plan… starts a fresh page.
    nonisolated static let pendingLifetime: TimeInterval = 3600
    /// Open payment pages by state folder and account for the life of the app, so a model replaced by a folder switch
    /// still knows the page it opened.
    private static var pendingCheckouts: [String: PendingCheckout] = [:]

    let stateRoot: URL
    let policy: ParaAirCloudTransportPolicy
    /// The drive's team members, for Storage Settings' Members section.
    let members: CloudMembersModel
    /// The workspace's agent logins, for Settings' Agent Logins page.
    let agentLogins: CloudAgentLoginsModel
    /// Closing the signed-in account: its status, request and cancel.
    let deletion: CloudAccountDeletionModel
    private var deletionObservation: AnyCancellable?
    /// Set by the app so the sign-out confirmation counts uploads that are current.
    var refreshPendingUploads: (@MainActor () async -> UploadActivity?)?
    /// Set by the app: Update ParaAir… (Sparkle's check, or the download page).
    var updateApp: (@MainActor () -> Void)?
    /// Files not uploaded yet across the signed-in account's drives on this Mac, for the deletion sheet; nil while it is
    /// counted or when a drive couldn't be read (the sheet then shows its general warning).
    @Published private(set) var accountPendingUploads: Int?
    /// Set by the app: every state folder it knows. Without it only this folder is counted.
    var knownStateRoots: (@MainActor () -> [URL])?
    /// Set by the app: before signing out, it stops new mounts of the account's drives, waits for one already
    /// connecting, ejects every mounted drive of the account in every folder it knows, and returns the names of drives
    /// that stayed mounted (files open on them). Sign-out waits for those.
    var ejectAccountDrives: (@MainActor (_ accountID: String) async -> [String])?
    /// Set by the app: told how a sign-out that ejected drives ended (`signedOut` false: the account is still signed
    /// in). It lets mounts start again and, after a sign-out, takes the account's drives in other folders off the Drives
    /// list once they are unmounted with nothing left to upload.
    var signOutFinished: (@MainActor (_ accountID: String, _ signedOut: Bool) -> Void)?
    /// Set by the app: folders whose copies of the account a sign-in restored, so their drives reconnect as they would at
    /// login (sign-out ejected them and took them off the queue).
    var copiesRestored: (@MainActor (_ roots: [URL]) -> Void)?
    /// State folders that hold copies of a sign-in besides the ones the app knows: the "Cloud Drives" folders
    /// `connect --new-state-folder` makes, which the app may not have learned yet. Tests replace it.
    var extraStateRoots: @Sendable () -> [URL] = { CloudDriveSetup.ownedCloudDriveFolders() }
    /// Counts an account's files not uploaded yet in the given folders (CloudAccountUploads); tests replace it.
    var accountUploadCounter: @Sendable (String, [URL]) -> Int? = { CloudAccountUploads.pending(accountID: $0, roots: $1) }
    private var accountUploadCount = UUID()
    /// Told the state folder of every finished sign-in, at once, so other apps (the paraair CLI) can find the account
    /// while a drive is still being chosen.
    var signedInFolder: ((URL) -> Void)?
    private(set) var baseURL: URL?
    private let dependencies: EngineOpenDependencies
    private let resolveBaseURL: @MainActor (URL) -> URL?
    private let summaryLoader: SummaryLoader
    private let uploader: Uploader
    private let driveLister: DriveLister
    private let checkoutStarter: CheckoutStarter
    private let portalStarter: PortalStarter
    private let offerLoader: OfferLoader
    private var offerID = UUID()
    private let openURL: @MainActor (URL) -> Bool
    private var billingWatch: Task<Void, Never>?
    private var billingWatchID = UUID()
    /// The checkout request whose reply may still open the browser; closing the sheet replaces it.
    private var checkoutID = UUID()
    private var activation: AnyCancellable?
    private var profile: DriveProfile?
    private var pending: ParaAirCloudSignIn.Result?
    private var workspaceID: String?
    private var generation = UUID()
    private var signInTask: Task<Void, Never>?
    private var summaryTask: Task<Void, Never>?
    private var summaryLoadedAt: Date?
    /// After a failed summary, how long the background sweep waits before asking again (30 s, doubling to 30 minutes);
    /// a request from the person (`maxAge` 0) asks at once.
    private var summaryRetry = BackgroundRetry()
    private let log = Logger(subsystem: "dev.streamdrive.app", category: "cloud")

    init(stateRoot: URL, dependencies: EngineOpenDependencies = .live, baseURL: (@MainActor (URL) -> URL?)? = nil,
         summaryLoader: SummaryLoader? = nil, uploader: Uploader? = nil, driveLister: DriveLister? = nil,
         checkoutStarter: CheckoutStarter? = nil, portalStarter: PortalStarter? = nil, offerLoader: OfferLoader? = nil,
         membersService: CloudMembersService? = nil, deletionService: CloudAccountDeletionService? = nil,
         agentLoginsService: CloudAgentLoginsService? = nil, openURL: (@MainActor (URL) -> Bool)? = nil) {
        self.stateRoot = stateRoot.standardizedFileURL
        self.dependencies = dependencies
        members = CloudMembersModel(stateRoot: stateRoot, service: membersService ?? .live(dependencies))
        agentLogins = CloudAgentLoginsModel(stateRoot: stateRoot, service: agentLoginsService ?? .live(dependencies))
        deletion = CloudAccountDeletionModel(stateRoot: stateRoot, service: deletionService ?? .live(dependencies))
        policy = dependencies.cloudPolicy
        let policy = dependencies.cloudPolicy
        resolveBaseURL = baseURL ?? { ParaAirCloudConfiguration.baseURL(stateRoot: $0, policy: policy) }
        self.summaryLoader = summaryLoader ?? Self.liveSummary(dependencies)
        self.uploader = uploader ?? Self.liveUploader(dependencies)
        self.driveLister = driveLister ?? Self.liveDriveLister(dependencies)
        self.checkoutStarter = checkoutStarter ?? Self.liveCheckout(dependencies)
        self.portalStarter = portalStarter ?? Self.livePortal(dependencies)
        self.offerLoader = offerLoader ?? Self.liveOffer(dependencies)
        self.openURL = openURL ?? { NSWorkspace.shared.open($0) }
        // The home window reads a scheduled deletion through `usage`, so its changes are this model's changes.
        deletionObservation = deletion.objectWillChange.sink { [weak self] _ in
            MainActor.assumeIsolated { self?.objectWillChange.send() }
        }
        reload()
        if policy.allowsLoopbackHTTP { developerAddress = self.baseURL?.absoluteString ?? "" }
        // Back from the browser: the payment or portal change shows as soon as the service has it, also after the
        // watch has given up while a payment page is still open, or when the trial was started on the account web page.
        activation = NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.billingWatch != nil || self.pendingCheckout != nil || self.storageStep.offersCheckout else { return }
                    self.reloadSummary()
                }
            }
    }

    // MARK: State

    var signedInAccount: CloudAccount? {
        if case .signedIn(let account) = phase { return account }
        return nil
    }
    /// The account the drive choice belongs to: a fresh sign-in, or this folder's account.
    var choosingAccountEmail: String? { pending?.account.email ?? currentAccount()?.email }
    /// The drive's workspace (saved in its profile, else looked up), or the personal one in a folder without a
    /// ParaAir Cloud drive, where Create Drive puts a new drive. Nil while a drive's workspace is unknown: then no plan,
    /// usage or billing is shown, never another workspace's (review 2026-10-13).
    var workspace: ParaAirCloudMe.Workspace? {
        guard let me = summary else { return nil }
        guard let profile, profile.backend == .paraairCloud else {
            return me.workspaces.first { $0.kind == "personal" } ?? me.workspaces.first
        }
        guard let id = driveWorkspaceID else { return nil }
        return me.workspaces.first { $0.id == id }
    }
    private var driveWorkspaceID: String? { profile?.cloudWorkspaceID ?? workspaceID }
    /// This folder's ParaAir Cloud drive, once its workspace is known: the drive whose folders agent logins are given.
    var cloudDriveID: String? {
        guard workspace != nil, let profile, profile.backend == .paraairCloud else { return nil }
        return profile.cloudDriveID
    }
    /// What the drive's workspace needs before it can hold files, from the loaded summary (`.ready` while it isn't
    /// loaded): a new self-serve account's workspace has no storage until its free trial or a plan starts.
    var storageStep: ParaAirCloudStorageStep { summaryState == .loaded ? ParaAirCloudStorageStep.of(workspace) : .ready }
    /// The summary state as shown: a loaded summary whose drive workspace is unknown reads as unavailable, with Retry.
    var presentationState: CloudSummaryState { summaryState == .loaded && summary != nil && workspace == nil ? .failed : summaryState }
    var usage: CloudUsage {
        CloudUsage(workspace: workspace, state: presentationState, planChoiceAvailable: planChoiceAvailable,
                   pendingCheckout: pendingCheckout != nil && pendingCheckout?.workspaceID == workspace?.id,
                   accountDeletion: deletion.scheduled.map { CloudAccountDeletionText.homeNotice($0.deleteAfter) })
    }
    var manageURL: URL? { workspace?.plan?.manageUrl }
    /// Some workspace of the account offers checkout.
    var planChoiceAvailable: Bool { summary?.workspaces.contains { $0.billing?.checkoutAvailable == true } ?? false }
    var planChoice: CloudPlanChoice {
        if case .loaded(let offer) = offer { return CloudPlanChoice.make(summary, preferredWorkspaceID: workspace?.id, offer: offer) }
        return CloudPlanChoice.make(summary, preferredWorkspaceID: workspace?.id, offer: nil)
    }
    var billing: CloudBillingPresentation { usage.billing }

    /// Rereads this folder's account record, drive and service address. A sign-in or
    /// drive choice in progress keeps its phase.
    func reload() {
        let resolved = resolveBaseURL(stateRoot)
        if baseURL != resolved { baseURL = resolved }
        let profiles = (try? ProfileStore(root: stateRoot).list()) ?? []
        profile = profiles.first
        if hasDrive == profiles.isEmpty { hasDrive = !profiles.isEmpty }
        let account = currentAccount()
        switch phase {
        case .signingIn, .choosingDrive: return
        case .failed where account?.state != .signedIn && resolved != nil: return
        default: break
        }
        let next: Phase
        if let account, account.state == .signedIn { next = .signedIn(account) }
        else if resolved == nil { next = .notConfigured }
        else { next = .signedOut }
        if phase != next { phase = next }
        if signedInAccount == nil, summary != nil || summaryState != .idle {
            summary = nil; summaryState = .idle; summaryLoadedAt = nil; workspaceID = nil
            summaryRetry = BackgroundRetry()
        }
        if signedInAccount == nil { endBilling(); members.hide(); agentLogins.hide(); deletion.hide() }
        else if pendingCheckout == nil, let key = pendingKey, let saved = Self.pendingCheckouts[key] { pendingCheckout = saved }
    }

    private func currentAccount() -> CloudAccount? {
        let accounts = CloudAccountStore(root: stateRoot).list().accounts
        if let id = profile?.cloudAccountID { return accounts.first { $0.id == id } }
        return accounts.first { $0.state == .signedIn } ?? accounts.first
    }

    // MARK: Sign-in

    /// Opens the loopback PKCE sign-in. `onReady` receives the state folder once a drive
    /// is ready there: at once for an account that already has a drive, otherwise after
    /// the drive choice.
    func signIn(from window: SignInWindow = .settings, onReady: @escaping (URL) -> Void = { _ in }) {
        guard !isBusy, let issuer = baseURL else { return }
        switch phase { case .signingIn, .choosingDrive: return; default: break }
        signInWindow = window
        let id = UUID(); generation = id
        message = nil; authorizationURL = nil; phase = .signingIn
        let root = stateRoot, policy = policy, vault = dependencies.cloudVault
        let configuration = dependencies.cloudConfiguration, openAutomatically = openDefaultBrowserAutomatically
        log.notice("cloud sign-in started browser=\(openAutomatically)")
        signInTask = Task { [weak self] in
            do {
                let result = try await ParaAirCloudSignIn.run(issuer: issuer, currentStateRoot: root, policy: policy, vault: vault,
                                                              configuration: configuration) { url in
                    try await MainActor.run {
                        guard let self, self.generation == id else { throw CancellationError() }
                        self.authorizationURL = url
                    }
                    if openAutomatically {
                        let opened = await MainActor.run { NSWorkspace.shared.open(url) }
                        guard opened else { throw OAuthError.requestFailed }
                    }
                }
                let driveExists = (try? await ParaAirCloudBlocking.run { try ProfileStore(root: result.stateRoot).list().isEmpty == false }) ?? false
                guard let self, self.generation == id else {
                    if !driveExists { await ParaAirCloudSignIn.cancelUnfinished(result, vault: vault) }
                    return
                }
                self.signInTask = nil
                self.authorizationURL = nil
                self.summary = result.me; self.summaryState = .loaded; self.summaryLoadedAt = Date(); self.summaryRetry.succeeded()
                self.signedInFolder?(result.stateRoot)
                self.log.notice("cloud sign-in finished drives=\(result.drives.count) hasDrive=\(driveExists) newFolder=\(result.createdStateRoot)")
                if driveExists {
                    // The sign-in is complete (a drive is there): copies an earlier sign-out marked signed out work
                    // again, before the account counts as signed in, so a sign-out can't start while they're restored.
                    await self.restoreCopies(of: result.account, root: result.stateRoot)
                    guard self.generation == id else { return }
                    self.phase = .signedIn(result.account)
                    onReady(result.stateRoot)
                    if result.stateRoot == self.stateRoot { self.reload() }
                } else {
                    self.pending = result
                    self.phase = .choosingDrive(result.drives)
                }
            } catch {
                guard let self, self.generation == id else { return }
                self.signInTask = nil
                self.authorizationURL = nil
                if error is CancellationError { self.phase = .signedOut; self.reload(); return }
                self.log.error("cloud sign-in failed errno=\(Self.code(error))")
                self.phase = .failed(Self.message(error))
            }
        }
    }

    /// Where a sign-in was started: closing that window gives up on one still waiting for the browser; closing another
    /// window leaves it running.
    enum SignInWindow: Equatable { case settings, setup }
    private(set) var signInWindow: SignInWindow?

    /// Closing `window` ends the sign-in it started, and only that one.
    func cancelSignIn(startedIn window: SignInWindow) {
        guard signInWindow == window else { return }
        cancelSignIn()
    }

    func cancelSignIn() {
        guard case .signingIn = phase else { return }
        generation = UUID(); signInTask?.cancel(); signInTask = nil
        authorizationURL = nil; phase = .signedOut
        reload()
    }

    func copyAuthorizationLink() {
        guard let url = authorizationURL else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
    }

    // MARK: Drive choice

    /// From a signed-in folder without a drive: list the account's drives to attach or create one.
    func chooseDrive() {
        guard let account = signedInAccount, !hasDrive, !isBusy else { return }
        isBusy = true; message = nil
        let root = stateRoot, lister = driveLister
        Task {
            defer { isBusy = false }
            do {
                let (drives, me) = try await ParaAirCloudBlocking.run { try lister(root, account) }
                guard signedInAccount == account else { return }
                summary = me; summaryState = .loaded; summaryLoadedAt = Date(); summaryRetry.succeeded()
                phase = .choosingDrive(drives)
            } catch { message = Self.message(error) }
        }
    }

    func useDrive(_ drive: ParaAirCloudDrive, finderName: String, onReady: @escaping (URL) -> Void = { _ in }) {
        guard let target = choiceTarget(), let name = validFinderName(finderName) else { return }
        let dependencies = dependencies, root = target.root, account = target.account
        finishDriveChoice(account: account, root: root, workspaceID: drive.workspaceId, onReady: onReady) {
            try CloudDriveSetup.attach(driveID: drive.id, finderName: name, name: DriveNaming.profileName(for: name),
                                       accountID: account.id, stateRoot: root, dependencies: dependencies)
        }
    }

    func createDrive(name: String, finderName: String, onReady: @escaping (URL) -> Void = { _ in }) {
        guard let target = choiceTarget(), let finder = validFinderName(finderName) else { return }
        let root = target.root, account = target.account
        let driveName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !driveName.isEmpty else { message = "Enter a name for the drive."; return }
        let candidates = (pending?.me ?? summary)?.workspaces.filter {
            $0.status == "active" && ($0.role == "owner" || $0.role == "admin")
        } ?? []
        guard let workspace = candidates.first(where: { $0.kind == "personal" }) ?? candidates.first else {
            message = "Your ParaAir Cloud account has no workspace where you can create drives."
            return
        }
        let dependencies = dependencies
        finishDriveChoice(account: account, root: root, workspaceID: workspace.id, onReady: onReady) {
            try CloudDriveSetup.create(workspaceID: workspace.id, name: driveName, finderName: finder,
                                       profileName: DriveNaming.profileName(for: finder), accountID: account.id,
                                       stateRoot: root, dependencies: dependencies)
        }
    }

    /// Leaves the choice. After a fresh sign-in this signs out, revokes, and removes a
    /// state folder that sign-in created for nothing.
    func cancelDriveChoice() {
        guard case .choosingDrive = phase, !isBusy else { return }
        message = nil
        guard let result = pending else { phase = .signedOut; reload(); return }
        pending = nil; isBusy = true
        let vault = dependencies.cloudVault
        Task {
            await ParaAirCloudSignIn.cancelUnfinished(result, vault: vault)
            isBusy = false
            summary = nil; summaryState = .idle
            phase = .signedOut
            reload()
        }
    }

    private func choiceTarget() -> (root: URL, account: CloudAccount)? {
        guard case .choosingDrive = phase, !isBusy else { return nil }
        if let pending { return (pending.stateRoot, pending.account) }
        guard let account = currentAccount(), account.state == .signedIn else { return nil }
        return (stateRoot, account)
    }

    private func validFinderName(_ value: String) -> String? {
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
        do { try DriveProfile.validateFinderName(name); return name }
        catch { message = error.localizedDescription; return nil }
    }

    private func finishDriveChoice(account: CloudAccount, root: URL, workspaceID: String, onReady: @escaping (URL) -> Void,
                                   _ setup: @escaping @Sendable () throws -> DriveProfile) {
        isBusy = true; message = nil
        Task {
            defer { isBusy = false }
            do {
                _ = try await ParaAirCloudBlocking.run(setup)
                log.notice("cloud drive ready newFolder=\(root != self.stateRoot)")
                // The sign-in is complete only now (a cancelled choice removes the tokens again): copies follow.
                await restoreCopies(of: account, root: root)
                pending = nil
                self.workspaceID = workspaceID
                phase = .signedIn(account)
                onReady(root)
                if root == stateRoot { reload() }
            } catch {
                log.error("cloud drive setup failed errno=\(Self.code(error))")
                message = Self.message(error)
            }
        }
    }

    // MARK: Summary

    /// Loads `/v1/me` unless a loaded summary is younger than `maxAge` seconds. Earlier
    /// values stay visible while a refresh runs; a failure hides them.
    func reloadSummary(maxAge: TimeInterval = 0) {
        guard let account = signedInAccount else { return }
        // A scheduled deletion shows in Storage Settings and the home window whether or not the plan summary loads;
        // read at most every 5 minutes.
        deletion.show(account: account)
        if maxAge > 0, summaryState == .loaded, let loaded = summaryLoadedAt, Date().timeIntervalSince(loaded) < maxAge { return }
        // A failed (often offline) summary was asked again at every sweep; now it backs off.
        if maxAge > 0, summaryState == .failed, !summaryRetry.allows(now: Date()) { return }
        guard summaryTask == nil else { return }
        if summary == nil || summaryState != .loaded { summaryState = .loading }
        let request = SummaryRequest(stateRoot: stateRoot, account: account, driveID: profile?.cloudDriveID, workspaceID: driveWorkspaceID)
        let loader = summaryLoader
        summaryTask = Task { [weak self] in
            let outcome: Result<(me: ParaAirCloudMe, workspaceID: String?), Error>
            do { outcome = .success(try await ParaAirCloudBlocking.run { try loader(request) }) }
            catch { outcome = .failure(error) }
            guard let self else { return }
            self.summaryTask = nil
            guard self.signedInAccount?.id == account.id else { return }
            switch outcome {
            case .success(let value):
                self.summary = value.me
                if let id = value.workspaceID { self.workspaceID = id }
                self.summaryState = .loaded; self.summaryLoadedAt = Date()
                self.summaryRetry.succeeded()
                self.settlePendingCheckout()
            case .failure(let error):
                // Refused as too old: ParaAirCloudVersionGate logged it once and the home window says to update.
                if !Self.isUpdateRequired(error) { self.log.error("cloud summary failed errno=\(Self.code(error))") }
                self.summaryRetry.failed(now: Date())
                self.summaryState = .failed
            }
        }
    }

    // MARK: Account deletion

    /// Opens the deletion sheet and counts what hasn't uploaded in every drive of the account this Mac knows, not only
    /// the selected one.
    func presentDeletion() {
        deletion.presentSheet()
        guard deletion.sheetPresented, let account = signedInAccount else { return }
        let id = UUID(), counter = accountUploadCounter, accountID = account.id
        let roots = [stateRoot] + (knownStateRoots?() ?? [])
        accountUploadCount = id
        accountPendingUploads = nil
        Task {
            let value = try? await ParaAirCloudBlocking.run { counter(accountID, roots) }
            guard accountUploadCount == id else { return }
            accountPendingUploads = value ?? nil
        }
    }

    // MARK: Sign-out

    /// Counts uploads that haven't finished, then asks for confirmation.
    func requestSignOut() {
        guard signedInAccount != nil, !isBusy else { return }
        Task {
            if let refresh = refreshPendingUploads, let current = await refresh() { pendingUploads = current }
            signOutRequested = true
        }
    }

    /// `uploadFirst` tries the uploads and stays signed in if any remain. The account's drives are ejected first (a
    /// drive left mounted after sign-out can't be used, removed from the list or have its place in /Volumes taken by
    /// the next account's drive); one with files open keeps the account signed in and says so. The account is then
    /// signed out in every folder that shares its sign-in, not only this one.
    func signOut(uploadFirst: Bool) {
        guard let account = signedInAccount, !isBusy else { return }
        isBusy = true; message = nil
        let root = stateRoot, vault = dependencies.cloudVault, uploader = uploader, profile = profile
        let policy = policy, configuration = dependencies.cloudConfiguration
        let others = copyRoots(excluding: root)
        Task {
            defer { isBusy = false }
            if uploadFirst, let profile, profile.backend == .paraairCloud {
                do {
                    let remaining = try await ParaAirCloudBlocking.run { try uploader(root, profile) }
                    pendingUploads = remaining
                    guard remaining.total == 0 else {
                        message = "\(UploadNotices.files(remaining.total)) still \(remaining.total == 1 ? "hasn’t" : "haven’t") uploaded, so you’re still signed in."
                        return
                    }
                } catch {
                    message = Self.message(error)
                    return
                }
            }
            if let eject = ejectAccountDrives {
                let busy = await eject(account.id)
                guard busy.isEmpty else {
                    message = Self.busyMessage(busy)
                    log.notice("cloud sign-out waits: drives in use=\(busy.count)")
                    signOutFinished?(account.id, false)
                    return
                }
            }
            var failure: Error?, tokens: OAuthTokens?
            do { tokens = try await ParaAirCloudBlocking.run { try CloudAccountStore(root: root).signOut(account.id, vault: vault) } }
            catch { failure = error }
            // The record is marked signed out before the Keychain item goes, so a Keychain failure still leaves this
            // folder signed out: the copies follow whenever this record says so.
            let signedOutHere = (try? CloudAccountStore(root: root).load(account.id).state) == .signedOut
            guard signedOutHere else {
                message = Self.message(failure ?? DriveError(EIO, "ParaAir couldn’t sign out."))
                signOutFinished?(account.id, false)
                return
            }
            let copies = (try? await ParaAirCloudBlocking.run { CloudAccountCopies.signOut(account, in: others) })
                ?? CloudAccountCopies.Outcome(failed: others)
            log.notice("cloud signed out uploadFirst=\(uploadFirst) copies=\(copies.changed.count) copiesFailed=\(copies.failed.count) keychain=\(failure == nil)")
            summary = nil; summaryState = .idle; summaryLoadedAt = nil; workspaceID = nil
            endBilling(); members.hide(); agentLogins.hide(); deletion.hide()
            phase = .signedOut
            reload()
            signOutFinished?(account.id, true)
            if let failure { message = Self.message(failure) }
            else if !copies.failed.isEmpty { message = Self.copiesMessage(copies.failed) }
            // Best effort, after the record already says signed out (spec 3.5).
            if let tokens, let issuer = try? ParaAirCloudIssuer.validate(account.issuer) {
                Task.detached { await ParaAirCloudSignIn.revoke(tokens, issuer: issuer, policy: policy, configuration: configuration) }
            }
        }
    }

    /// After a complete sign-in: copies of the account that an earlier sign-out marked signed out are signed in again
    /// (CloudAccountCopies.restore checks the vault holds its tokens), and the app reconnects their drives. Awaited
    /// before the account counts as signed in, so a sign-out never runs while copies are being restored.
    private func restoreCopies(of account: CloudAccount, root: URL) async {
        let copies = copyRoots(excluding: root), vault = dependencies.cloudVault
        guard !copies.isEmpty else { return }
        // Busy throughout, even if the sign-in is cancelled meanwhile (cancelling reloads the saved, signed-in account):
        // sign-out waits for isBusy, so it can't remove the tokens while a copy is still being signed in again.
        let wasBusy = isBusy
        isBusy = true
        defer { isBusy = wasBusy }
        let outcome = (try? await ParaAirCloudBlocking.run { CloudAccountCopies.restore(account, in: copies, vault: vault) })
            ?? CloudAccountCopies.Outcome()
        if !outcome.changed.isEmpty || !outcome.failed.isEmpty {
            log.notice("cloud sign-in restored copies=\(outcome.changed.count) failed=\(outcome.failed.count)")
        }
        if !outcome.changed.isEmpty { copiesRestored?(outcome.changed) }
    }

    /// Every other folder that may hold a copy of a sign-in: those the app knows and the Cloud Drives folders.
    private func copyRoots(excluding root: URL) -> [URL] {
        var seen = Set([root.standardizedFileURL.path]), roots: [URL] = []
        for url in (knownStateRoots?() ?? []) + extraStateRoots() where seen.insert(url.standardizedFileURL.path).inserted {
            roots.append(url.standardizedFileURL)
        }
        return roots
    }

    // MARK: Plans and billing

    /// The one action the billing status offers; the home window routes its buttons here too.
    func perform(_ action: CloudBillingPresentation.Action) {
        switch action {
        case .choosePlan: presentPlans()
        case .updatePayment, .managePlan: openPortal()
        case .contactSupport: _ = openURL(Self.billingSupportEmail)
        }
    }

    /// Opens the plan sheet and asks the service what it sells. A sheet already open is left as it is (the home
    /// window's Choose a Plan… never resets it), and an open payment page is shown again instead of a new choice.
    func presentPlans() {
        guard signedInAccount != nil, !planSheetPresented else { return }
        if let pending = pendingCheckout, Date().timeIntervalSince(pending.openedAt) > Self.pendingLifetime { setPending(nil) }
        if let pending = pendingCheckout {
            checkoutID = UUID(); checkout = .opened(pending.url); checkoutWorkspaceID = pending.workspaceID
            planSheetPresented = true
            reloadSummary()
            return
        }
        guard planChoiceAvailable else { return }
        checkoutID = UUID(); checkout = .idle; checkoutWorkspaceID = nil; quote = .idle
        planSheetPresented = true
        loadOffer()
    }

    /// `GET /v1/billing/offer` without a quote: the prices and the merchant for the plan cards.
    func loadOffer() {
        guard let account = signedInAccount, planSheetPresented else { return }
        let id = UUID(); offerID = id
        offer = .loading
        let root = stateRoot, loader = offerLoader
        Task {
            do {
                let value = try await ParaAirCloudBlocking.run { try loader(root, account, nil) }
                guard signedInAccount == account, offerID == id else { return }
                offer = .loaded(value)
            } catch {
                guard signedInAccount == account, offerID == id else { return }
                log.error("cloud billing offer failed errno=\(Self.code(error))")
                offer = .failed(Self.billingMessage(error))
            }
        }
    }

    /// The service's terms for `selection` (Appendix A), shown before the two consent boxes. Text that cannot be shown
    /// as a box and two sentences, or a plan the service no longer sells, offers no checkout.
    func loadQuote(_ selection: ParaAirCloudOfferRequest, force: Bool = false) {
        guard let account = signedInAccount, planSheetPresented else { return }
        if !force {
            switch quote {
            case .loading(let current) where current == selection: return
            case .loaded(let current) where current.selection == selection: return
            default: break
            }
        }
        quote = .loading(selection)
        let root = stateRoot, loader = offerLoader
        Task {
            let outcome: QuoteState
            do {
                let value = try await ParaAirCloudBlocking.run { try loader(root, account, selection) }
                if let quoted = value.quote {
                    outcome = ParaAirCloudCheckoutTerms(quoted).map { .loaded(Quote(selection: selection, offer: value, terms: $0)) }
                        ?? .failed(selection, "ParaAir Cloud sent plan terms this app can’t show. Try again later.")
                } else {
                    outcome = .failed(selection, "This plan can’t be bought right now.")
                }
                if signedInAccount == account, case .loading(let current) = quote, current == selection { offer = .loaded(value) }
            } catch {
                log.error("cloud billing terms failed errno=\(Self.code(error))")
                outcome = .failed(selection, Self.billingMessage(error))
            }
            guard signedInAccount == account, case .loading(let current) = quote, current == selection else { return }
            quote = outcome
        }
    }

    /// Asks the service for a checkout and opens it in the browser. Only the selection whose terms are on screen may
    /// start, with that quote's disclosure version and both boxes ticked, and never while another payment page is open.
    /// Only an issuer payment page or a documented processor checkout host is opened (ParaAirCloudBillingLink), checked
    /// here as well as in the API. A reply that arrives after the sheet closed opens nothing.
    func startCheckout(_ request: ParaAirCloudCheckoutRequest) {
        guard let account = signedInAccount, planSheetPresented, pendingCheckout == nil else { return }
        if case .working = checkout { return }
        guard case .loaded(let shown) = quote, shown.selection == request.selection, let consent = request.consent,
              consent.disclosureVersion == shown.offer.disclosureVersion, consent.autoRenew, consent.terms,
              request.trialDays == (shown.offer.quote?.trialDays ?? 0) else { return }
        let id = UUID(); checkoutID = id
        checkout = .working; checkoutWorkspaceID = request.workspaceID
        let root = stateRoot, starter = checkoutStarter
        let status = summary?.workspaces.first { $0.id == request.workspaceID }?.billing?.status
        log.notice("cloud checkout requested plan=\(request.plan.rawValue, privacy: .public) interval=\(request.interval.rawValue, privacy: .public)")
        Task {
            do {
                let url = try await ParaAirCloudBlocking.run { try starter(root, account, request) }
                guard signedInAccount == account, checkoutID == id else { return }
                let checked = try Self.billingLink(url, kind: .checkout, account: account)
                guard openURL(checked) else { throw DriveError(EIO, "The payment page couldn’t be opened in your browser") }
                setPending(PendingCheckout(workspaceID: request.workspaceID, url: checked, openedAt: Date(), status: status,
                                           trialDays: request.trialDays))
                checkout = .opened(checked)
                watchBilling(workspaceID: request.workspaceID, baseline: nil)
            } catch {
                guard signedInAccount == account, checkoutID == id else { return }
                log.error("cloud checkout failed errno=\(Self.code(error))")
                checkout = .failed(Self.billingMessage(error))
                // 409 disclosure_outdated: show the service's new text, which must be agreed to again.
                if (error as? DriveError)?.code == ESTALE { loadQuote(request.selection, force: true) }
            }
        }
    }

    func reopenCheckout() {
        guard case .opened(let url) = checkout else { return }
        _ = openURL(url)
    }

    /// "I closed it, start over": forgets the open payment page and returns to the plan choice. The contract has no
    /// call that only expires a checkout; the next checkout does it ("A new checkout makes the workspace's earlier
    /// unpaid checkouts unpayable"), and one paid meanwhile is refused with 409 busy, so starting over cannot charge twice.
    func startOver() {
        guard pendingCheckout != nil else { return }
        log.notice("cloud checkout started over")
        setPending(nil)
        billingWatch?.cancel(); billingWatch = nil; billingWatchID = UUID()
        checkoutID = UUID(); checkout = .idle; checkoutWorkspaceID = nil; quote = .idle
        if planSheetPresented { loadOffer() }
    }

    /// After the wait gave up: reload now and wait again.
    func checkPaymentAgain() {
        guard let pending = pendingCheckout else { return }
        paymentWaitTimedOut = false
        reloadSummary()
        watchBilling(workspaceID: pending.workspaceID, baseline: nil)
    }

    /// Closes the sheet. A checkout still being created is dropped: its page never opens. An open payment page is
    /// kept, so the sheet shows it again.
    func closePlans() {
        planSheetPresented = false
        checkoutID = UUID(); offerID = UUID()
        if checkout != .idle { checkout = .idle }
        if quote != .idle { quote = .idle }
    }

    /// The processor's portal for the drive's workspace (payment method, cancel, resume, invoices). A service from
    /// before billing may instead link a plan page (`plan.manageUrl`, parafield.ai only).
    func openPortal() {
        guard let account = signedInAccount, let workspace, !billingBusy else { return }
        guard let billing = workspace.billing else {
            if let manage = manageURL { _ = openURL(manage) }
            return
        }
        guard billing.portalAvailable else { return }
        billingBusy = true; message = nil
        let root = stateRoot, starter = portalStarter, id = workspace.id
        Task {
            defer { billingBusy = false }
            do {
                let url = try await ParaAirCloudBlocking.run { try starter(root, account, id) }
                guard signedInAccount == account else { return }
                let checked = try Self.billingLink(url, kind: .portal, account: account)
                guard openURL(checked) else { throw DriveError(EIO, "The billing page couldn’t be opened in your browser") }
                log.notice("cloud billing portal opened")
                watchBilling(workspaceID: id, baseline: billing)
            } catch {
                guard signedInAccount == account else { return }
                log.error("cloud billing portal failed errno=\(Self.code(error))")
                message = Self.billingMessage(error)
            }
        }
    }

    nonisolated static func billingLink(_ url: URL, kind: ParaAirCloudBillingLink.Kind, account: CloudAccount) throws -> URL {
        try ParaAirCloudBillingLink.validate(url.absoluteString, kind: kind, issuer: try ParaAirCloudIssuer.validate(account.issuer))
    }

    private var pendingKey: String? { signedInAccount.map { stateRoot.path + "\n" + $0.id } }

    private func setPending(_ value: PendingCheckout?) {
        if let key = pendingKey { Self.pendingCheckouts[key] = value }
        if pendingCheckout != value { pendingCheckout = value }
        if value == nil, paymentWaitTimedOut { paymentWaitTimedOut = false }
    }

    /// Ends the open payment page once the summary shows it settled: the plan is live, the status moved on, the
    /// workspace or its billing is gone, or the page is too old to matter. A sheet showing a page that ended without a
    /// live plan goes back to the plan choice.
    private func settlePendingCheckout() {
        guard let pending = pendingCheckout else { return }
        let billing = summary?.workspaces.first { $0.id == pending.workspaceID }?.billing
        let expired = Date().timeIntervalSince(pending.openedAt) > Self.pendingLifetime
        // A plan bought over one that is over at the processor but still live (cancelled at once elsewhere, or ended
        // during a failed payment's retries) settles only once the service no longer sells over it.
        let holds = CloudBillingPresentation.holdsPlan(billing)
        // A status that moved on settles the page only once checkout is no longer offered: while it is, the page can
        // still be paid (the old plan going read-only under an unpaid replacement page keeps the page and its controls).
        let movedOn = billing?.status != pending.status && billing?.checkoutAvailable != true
        guard expired || billing == nil || holds || movedOn else { return }
        log.notice("cloud checkout settled live=\(holds) expired=\(expired)")
        setPending(nil)
        if !holds, case .opened = checkout {
            checkoutID = UUID(); checkout = .idle; checkoutWorkspaceID = nil; quote = .idle
            if planSheetPresented { loadOffer() }
        }
    }

    /// Reloads `/v1/me` on `billingWatchDelays` until the change arrives, and whenever ParaAir becomes active again
    /// meanwhile. The webhook, not the browser, changes the plan. For a checkout (`baseline` nil) only a settled
    /// payment ends the wait, not an intermediate change such as the processor's customer appearing first; when the
    /// wait runs out the sheet turns neutral. For the portal, a change to the plan's terms or status ends it.
    private func watchBilling(workspaceID: String, baseline: ParaAirCloudBilling?) {
        billingWatch?.cancel()
        let account = signedInAccount, id = UUID(), delays = billingWatchDelays
        billingWatchID = id
        paymentWaitTimedOut = false
        billingWatch = Task { [weak self] in
            var done = false
            for delay in delays {
                try? await Task.sleep(for: .seconds(delay))
                guard let self, !Task.isCancelled, account != nil, self.signedInAccount == account else { return }
                if let baseline {
                    let now = self.summary?.workspaces.first(where: { $0.id == workspaceID })?.billing
                    done = now.map { !Self.sameTerms($0, baseline) } ?? true
                } else {
                    done = self.pendingCheckout == nil
                }
                if done { break }
                self.reloadSummary()
            }
            guard let self, self.billingWatchID == id, !Task.isCancelled else { return }
            self.billingWatch = nil
            if !done, baseline == nil, self.pendingCheckout != nil { self.paymentWaitTimedOut = true }
        }
    }

    /// The fields a portal visit can change; `portalAvailable` and `checkoutAvailable` are not among them.
    nonisolated private static func sameTerms(_ a: ParaAirCloudBilling, _ b: ParaAirCloudBilling) -> Bool {
        a.status == b.status && a.plan == b.plan && a.interval == b.interval && a.seats == b.seats && a.extraStorageTb == b.extraStorageTb
            && a.cancelAtPeriodEnd == b.cancelAtPeriodEnd && a.currentPeriodEnd == b.currentPeriodEnd
    }

    /// Signed out: no sheet, no checkout, no polling. Unchanged values are not reassigned (each set republishes). The
    /// remembered payment page of this folder's account is kept for a later sign-in to the same account.
    private func endBilling() {
        billingWatch?.cancel(); billingWatch = nil; billingWatchID = UUID(); checkoutID = UUID(); offerID = UUID()
        if planSheetPresented { planSheetPresented = false }
        if checkout != .idle { checkout = .idle }
        if checkoutWorkspaceID != nil { checkoutWorkspaceID = nil }
        if offer != .idle { offer = .idle }
        if quote != .idle { quote = .idle }
        if pendingCheckout != nil { pendingCheckout = nil }
        if paymentWaitTimedOut { paymentWaitTimedOut = false }
    }

    // MARK: Developer service address

    func saveDeveloperAddress() {
        let text = developerAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            guard let url = URL(string: text) else { throw DriveError(EINVAL, "Invalid ParaAir Cloud service address") }
            try ParaAirCloudConfiguration.saveDeveloperBaseURL(url, stateRoot: stateRoot, policy: policy)
            message = nil
            if case .failed = phase { phase = .signedOut }
            reload()
        } catch { message = Self.message(error) }
    }

    // MARK: Live dependencies

    nonisolated static func api(root: URL, accountID: String, dependencies: EngineOpenDependencies) throws -> ParaAirCloudAPI {
        let session = try ParaAirCloudSession.shared(root: root, accountID: accountID, vault: dependencies.cloudVault,
                                                     configuration: dependencies.cloudConfiguration, policy: dependencies.cloudPolicy,
                                                     options: dependencies.cloudSessionOptions)
        return ParaAirCloudAPI(http: try session.http(), tokens: session)
    }

    nonisolated static func liveSummary(_ dependencies: EngineOpenDependencies) -> SummaryLoader {
        { request in
            let api = try api(root: request.stateRoot, accountID: request.account.id, dependencies: dependencies)
            let me = try api.me()
            // The drive's workspace decides which plan applies; the lookup is best effort.
            let workspaceID = request.workspaceID ?? request.driveID.flatMap { try? api.drive($0).drive.workspaceId }
            return (me, workspaceID)
        }
    }

    nonisolated static func liveDriveLister(_ dependencies: EngineOpenDependencies) -> DriveLister {
        { root, account in
            let api = try api(root: root, accountID: account.id, dependencies: dependencies)
            return (try api.drives(), try api.me())
        }
    }

    nonisolated static func liveCheckout(_ dependencies: EngineOpenDependencies) -> CheckoutStarter {
        { root, account, request in try api(root: root, accountID: account.id, dependencies: dependencies).billingCheckout(request) }
    }

    nonisolated static func liveOffer(_ dependencies: EngineOpenDependencies) -> OfferLoader {
        { root, account, selection in try api(root: root, accountID: account.id, dependencies: dependencies).billingOffer(selection) }
    }

    nonisolated static func livePortal(_ dependencies: EngineOpenDependencies) -> PortalStarter {
        { root, account, workspaceID in try api(root: root, accountID: account.id, dependencies: dependencies).billingPortal(workspaceID: workspaceID) }
    }

    nonisolated static func liveUploader(_ dependencies: EngineOpenDependencies) -> Uploader {
        { root, profile in
            UploadActivity(try Engine.open(profile: profile, stateRoot: root, dependencies: dependencies).flushUploads(), cloud: true)
        }
    }

    /// Fixed, user-facing text. Service messages are already fixed per error code.
    /// Signed out, but a folder sharing the sign-in couldn't be marked (its record busy or unreadable): it still says
    /// signed in, though its drive can't use the removed sign-in.
    nonisolated static func copiesMessage(_ folders: [URL]) -> String {
        let count = folders.count
        return "You’re signed out, but \(count == 1 ? "1 other folder" : "\(count) other folders") of this account still \(count == 1 ? "says" : "say") signed in. "
            + "Its drives can’t use the sign-in. Sign in and out again to update \(count == 1 ? "it" : "them")."
    }

    /// Sign-out waits while a drive of the account has files open: ejecting it would close them.
    nonisolated static func busyMessage(_ drives: [String]) -> String {
        let names = drives.map { "“\($0)”" }
        let list = names.count <= 1 ? (names.first ?? "A drive") : names.dropLast().joined(separator: ", ") + " and " + names.last!
        return "\(list) \(drives.count == 1 ? "is" : "are") in use, so you’re still signed in. Close the files open on \(drives.count == 1 ? "it" : "them"), then sign out again."
    }

    /// An email to Parafield support about a read-only workspace (an open payment dispute, say). It names no account
    /// details: support asks for what it needs.
    nonisolated static let billingSupportEmail = URL(string: "mailto:\(SupportLinks.email)?subject=ParaAir%20Cloud%20read-only%20workspace")!

    nonisolated static func message(_ error: Error) -> String {
        if let error = error as? OAuthError {
            return error == .authorizationDenied ? signInCancelled : error.localizedDescription
        }
        if let error = error as? DriveError { return sentence(error.localizedDescription) }
        return "ParaAir Cloud couldn’t finish that. Try again."
    }

    /// A plan, checkout or billing-portal call: the service may refuse this version for billing alone
    /// (`MIN_CLIENT_VERSION_BILLING`), while files keep working.
    nonisolated static func billingMessage(_ error: Error) -> String {
        guard isUpdateRequired(error), ParaAirCloudVersionGate.shared.refusal() != .service else { return message(error) }
        return updateForBilling
    }
    nonisolated static let updateForBilling = "Update ParaAir to choose or change a plan. Your files keep working meanwhile."

    /// A message from `message` or `billingMessage` that asks for an update, for a sheet to offer Update ParaAir….
    nonisolated static func asksForUpdate(_ message: String) -> Bool { message.hasPrefix("Update ParaAir") }

    /// ParaAir Cloud refused this version of ParaAir (426 `client_too_old`).
    nonisolated static func isUpdateRequired(_ error: Error) -> Bool { ParaAirCloudOutcome.of(error) == .updateRequired }

    /// Core messages are short phrases; shown alone they read as sentences.
    nonisolated private static func sentence(_ text: String) -> String {
        guard let last = text.last, !".!?".contains(last) else { return text }
        return text + "."
    }

    nonisolated private static func code(_ error: Error) -> Int32 { (error as? DriveError)?.code ?? -1 }
}
