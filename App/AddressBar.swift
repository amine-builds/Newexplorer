import SwiftUI

// One part of a pane's address, such as "On My iPhone", "Downloads" or "Photos". Tapping it opens its target.
struct Crumb: Identifiable {
    let id: Int
    let title: String
    let target: Location?
}

extension Location {
    // The full path of what the pane shows: On My iPhone/Downloads/Documents, MSI/shared/Movies, Photos/Others.
    @MainActor var crumbs: [Crumb] {
        var parts: [(String, Location?)] = []
        switch self {
        case let .folder(grant, url):
            parts = Self.folderParts(grant, url)
        case let .place(place):
            parts = [(place.title, .place(place))]
        case let .share(server, path):
            parts = [(server.displayName, nil), (server.name, .share(server, "/"))]
            var current = "/"
            for name in path.split(separator: "/").map(String.init) {
                current = server.child(current, name)
                parts.append((name, .share(server, current)))
            }
        case let .sftp(session, path):
            parts = [(session.displayName, .sftp(session, "/"))]
            var current = "/"
            for name in SFTPSession.normalizePath(path).split(separator: "/").map(String.init) {
                current = session.child(current, name)
                parts.append((name, .sftp(session, current)))
            }
        case let .webdav(session, path):
            parts = [(session.displayName, .webdav(session, "/"))]
            var current = "/"
            for name in WebDAVSession.normalizePath(path).split(separator: "/").map(String.init) {
                current = session.child(current, name)
                parts.append((name, .webdav(session, current)))
            }
        case let .photos(folder):
            parts = [("Photos", .photos(nil))]
            if let folder { parts.append((folder.title, .photos(folder))) }
        case .selectedFiles:
            parts = [("Selected files", nil)]
        case let .archive(ref, inner):
            parts = ref.parent.crumbs.map { ($0.title, $0.target) }
            parts.append((ref.name, .archive(ref, "")))
            var current = ""
            for name in inner.split(separator: "/").map(String.init) {
                current = current.isEmpty ? name : current + "/" + name
                parts.append((name, .archive(ref, current)))
            }
        }
        return parts.enumerated().map { Crumb(id: $0.offset, title: $0.element.0, target: $0.element.1) }
    }
    @MainActor var addressText: String { crumbs.map(\.title).joined(separator: "/") }

    @MainActor private static func folderParts(_ grant: FolderGrant, _ url: URL) -> [(String, Location?)] {
        var parts: [(String, Location?)]
        if Files.samePath(grant.url, Location.documents) {
            // Newexplorer's own folder, where Files shows it.
            let place = grant.place ?? .onMyIPhone
            parts = [(place.title, .place(place)), (Places.appName, .folder(grant, grant.url))]
        } else if let place = grant.place {
            parts = [(place.title, .place(place))]
            if !grant.isPlaceRoot { parts.append((grant.title ?? grant.url.lastPathComponent, .folder(grant, grant.url))) }
        } else {
            parts = pickedFolderParts(grant)
        }
        var current = grant.url
        for name in PaneSpot.path(from: grant.url, to: url) ?? [] {
            current = current.appendingPathComponent(name)
            parts.append((name, .folder(grant, current)))
        }
        return parts
    }

    // A folder opened with "Open a folder in this pane" shows its path from On My iPhone or iCloud Drive.
    @MainActor private static func pickedFolderParts(_ grant: FolderGrant) -> [(String, Location?)] {
        let name = grant.title ?? grant.url.lastPathComponent
        for place in Place.allCases {
            guard let root = Places.shared.root(place), Files.isInside(grant.url, root.url),
                  let names = PaneSpot.path(from: root.url, to: grant.url) else { continue }
            var parts: [(String, Location?)] = [(place.title, Location.place(place))]
            var current = root.url
            for folder in names.dropLast() {
                current = current.appendingPathComponent(folder)
                parts.append((folder, Location.folder(root, current)))
            }
            parts.append((name, Location.folder(grant, grant.url)))
            return parts
        }
        var parts: [(String, Location?)] = []
        let path = grant.url.standardizedFileURL.path
        if let range = path.range(of: "/Mobile Documents/com~apple~CloudDocs/") {
            parts.append((Place.iCloudDrive.title, Location.place(.iCloudDrive)))
            for folder in path[range.upperBound...].split(separator: "/").map(String.init).dropLast() {
                parts.append((folder, nil))
            }
        }
        parts.append((name, Location.folder(grant, grant.url)))
        return parts
    }
}

// The pane's address: tap a part to go back to it. The current folder is in bold at the end.
struct AddressBar: View {
    let crumbs: [Crumb]
    /// Whose address it is: the same path in the other pane is another one.
    var owner: ObjectIdentifier?
    let open: (Location) -> Void

    /// Build 85: during a copy the pane is made anew three times a second. The bar is only drawn when something in it is different.
    var body: some View {
        DrawnAddress(crumbs: crumbs, open: open, key: DrawnAddress.Key(owner: owner, parts: crumbs.map(\.key))).equatable()
    }
}

extension Crumb {
    /// What it says and what it opens.
    struct Key: Equatable, Sendable {
        var title: String
        var place: ObjectIdentifier?
        var path: String?
    }
    var key: Key {
        switch target {
        case nil: return Key(title: title)
        case let .folder(grant, url): return Key(title: title, place: ObjectIdentifier(grant), path: url.absoluteString)
        case let .share(server, path): return Key(title: title, place: ObjectIdentifier(server), path: path)
        case let .sftp(session, path): return Key(title: title, place: ObjectIdentifier(session), path: path)
        case let .webdav(session, path): return Key(title: title, place: ObjectIdentifier(session), path: path)
        case let .archive(ref, inner): return Key(title: title, place: ObjectIdentifier(ref), path: inner)
        case let .photos(folder): return Key(title: title, path: "photos:" + (folder?.id ?? ""))
        case let .place(place): return Key(title: title, path: "place:" + place.rawValue)
        case let .selectedFiles(grants): return Key(title: title, place: grants.first.map { ObjectIdentifier($0) }, path: "\(grants.count)")
        }
    }
}

