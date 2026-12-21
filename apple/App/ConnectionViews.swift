import SwiftUI

// Every text colour here reaches 4.5:1 (WCAG 1.4.3) on the light, dark and black surfaces; the system secondary label
// does not in light, and one accent cannot in both light and dark. The accent is the asset catalog's global accent so
// sheets and full screen covers, which do not inherit .accentColor, use it too.
enum ShelfStyle {
    static let accent = Color("AccentColor")
    /// Fill behind white text and symbols: the light accent in every appearance.
    static let accentFill = Color(UIColor(named: "AccentColor")!.resolvedColor(with: UITraitCollection(userInterfaceStyle: .light)))
    static let secondaryText = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark ? UIColor.secondaryLabel.resolvedColor(with: traits) : UIColor(red: 0.35, green: 0.35, blue: 0.37, alpha: 1)
    })
}

struct ShelfPrimaryTint: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 15, *) { content.tint(ShelfStyle.accentFill) }
        else { content.accentColor(ShelfStyle.accentFill) }
    }
}

struct ConnectionRoot: View {
    @Environment(\.nativeStrings) private var l10n
    @Environment(\.shelfAppearance) private var appearance
    @EnvironmentObject private var downloads: NativeDownloads
    @EnvironmentObject private var connection: ConnectionStore
    var body: some View {
        Group {
            switch connection.screen {
            case .connection(let error): PlaybackContainer(content: ConnectionForm(error: error))
            case .loading:
                PlaybackContainer(content: NativeNavigation {
                    ShelfList {
                        Section { ProgressView(l10n("Opening your library…")) }
                        Section(header: Text(l10n("Offline listening"))) {
                            Button(l10n("Open downloads")) { downloads.presented = true }
                        }
                    }.navigationTitle(l10n("Connect")).navigationBarTitleDisplayMode(.inline)
                })
            case .libraries(let libraries): PlaybackContainer(content: LibraryChooser(libraries: libraries))
            case .shelf(let library): NativeShell(library: library)
            }
        }.background(appearance.background.edgesIgnoringSafeArea(.all))
            .sheet(isPresented: $connection.savedConnectionsPresented) { SavedConnectionsView().environmentObject(connection) }
            .alert(isPresented: Binding(get: { connection.managementError != nil }, set: { if !$0 { connection.managementError = nil } })) {
                Alert(title: Text(l10n("Couldn’t complete this action")), message: Text(connection.managementError ?? ""), dismissButton: .default(Text(l10n("Dismiss"))) { connection.managementError = nil })
            }

    }
}

private enum ConnectionFormPanel: String, Identifiable {
    case migration, diagnostics
    var id: String { rawValue }
}

