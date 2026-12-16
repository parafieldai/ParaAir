import SwiftUI
import AppKit
import StreamDriveCore

/// Connecting storage, one step at a time: which kind, signing in where the provider has that, then only what is still
/// needed. What most people never change waits under More options. Reconnecting starts at the second step, with the
/// storage it is for already filled in.
struct AddStorageSheet: View {
    @ObservedObject var model: ConnectionsModel
    @State private var chosen = false
    @State private var showsMore = false
    /// Connect was pressed, so the model going idle without an error means it is saved.
    @State private var connecting = false
    @Environment(\.dismiss) private var dismiss
    private let saved: (String) -> Void

    /// `chosen` opens on the form, for the snapshot harness. `saved` gets what the model says once it is connected.
    init(model: ConnectionsModel, chosen: Bool = false, saved: @escaping (String) -> Void = { _ in }) {
        self.model = model
        self.saved = saved
        _chosen = State(initialValue: chosen || model.isReconnecting)
    }

    var body: some View {
        Group {
            if chosen { form } else { providers }
        }
        .airAnimation(value: chosen)
        .airAnimation(value: [model.error ?? "", String(model.isBusy), String(signedIn)])
        .onChange(of: model.isBusy) { _, busy in
            guard !busy, connecting else { return }
            connecting = false
            if model.error == nil { saved(model.status); dismiss() }
        }
        // A renewal asked for while the list of kinds is showing goes to its form.
        .onChange(of: model.reconnectTarget?.id) { _, id in if id != nil { chosen = true } }
    }

    // MARK: - Which storage

    private var providers: some View {
        AirSheet(title: "Add storage", width: 440) {
            VStack(spacing: 10) {
                ForEach(ConnectionProvider.allCases, id: \.self) { provider in
                    Button { model.selectProvider(provider); chosen = true } label: {
                        HStack(spacing: 14) {
                            Image(systemName: provider.symbol).font(.title3).foregroundStyle(Air.accent).frame(width: 26).accessibilityHidden(true)
                            Text(provider.title).fontWeight(.medium)
                            Spacer(minLength: 0)
                            AirChevron(open: false)
                        }
                    }
                    .buttonStyle(.airCard)
                }
            }
        } actions: {
            Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
        }
    }

    // MARK: - What it needs

    /// A provider that signs in through the browser asks for that first, and for the bucket only afterwards.
    private var signsIn: Bool { model.provider == .awsS3 || model.provider == .cloudflareR2 && model.cloudflareAccess == .browser }
    private var signedIn: Bool { model.provider == .awsS3 ? model.awsAuthorized : model.cloudflareAuthorized }
    /// Also when a renewal signed in but couldn't reach its storage: signing in again is the way on.
    private var asksSignIn: Bool { signsIn && (!signedIn || model.isReconnecting && model.error != nil && !model.canVerify) }

    private var form: some View {
        AirSheet(title: model.reconnectTarget.map { "Reconnect \($0.name)" } ?? model.provider.title, width: 440) {
            VStack(alignment: .leading, spacing: 18) {
                Group {
                    switch model.provider {
                    case .cloudflareR2: if signsIn { cloudflare } else { r2Token }
                    case .awsS3: aws
                    case .backblazeB2, .customS3: keys
                    }
                    if !signsIn || signedIn { more }
                }
                .disabled(model.isBusy)
                progress
            }
        } actions: {
            if !model.isReconnecting {
                // Back forgets the sign-in too, so choosing the same kind again starts over (ConnectionsModel.selectProvider).
                Button("Back") { model.cancel(); connecting = false; chosen = false }.disabled(connecting)
            } else {
                AirButton("Add Different Storage Instead", label: "Add New") { model.beginNewConnection(); chosen = false }.disabled(model.isBusy)
            }
            Spacer(minLength: 0)
            Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            if !asksSignIn {
                Button("Connect") { connecting = true; model.verifyAndSave() }
                    .buttonStyle(.airProminent).keyboardShortcut(.defaultAction)
                    .disabled(model.isBusy || !model.canVerify)
            } else {
                Button("Sign In") { model.provider == .awsS3 ? model.signInAWS() : model.signInCloudflare() }
                    .buttonStyle(.airProminent).keyboardShortcut(.defaultAction)
                    .disabled(model.isBusy || model.provider == .awsS3 && (model.awsStartURL.isEmpty || model.awsSSORegion.isEmpty))
            }
        }
    }