private struct DrawnAddress: View, Equatable {
    struct Key: Equatable, Sendable {
        var owner: ObjectIdentifier?
        var parts: [Crumb.Key]
    }
    let crumbs: [Crumb]
    let open: (Location) -> Void
    let key: Key

    nonisolated static func == (one: DrawnAddress, other: DrawnAddress) -> Bool { one.key == other.key }

    var body: some View {
        Group {
            if #available(iOS 27, *) {
                EndInView(names: crumbs.map(\.title), path: path)
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) { path }
                        .onAppear { proxy.scrollTo("end", anchor: .trailing) }
                        .onChange(of: crumbs.map(\.title)) { _, _ in proxy.scrollTo("end", anchor: .trailing) }
                }
            }
        }
        .font(.subheadline)
    }

    private var path: some View {
        HStack(spacing: 3) {
            ForEach(crumbs) { crumb in
                if crumb.id > 0 { Text("/").foregroundStyle(Seaglass.faint) }
                if crumb.id == crumbs.count - 1 {
                    Text(crumb.title).fontWeight(.semibold).lineLimit(1)
                } else if let target = crumb.target {
                    Button(crumb.title) { open(target) }.lineLimit(1).buttonStyle(.borderless)
                } else {
                    Text(crumb.title).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Color.clear.frame(width: 1, height: 1).id("end")
        }
    }
}

/// The path on a scroll view of UIKit. The current folder, at the end of the path, is what has to be seen.
/// SwiftUI's own scroll view stood at the end of the folder before, or at the start of the path: it was told to scroll while
/// it still had its old widths, and nothing told it again (measured on the iPhone, iOS 27.2.1).
@available(iOS 27, *)
private struct EndInView<Path: View>: UIViewRepresentable {
    let names: [String]
    let path: Path

    func makeUIView(context: Context) -> PathScrollView { PathScrollView() }
    func updateUIView(_ view: PathScrollView, context: Context) {
        var environment = context.environment
        // The value from the start says that nothing like VoiceOver runs, and nothing updates it here before another folder
        // opens. The path then has no parts for VoiceOver.
        environment.accessibilityEnabled = true
        view.show(AnyView(path.environment(\.self, environment)), names: names)
    }
    /// As wide as it may be, and as high as the path.
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: PathScrollView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? uiView.pathSize.width, height: uiView.pathSize.height)
    }
}

/// Goes to the end of the path in its own layout, where the widths of the path and of the bar are the new ones. It does so
/// for another path and for another width, so a path that was moved with a finger stays there until then. A path that fits
/// stays at the left.
@available(iOS 27, *)
final class PathScrollView: UIScrollView {
    private let host = UIHostingController(rootView: AnyView(EmptyView()))
    private var names: [String] = []
    private var pathWidth: CGFloat = 0, barWidth: CGFloat = 0
    private var goesToTheEnd = true
    private(set) var pathSize = CGSize.zero
    /// How often a path was given to it, for a test.
    private(set) var drawn = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        alwaysBounceHorizontal = true
        scrollsToTop = false
        contentInsetAdjustmentBehavior = .never
        backgroundColor = .clear
        host.view.backgroundColor = .clear
        host.safeAreaRegions = []
        addSubview(host.view)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ path: AnyView, names: [String]) {
        drawn += 1
        host.rootView = path
        pathSize = host.sizeThatFits(in: CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude))
        if names != self.names {
            self.names = names
            goesToTheEnd = true
        }
        invalidateIntrinsicContentSize()
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        host.view.frame = CGRect(x: 0, y: (bounds.height - pathSize.height) / 2, width: pathSize.width, height: pathSize.height)
        contentSize = CGSize(width: pathSize.width, height: bounds.height)
        guard goesToTheEnd || pathWidth != pathSize.width || barWidth != bounds.width else { return }
        goesToTheEnd = false
        (pathWidth, barWidth) = (pathSize.width, bounds.width)
        contentOffset = CGPoint(x: max(pathSize.width - bounds.width, 0), y: 0)
    }
}

// Tab mode: Chrome-style tabs along the bottom, one for each pane.
struct PaneTabs: View {
    @ObservedObject var first: Pane
    @ObservedObject var second: Pane
    @Binding var active: Int

    var body: some View {
        HStack(spacing: 6) {
            tab(first, index: 0)
            tab(second, index: 1)
        }
        .padding(.horizontal, 10)
    }
    private func tab(_ pane: Pane, index: Int) -> some View {
        let selected = active == index
        return Button { active = index } label: {
            HStack(spacing: 6) {
                Image(systemName: pane.location.symbol)
                Text(pane.location.crumbs.last?.title ?? pane.location.title).lineLimit(1)
                Spacer(minLength: 0)
            }
            .font(.footnote.weight(selected ? .semibold : .regular))
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity)
            .background(selected ? Seaglass.accent.opacity(0.14) : Seaglass.panel, in: Capsule())
            .overlay { Capsule().strokeBorder(selected ? Seaglass.accent : Color.secondary.opacity(0.2)).allowsHitTesting(false) }
        }
        .buttonStyle(.plain)
        .foregroundStyle(selected ? .primary : .secondary)
        .accessibilityLabel("Tab " + pane.location.addressText)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("tab-\(index)")
    }
}