struct ConnectionForm: View {
    @Environment(\.nativeStrings) private var l10n
    @Environment(\.shelfAppearance) private var appearance
    @EnvironmentObject private var downloads: NativeDownloads
    @EnvironmentObject private var connection: ConnectionStore
    let error: String?
    @State private var password = ""
    @State private var panel: ConnectionFormPanel?
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.sizeCategory) private var sizeCategory

    private var connectionForm: some View {
        ScrollViewReader { scroll in
            ShelfForm {
                if verticalSizeClass != .compact && !sizeCategory.isAccessibilityCategory {
                    InlinePageContent {
                        HStack(spacing: 18) {
                            mark
                            introduction
                        }.listRowBackground(Color.clear)
                    }
                }
                Section {
                    inputs(scroll)
                    if let error {
                        Label { Text(error).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "exclamationmark.triangle") }
                            .font(.callout).foregroundColor(.primary).accessibilityIdentifier("connection-error")
                            .accessibilityElement(children: .combine)
                    }
                    Button(action: connect) {
                        Text(l10n("Connect to your library"))
                            .font(.headline).multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }.nativeGlassButton(prominent: true).modifier(ShelfPrimaryTint())
                        .listRowInsets(EdgeInsets(top: 8, leading: 20, bottom: 6, trailing: 20))
                        .disabled(!canConnect).accessibilityIdentifier("connect")
                    Button {
                        password = ""
                        Task { await connection.connectWithOpenID() }
                    } label: {
                        Text(l10n("Sign in with OpenID"))
                            .foregroundColor(connection.server.isEmpty ? ShelfStyle.secondaryText : ShelfStyle.accent)
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }.buttonStyle(ConnectionLinkStyle())
                        .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 8, trailing: 20))
                        .disabled(connection.server.isEmpty).accessibilityIdentifier("openid-sign-in")
                    if connection.api.credentials != nil {
                        Button(l10n("Cancel")) { Task { await connection.cancelConnection() } }
                    }
                }
                Section(footer: Text(l10n("Connect directly to your Audiobook Loft or compatible Audiobookshelf server. Local HTTP and trusted HTTPS servers are supported.")).foregroundColor(ShelfStyle.secondaryText)) {
                    Button(l10n("Import previous app data")) { NativeHaptic.impact("migration"); panel = .migration }
                    Button(l10n("Diagnostics")) { panel = .diagnostics }.accessibilityIdentifier("connection-diagnostics")
                    Button(l10n("Open downloads")) { downloads.presented = true }
                    if !connection.savedConnections.isEmpty {
                        Button(l10n("Saved connections")) { connection.refreshSavedConnections(); connection.savedConnectionsPresented = true }
                    }
                }
            }
                .overlay(FacingPage {
                    mark
                    introduction
                }, alignment: .trailing)
                .nativeConnectionFormBackground(appearance.background)
                .modifier(ConnectionScrollBoundary())
        }
    }

    var body: some View {
        NativeNavigation {
            connectionForm
                .navigationTitle(l10n("Connect"))
                .navigationBarTitleDisplayMode(.inline)
                .accessibilityIdentifier("connection-screen")
                .toolbar {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        if !downloads.visible.isEmpty {
                            Button { downloads.presented = true } label: {
                                Label(l10n("Open downloads"), systemImage: "arrow.down.circle")
                            }.accessibilityLabel(l10n("Open downloads"))
                        }
                    }
                }
        }
            .sheet(item: $panel) { active in
                NativeNavigation {
                    Group {
                        switch active {
                        case .migration: NativeMigrationImport()
                        case .diagnostics: NativeDiagnosticsView()
                        }
                    }.toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button(l10n("Done")) { panel = nil } } }
                }.listeningSheet().nativeLocalization()
            }
    }

    private var mark: some View {
        Image(systemName: "books.vertical.fill")
            .font(.largeTitle).foregroundColor(ShelfStyle.accent).accessibilityHidden(true)
    }

    private var introduction: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(l10n("Make room for\na good story.").replacingOccurrences(of: "\n", with: " ")).font(.title2.bold())
            Text(l10n("Your books. Your server.\nListen wherever the day takes you.").replacingOccurrences(of: "\n", with: " "))
                .foregroundColor(ShelfStyle.secondaryText)
        }.fixedSize(horizontal: false, vertical: true)
    }

    private var canConnect: Bool { !connection.server.isEmpty && !connection.username.isEmpty }

    private func connect() {
        guard canConnect else { return }
        NativeHaptic.impact("connect")
        let secret = password
        password = ""
        Task { await connection.connect(server: connection.server, username: connection.username, password: secret) }
    }

    @ViewBuilder private func inputs(_ scroll: ScrollViewProxy) -> some View {
        if #available(iOS 16, *) {
            ConnectionInputs(scroll: scroll, server: serverField, username: usernameField, password: passwordField, submit: connect)
        } else {
            Group {
                serverField
                usernameField
                passwordField
            }
        }
    }

    private var serverField: some View {
        field(l10n("Server address"), symbol: "server.rack", value: connection.server) {
            TextField("", text: $connection.server)
                .keyboardType(.URL).textContentType(.URL).autocapitalization(.none).disableAutocorrection(true)
                .accessibilityIdentifier("server")
        }
    }

    private var usernameField: some View {
        field(l10n("Username"), symbol: "person", value: connection.username) {
            TextField("", text: $connection.username).textContentType(.username)
                .autocapitalization(.none).disableAutocorrection(true).accessibilityIdentifier("username")
        }
    }

    private var passwordField: some View {
        field(l10n("Password"), symbol: "key", value: password) {
            SecureField("", text: $password).textContentType(.password).accessibilityIdentifier("password")
        }
    }

    private func field<Content: View>(_ title: String, symbol: String, value: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 14) {
            Image(systemName: symbol).foregroundColor(ShelfStyle.accent).frame(width: 36).accessibilityHidden(true)
            ZStack(alignment: .leading) {
                if value.isEmpty {
                    Text(title).foregroundColor(ShelfStyle.secondaryText).fixedSize(horizontal: false, vertical: true)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
                content().accessibilityLabel(title).frame(minHeight: 44)
            }
        }.listRowInsets(EdgeInsets(top: 5, leading: 20, bottom: 5, trailing: 20))
    }
}

private struct ConnectionScrollBoundary: ViewModifier {
    @Environment(\.verticalSizeClass) private var heightClass

    func body(content: Content) -> some View {
        if #available(iOS 27.1, *), UIDevice.current.userInterfaceIdiom == .phone {
            GeometryReader { geometry in
                let insets = geometry.safeAreaInsets
                let compact = heightClass == .compact
                let spacing: CGFloat = compact ? 16 : 0
                // Form draws through the keyboard and indicator. Keep the status column continuous
                // while ending the short viewport in the space between actions.
                let bounds = Path(CGRect(
                    x: -insets.leading, y: -insets.top,
                    width: geometry.size.width + insets.leading + insets.trailing,
                    height: geometry.size.height + insets.top + (compact ? -spacing : insets.bottom)
                ))
                content.safeAreaPadding(.bottom, spacing)
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .clipShape(bounds)
                    .contentShape(bounds)
            }
        } else { content }
    }
}

private struct ConnectionLinkStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.65 : 1)
    }
}

