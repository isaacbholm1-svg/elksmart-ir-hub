import SwiftUI

enum LibrarySort: String, CaseIterable, Identifiable {
    case newest, oldest, name, kind
    var id: String { rawValue }
    var title: String {
        switch self {
        case .newest: return "Newest first"
        case .oldest: return "Oldest first"
        case .name: return "Name"
        case .kind: return "Type"
        }
    }
}

/// Small in-memory cache so the grid doesn't decode thumbnails on every redraw.
final class ThumbnailCache {
    static let shared = ThumbnailCache()
    private let cache = NSCache<NSString, UIImage>()

    func image(_ url: URL) -> UIImage? {
        let stamp = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSince1970 ?? 0
        let key = "\(url.path)#\(stamp)" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        guard let image = UIImage(contentsOfFile: url.path) else { return nil }
        cache.setObject(image, forKey: key)
        return image
    }
}

struct LibraryView: View {
    @EnvironmentObject var library: ScanLibrary
    @State private var search = ""
    @AppStorage("library.sort") private var sort = LibrarySort.newest.rawValue
    @State private var filter: ScanKind?
    @State private var renaming: ScanRecord?
    @State private var newName = ""
    @State private var deleting: ScanRecord?

    private var shown: [ScanRecord] {
        var list = library.scans
        if let filter { list = list.filter { $0.kind == filter } }
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        if !q.isEmpty {
            list = list.filter { $0.name.lowercased().contains(q) || $0.kind.title.lowercased().contains(q) }
        }
        switch LibrarySort(rawValue: sort) ?? .newest {
        case .newest: list.sort { $0.created > $1.created }
        case .oldest: list.sort { $0.created < $1.created }
        case .name: list.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        case .kind: list.sort { ($0.kind.title, $1.created) < ($1.kind.title, $0.created) }
        }
        return list
    }

    var body: some View {
        NavigationStack {
            Group {
                if library.scans.isEmpty {
                    ContentUnavailableView("No scans yet", systemImage: "cube.transparent",
                                           description: Text("Your scans show up here, and in the Files app under On My iPhone → 3D Scanner."))
                } else if shown.isEmpty {
                    ContentUnavailableView.search(text: search)
                } else {
                    ScrollView {
                        filterBar
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 158), spacing: 12)], spacing: 12) {
                            ForEach(shown) { scan in
                                NavigationLink(value: scan.id) {
                                    ScanCard(scan: scan, folder: library.folderURL(scan))
                                }
                                .buttonStyle(.plain)
                                .contextMenu {
                                    Button {
                                        newName = scan.name
                                        renaming = scan
                                    } label: { Label("Rename", systemImage: "pencil") }
                                    Button(role: .destructive) {
                                        deleting = scan
                                    } label: { Label("Delete", systemImage: "trash") }
                                }
                            }
                        }
                        .padding(.horizontal)
                        .padding(.bottom)
                    }
                }
            }
            .navigationTitle("Library")
            .navigationDestination(for: UUID.self) { id in ScanDetailView(scanID: id) }
            .searchable(text: $search, prompt: "Search scans")
            .refreshable { library.reload() }
            .toolbar {
                Menu {
                    Picker("Sort", selection: $sort) {
                        ForEach(LibrarySort.allCases) { Text($0.title).tag($0.rawValue) }
                    }
                } label: {
                    Image(systemName: "arrow.up.arrow.down.circle")
                }
            }
            .alert("Rename scan", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("Name", text: $newName)
                Button("Save") {
                    if var s = renaming, !newName.trimmingCharacters(in: .whitespaces).isEmpty {
                        s.name = newName
                        library.save(s)
                    }
                }
                Button("Cancel", role: .cancel) {}
            }
            .confirmationDialog("Delete \(deleting?.name ?? "scan") and all its files?",
                                isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                                titleVisibility: .visible) {
                Button("Delete", role: .destructive) {
                    if let d = deleting { library.delete(d) }
                }
            }
        }
    }

    private var filterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                chip("All", icon: "square.grid.2x2", selected: filter == nil) { filter = nil }
                ForEach(ScanKind.allCases) { kind in
                    chip(kind.title, icon: kind.icon, selected: filter == kind) { filter = filter == kind ? nil : kind }
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 6)
        }
    }

    private func chip(_ title: String, icon: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(selected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.thinMaterial), in: Capsule())
                .foregroundStyle(selected ? Color.white : Color.primary)
        }
        .buttonStyle(.plain)
    }
}

struct ScanCard: View {
    let scan: ScanRecord
    let folder: URL

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .topLeading) {
                Group {
                    if let t = scan.thumbnail, let image = ThumbnailCache.shared.image(folder.appendingPathComponent(t)) {
                        Image(uiImage: image).resizable().scaledToFill()
                    } else {
                        ZStack {
                            LinearGradient(colors: scan.kind.gradient, startPoint: .topLeading, endPoint: .bottomTrailing)
                            Image(systemName: scan.kind.icon).font(.system(size: 40, weight: .semibold)).foregroundStyle(.white.opacity(0.9))
                        }
                    }
                }
                .frame(height: 150)
                .frame(maxWidth: .infinity)
                .clipped()
                Image(systemName: scan.kind.icon)
                    .font(.caption.bold())
                    .padding(6)
                    .background(.ultraThinMaterial, in: Circle())
                    .padding(6)
            }
            .clipShape(RoundedRectangle(cornerRadius: 14))
            Text(scan.name).font(.subheadline.weight(.semibold)).lineLimit(1)
            HStack(spacing: 4) {
                if scan.status != "ready" {
                    Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
                    Text(statusText(scan)).foregroundStyle(.orange).lineLimit(1)
                } else {
                    Text(scan.created.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
                }
            }
            .font(.caption)
        }
        .contentShape(Rectangle())
    }
}

func statusText(_ scan: ScanRecord) -> String {
    switch scan.status {
    case "capturing": return "Unfinished capture"
    case "processing": return "Processing was interrupted"
    case "needsModel": return "Photos saved, model not built"
    case "failed": return "Failed: \(scan.message ?? "unknown error")"
    default: return scan.status
    }
}

struct ShareItem: Identifiable {
    let id = UUID()
    let url: URL
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