    /// What the model is doing, or what went wrong.
    @ViewBuilder private var progress: some View {
        if model.isBusy {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(model.status).foregroundStyle(Air.quiet).fixedSize(horizontal: false, vertical: true)
            }
            if let url = model.publicAuthorizationURL {
                VStack(alignment: .leading, spacing: Air.Space.sm) {
                    HStack {
                        BrowserSignInLinkField(value: url.absoluteString)
                        Button("Copy Link", action: model.copyAuthorizationLink)
                    }
                    Text("Paste this link into the browser profile you want to authorize.").font(.callout).foregroundStyle(Air.quiet)
                }
            }
        } else if let error = model.error {
            ErrorLine(text: error)
        }
    }

    // MARK: Cloudflare R2

    @ViewBuilder private var r2Token: some View {
        // How to connect comes first: someone without an API token signs in instead.
        if !model.isReconnecting { accessSwitch }
        AirHint("In R2, choose Manage API tokens and create one with Object Read & Write for this bucket. Cloudflare shows the secret only once.",
                title: "Where to find these", link: ("Open R2 in Cloudflare", "https://dash.cloudflare.com/?to=/:account/r2/overview"))
        AirFieldRow(title: "Account ID") { TextField("Account ID", text: $model.r2AccountID, prompt: Text("32 characters, shown in R2")) }
        HStack(alignment: .top, spacing: Air.Space.md) {
            AirFieldRow(title: "Bucket") { TextField("Bucket", text: $model.bucketName, prompt: Text("existing-bucket-name")) }
            // A bucket made in the EU or US jurisdiction has its own address; the wrong one fails as "bucket not found".
            VStack(alignment: .leading, spacing: 6) {
                Text("Location").font(.callout).foregroundStyle(Air.quiet)
                AirMenuPicker("Bucket location", selection: $model.r2Jurisdiction, value: Self.jurisdictionTitle(model.r2Jurisdiction)) {
                    ForEach([CloudflareR2Provider.Jurisdiction.standard, .eu, .us], id: \.self) { Text(Self.jurisdictionTitle($0)).tag($0) }
                }
            }
            .fixedSize()
        }
        AirFieldRow(title: "Access key ID") { SecureField("Access key ID", text: $model.accessKey) }
        AirFieldRow(title: "Secret access key", note: "Kept in this Mac’s Keychain.") { SecureField("Secret access key", text: $model.secretKey) }
    }

    @ViewBuilder private var cloudflare: some View {
        if !model.cloudflareAuthorized {
            Text("Sign in with Cloudflare, then choose a bucket.").fixedSize(horizontal: false, vertical: true)
            AirHint("Cloudflare grants R2 access for the account you authorize. ParaAir uses only the bucket you choose, but the sign-in itself covers the account’s R2 storage.",
                    title: "What ParaAir can see")
            Toggle("Open my browser automatically", isOn: $model.openDefaultBrowserAutomatically).toggleStyle(.checkbox)
            // Here too, not only under More options: whoever can't sign in has to find the way back to a token.
            if !model.isReconnecting { accessSwitch }
            if Bundle.main.object(forInfoDictionaryKey: "StreamDriveCloudflareClientID") == nil { developerSignIn }
        } else if model.cloudflareAccounts.isEmpty {
            Text("No authorized Cloudflare accounts were returned. Sign in again and allow access to an account with R2.")
                .foregroundStyle(Air.quiet).fixedSize(horizontal: false, vertical: true)
            signInAgain
        } else {
            LabeledContent("Account") {
                AirMenuPicker("Account", selection: Binding(get: { model.cloudflareAccountID }, set: { model.selectCloudflareAccount($0) }),
                              value: model.cloudflareAccounts.first { $0.id == model.cloudflareAccountID }?.name ?? "Choose") {
                    Text("Choose an account").tag("")
                    ForEach(model.cloudflareAccounts, id: \.id) { Text($0.name).tag($0.id) }
                }
            }
            .disabled(model.isReconnecting)
            if !model.cloudflareAccountID.isEmpty { cloudflareBucket }
            signInAgain
        }
    }

    /// Signed in, perhaps as the wrong person or with too little access: signing in again is always one click away.
    private var signInAgain: some View {
        HStack(spacing: Air.Space.sm) {
            Text(model.provider == .awsS3 ? "Signed in to AWS." : "Signed in to Cloudflare.").font(.callout).foregroundStyle(Air.quiet)
            AirButton(model.provider == .awsS3 ? "Sign in to AWS again" : "Sign in to Cloudflare again", label: "Sign In Again") {
                model.provider == .awsS3 ? model.signInAWS() : model.signInCloudflare()
            }
            .buttonStyle(.airText)
            .disabled(model.isBusy || model.provider == .awsS3 && (model.awsStartURL.isEmpty || model.awsSSORegion.isEmpty))
        }
    }

    @ViewBuilder private var cloudflareBucket: some View {
        LabeledContent("Bucket") {
            AirMenuPicker("Bucket", selection: $model.cloudflareBucketName, value: model.cloudflareBucketName.isEmpty ? "Choose" : model.cloudflareBucketName) {
                Text("Choose a bucket").tag("")
                ForEach(model.cloudflareBuckets, id: \.name) { Text($0.name).tag($0.name) }
            }
            .disabled(model.isReconnecting)
            Button("Reload", systemImage: "arrow.clockwise", action: model.loadCloudflareBuckets).labelStyle(.iconOnly).help("Reload the bucket list")
        }
        if model.cloudflareBucketListState == .loaded, model.cloudflareBuckets.isEmpty {
            Text("No buckets in this account’s default jurisdiction. Create a Standard bucket below, or choose another account.")
                .font(.callout).foregroundStyle(Air.quiet).fixedSize(horizontal: false, vertical: true)
        } else if model.cloudflareBucketListState == .failed {
            Text("The bucket list couldn’t load. Check the message below, then reload.").font(.callout).foregroundStyle(Air.quiet)
        }
        if !model.isReconnecting {
            AirFieldRow(title: "Or make a new bucket", note: "You confirm before anything is created. Cloudflare bills storage and requests.") {
                TextField("New bucket name", text: $model.cloudflareNewBucketName, prompt: Text("my-paraair-drive"))
            }
            Button("Create", action: model.createCloudflareBucket)
                .disabled(model.cloudflareNewBucketName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private var developerSignIn: some View {
        DisclosureGroup("Developer sign-in setup") {
            VStack(alignment: .leading, spacing: Air.Space.md) {
                AirFieldRow(title: "Registered public client ID") { TextField("Registered public client ID", text: $model.cloudflareClientID) }
                Text("Register a public PKCE client with callback http://127.0.0.1:49731/oauth/callback, account-settings.read, workers-r2.write and refresh-token support. No client secret belongs in this app.")
                    .font(.callout).foregroundStyle(Air.quiet).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Save", action: model.saveRegistration)
                    AirLink("Registration documentation", destination: URL(string: "https://developers.cloudflare.com/fundamentals/oauth/create-an-oauth-client/")!)
                }
            }
        }
    }

    // MARK: Amazon S3

    @ViewBuilder private var aws: some View {
        if !model.awsAuthorized {
            AirHint("AWS sign-in uses IAM Identity Center. Your organization provides the start URL and region.", title: "Where to find these")
            AirFieldRow(title: "Start URL") { TextField("Start URL", text: $model.awsStartURL, prompt: Text("https://example.awsapps.com/start")) }
                .disabled(model.isReconnecting)
            AirFieldRow(title: "Identity Center region") { TextField("Identity Center region", text: $model.awsSSORegion, prompt: Text("us-east-1")) }
        } else if model.awsAccounts.isEmpty {
            Text("No AWS accounts are assigned to this sign-in. Sign in again as someone with an account assigned, or ask your administrator.")
                .foregroundStyle(Air.quiet).fixedSize(horizontal: false, vertical: true)
            signInAgain
        } else {
            LabeledContent("Account") {
                AirMenuPicker("AWS account", selection: Binding(get: { model.awsAccountID }, set: { model.selectAWSAccount($0) }),
                              value: model.awsAccounts.first { $0.accountID == model.awsAccountID }.map { $0.accountName ?? $0.accountID } ?? "Choose") {
                    Text("Choose an account").tag("")
                    ForEach(model.awsAccounts) { Text($0.accountName ?? $0.accountID).tag($0.accountID) }
                }
            }
            .disabled(model.isReconnecting)
            if !model.awsAccountID.isEmpty {
                LabeledContent("Role") {
                    AirMenuPicker("Role", selection: $model.awsRoleName, value: model.awsRoleName.isEmpty ? "Choose" : model.awsRoleName) {
                        Text("Choose a role").tag("")
                        ForEach(model.awsRoles) { Text($0.roleName).tag($0.roleName) }
                    }
                }
                .disabled(model.isReconnecting)
                if model.awsRoles.isEmpty, !model.isBusy { Text("No roles were returned for this account.").foregroundStyle(Air.quiet) }
            }
            AirFieldRow(title: "Bucket") { TextField("Bucket", text: $model.bucketName, prompt: Text("existing-bucket-name")) }
                .disabled(model.isReconnecting)
            AirFieldRow(title: "Bucket region", note: "Can differ from the Identity Center region. ParaAir doesn’t create AWS buckets.") {
                TextField("Bucket region", text: $model.bucketRegion, prompt: Text("us-west-2"))
            }
            .disabled(model.isReconnecting)
            signInAgain
        }
    }

    // MARK: Keys

    @ViewBuilder private var keys: some View {
        let b2 = model.provider == .backblazeB2
        if b2 {
            AirHint("Use an application key restricted to your existing bucket, with its S3 endpoint and region.", title: "Where to find these",
                    link: ("B2 S3 setup guide", "https://www.backblaze.com/apidocs/introduction-to-the-s3-compatible-api"))
        }
        AirFieldRow(title: "Endpoint") {
            TextField("Endpoint", text: $model.endpoint, prompt: Text(b2 ? "https://s3.us-west-004.backblazeb2.com" : "https://s3.example.com"))
        }
        .disabled(model.isReconnecting)
        HStack(alignment: .top, spacing: Air.Space.md) {
            AirFieldRow(title: "Bucket") { TextField("Bucket", text: $model.bucketName, prompt: Text("existing-bucket-name")) }
            AirFieldRow(title: "Region") { TextField("Region", text: $model.bucketRegion, prompt: Text(b2 ? "us-west-004" : "us-east-1")) }
        }
        .disabled(model.isReconnecting)
        AirFieldRow(title: b2 ? "Application key ID" : "Access key ID") { SecureField("Key ID", text: $model.accessKey) }
        AirFieldRow(title: b2 ? "Application key" : "Secret access key", note: "Kept in this Mac’s Keychain.") { SecureField("Key", text: $model.secretKey) }
    }

    // MARK: More options

    private var more: some View {
        DisclosureGroup("More options", isExpanded: $showsMore) {
            VStack(alignment: .leading, spacing: 18) {
                AirFieldRow(title: "Name in ParaAir", note: "Starts as the bucket’s name.") {
                    TextField("Name", text: $model.connectionName, prompt: Text("Shown in ParaAir"))
                }
                if model.provider == .backblazeB2 || model.provider == .customS3 {
                    AirFieldRow(title: "Session token (optional)") { SecureField("Session token", text: $model.sessionToken) }
                }
                // Signed in with Cloudflare: the way back to an API token, out of the way of the bucket choice.
                if model.provider == .cloudflareR2, signsIn, !model.isReconnecting { accessSwitch }
            }
        }
    }

    /// The other way to reach R2.
    private var accessSwitch: some View {
        LabeledContent("Connect with") {
            AirSegmented("Connect with", selection: Binding(get: { model.cloudflareAccess }, set: { model.selectCloudflareAccess($0) }),
                         options: [(ConnectionsModel.CloudflareAccess.apiToken, "API token"), (.browser, "Sign-in")])
        }
    }

    static func jurisdictionTitle(_ jurisdiction: CloudflareR2Provider.Jurisdiction) -> String {
        switch jurisdiction {
        case .standard: return "Standard"
        case .eu: return "European Union"
        case .us: return "United States"
        }
    }
}

/// An explanation for whoever wants it: a quiet button, and a popover with the text and where to go.
struct AirHint: View {
    let text: String
    let title: String
    var link: (title: String, url: String)?
    @State private var open = false

    init(_ text: String, title: String, link: (String, String)? = nil) { self.text = text; self.title = title; self.link = link.map { (title: $0.0, url: $0.1) } }

    var body: some View {
        Button { open = true } label: {
            HStack(spacing: 6) { Image(systemName: "questionmark.circle"); Text(title) }
        }
        .buttonStyle(.airText)
        .popover(isPresented: $open, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: Air.Space.md) {
                Text(text).fixedSize(horizontal: false, vertical: true)
                if let link, let url = URL(string: link.url) { AirLink(link.title, destination: url) }
            }
            .padding(18).frame(width: 300, alignment: .leading)
        }
    }
}