@available(iOS 16, *)
private struct ConnectionInputs<Server: View, Username: View, Password: View>: View {
    private enum Field { case server, username, password }
    @FocusState private var focus: Field?
    @Environment(\.verticalSizeClass) private var heightClass
    let scroll: ScrollViewProxy
    let server: Server
    let username: Username
    let password: Password
    let submit: () -> Void

    var body: some View {
        server.focused($focus, equals: .server).submitLabel(.next).onSubmit { focus = .username }
        username.focused($focus, equals: .username).submitLabel(.next).onSubmit { focus = .password }
        password.focused($focus, equals: .password).submitLabel(.go).onSubmit(submit)
            .id(Field.password)
            .onChange(of: focus == .password && heightClass == .compact) { revealSubmit in
                if revealSubmit { scroll.scrollTo(Field.password, anchor: .top) }
            }
    }
}

private extension View {
    @ViewBuilder func nativeConnectionFormBackground(_ color: Color) -> some View {
        if #available(iOS 16, *) {
            self.scrollContentBackground(.hidden).background(color).scrollDismissesKeyboard(.interactively)
        } else {
            self
        }
    }
}

struct LibraryChooser: View {
    @Environment(\.nativeStrings) private var l10n
    @Environment(\.shelfAppearance) private var appearance
    @EnvironmentObject private var downloads: NativeDownloads
    @EnvironmentObject private var connection: ConnectionStore
    let libraries: [Library]
    var body: some View {
        NativeNavigation {
            ShelfList {
                if !libraries.isEmpty {
                    Text(l10n("Choose a library to get started.")).foregroundColor(ShelfStyle.secondaryText).listRowBackground(Color.clear)
                }
                Section {
                    ForEach(libraries) { library in
                        Button { NativeHaptic.impact("library"); connection.select(library) } label: {
                            HStack(spacing: 18) {
                                Image(systemName: library.mediaType == "podcast" ? "mic.fill" : "books.vertical.fill")
                                    .font(.title2).foregroundColor(ShelfStyle.accent).frame(width: 38)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(library.name).font(.headline).foregroundColor(.primary)
                                    let kind = l10n(library.mediaType == "podcast" ? "Podcasts" : "Audiobooks & reading")
                                    if kind != library.name { Text(kind).font(.caption).foregroundColor(ShelfStyle.secondaryText) }
                                }
                                Spacer(); Image(systemName: "chevron.right").foregroundColor(ShelfStyle.secondaryText)
                            }.padding(.vertical, 10)
                        }.accessibilityIdentifier("library-\(library.id)")
                    }
                    if libraries.isEmpty { Text(l10n("No libraries are available to this account. Ask your server administrator for access.")).foregroundColor(ShelfStyle.secondaryText) }
                }
                InlinePageContent { accountOptions }
            }.overlay(FacingPage { accountOptions }, alignment: .trailing)
                .navigationTitle(l10n("Your libraries")).navigationBarTitleDisplayMode(.inline)
        }
    }

    @ViewBuilder private var accountOptions: some View {
        Section(header: Text(l10n("Offline listening")).foregroundColor(ShelfStyle.secondaryText)) {
            Button(l10n("Open downloads")) { downloads.presented = true }
        }
        Section(header: Text(l10n("Account")).foregroundColor(ShelfStyle.secondaryText)) {
            Button(l10n("Saved connections")) { connection.refreshSavedConnections(); connection.savedConnectionsPresented = true }
            Button(l10n("Sign out")) { NativeHaptic.impact("sign-out"); connection.signOut() }
        }
    }
}

struct SavedConnectionsView: View {
    @Environment(\.nativeStrings) private var l10n
    @EnvironmentObject private var downloads: NativeDownloads
    @EnvironmentObject private var connection: ConnectionStore
    var body: some View {
        NativeNavigation {
            ShelfList {
                ForEach(connection.savedConnections) { saved in
                    Button { NativeHaptic.impact("connect"); Task { await connection.switchConnection(saved.id) } } label: {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(saved.username).font(.headline).foregroundColor(.primary)
                                Text(saved.server).font(.caption).foregroundColor(ShelfStyle.secondaryText)
                                if saved.id == connection.currentConnectionID { Text(l10n("Current account")).font(.caption).foregroundColor(ShelfStyle.secondaryText) }
                            }
                            Spacer()
                            if saved.id == connection.currentConnectionID { Image(systemName: "checkmark").accessibilityHidden(true) }
                        }.padding(.vertical, 8)
                    }.accessibilityIdentifier("connection-" + saved.server)
                        .accessibilityLabel(l10n("{0} on {1}", saved.username, saved.server))
                        .accessibilityValue(l10n(saved.id == connection.currentConnectionID ? "Selected" : "Not selected"))
                }
            }.listStyle(InsetGroupedListStyle()).navigationTitle(l10n("Saved connections")).navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .navigationBarLeading) {
                    Button(l10n("Done")) { connection.savedConnectionsPresented = false }
                }
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button(l10n("Add server")) { NativeHaptic.impact("add-server"); connection.addServer() }
                    }
                }
        }
    }
}
