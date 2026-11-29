import QuickLook
import SwiftUI

struct ScanDetailView: View {
    @EnvironmentObject var library: ScanLibrary
    @Environment(\.dismiss) private var dismiss
    let scanID: UUID

    @State private var share: ShareItem?
    @State private var quickLook: URL?
    @State private var preparing: String?
    @State private var renaming = false
    @State private var newName = ""
    @State private var confirmDelete = false
    @State private var working = false
    @State private var workStage = ""
    @State private var workProgress = 0.0
    @State private var errorText: String?
    @State private var showReprocess = false
    @State private var showPoints = false

    private var scan: ScanRecord? { library.scans.first { $0.id == scanID } }

    var body: some View {
        if let scan {
            content(scan)
        } else {
            ContentUnavailableView("Scan deleted", systemImage: "trash")
        }
    }

    private func content(_ scan: ScanRecord) -> some View {
        let folder = library.folderURL(scan)
        let pointsURL = folder.appendingPathComponent("dataset/points3D.ply")
        let hasPoints = scan.kind == .space && FileManager.default.fileExists(atPath: pointsURL.path)
        let viewerURL: URL? = (showPoints && hasPoints) ? pointsURL : scan.model.map { folder.appendingPathComponent($0) }

        return VStack(spacing: 0) {
            if let viewerURL {
                ModelViewerPanel(url: viewerURL)
                    .id("\(viewerURL.path)|\(scan.status)|\(working)")
                    .frame(height: 360)
                    .overlay(alignment: .topLeading) {
                        if hasPoints {
                            Picker("View", selection: $showPoints) {
                                Text("Model").tag(false)
                                Text("Points").tag(true)
                            }
                            .pickerStyle(.segmented)
                            .frame(width: 170)
                            .padding(10)
                        }
                    }
            } else if let t = scan.thumbnail, let image = UIImage(contentsOfFile: folder.appendingPathComponent(t).path) {
                Image(uiImage: image).resizable().scaledToFill().frame(height: 260).clipped()
            }
            List {
                quickActions(scan, folder: folder)
                if let plan = scan.floorPlan, let image = ThumbnailCache.shared.image(folder.appendingPathComponent(plan)) {
                    Section("Floor plan") {
                        Image(uiImage: image).resizable().scaledToFit()
                            .onTapGesture { quickLook = folder.appendingPathComponent(plan) }
                        Text("Tap to zoom. Export as PNG or printable PDF below.").font(.caption).foregroundStyle(.secondary)
                    }
                }
                if scan.status != "ready" {
                    Section { Label(statusText(scan), systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                }
                if working {
                    Section {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(workStage).font(.subheadline)
                            ProgressView(value: workProgress)
                            Text("Keep the app open.").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                } else {
                    if scan.kind == .object && scan.model == nil {
                        Section {
                            Button { buildObject(scan) } label: { Label("Build 3D model on this device", systemImage: "cube.fill") }
                        } footer: {
                            Text("Or export the photos and build a full-detail model on a computer.")
                        }
                    }
                    if scan.kind == .space && RawScan.exists(in: folder) {
                        Section {
                            Button { showReprocess = true } label: { Label("Re-process with other settings", systemImage: "wand.and.stars") }
                        } footer: {
                            Text("Change range, texture resolution, smoothing or clean-up and rebuild the model from the original scan.")
                        }
                    }
                }
                if !scan.info.isEmpty {
                    Section("Details") {
                        ForEach(scan.info, id: \.self) { item in
                            LabeledContent(item.key) {
                                Text(item.value).multilineTextAlignment(.trailing)
                            }
                        }
                        LabeledContent("Captured", value: scan.created.formatted(date: .abbreviated, time: .shortened))
                    }
                }
                Section {
                    ForEach(scan.exports, id: \.self) { item in
                        Button {
                            export(item, scan: scan)
                        } label: {
                            HStack {
                                Label(item.label, systemImage: item.icon ?? "square.and.arrow.up")
                                Spacer()
                                if preparing == item.path { ProgressView() } else { Image(systemName: "square.and.arrow.up").foregroundStyle(.secondary) }
                            }
                        }
                        .disabled(preparing != nil)
                    }
                } header: {
                    Text("Export & share")
                } footer: {
                    Text("Everything is also in the Files app: On My iPhone → 3D Scanner → Scans → \(scan.folder).")
                }
            }
        }
        .navigationTitle(scan.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Menu {
                Button {
                    newName = scan.name
                    renaming = true
                } label: { Label("Rename", systemImage: "pencil") }
                Button(role: .destructive) {
                    confirmDelete = true
                } label: { Label("Delete", systemImage: "trash") }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
        }
        .sheet(item: $share) { item in ShareSheet(items: [item.url]) }
        .sheet(isPresented: $showReprocess) {
            NavigationStack {
                Form {
                    SpaceSettingsForm(showCaptureOptions: false)
                    Section {
                        Button {
                            showReprocess = false
                            reprocess(scan)
                        } label: {
                            Label("Re-process now", systemImage: "wand.and.stars").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .listRowBackground(Color.clear)
                    } footer: {
                        Text("These settings are also remembered for new Space scans.")
                    }
                }
                .navigationTitle("Re-process")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { showReprocess = false } } }
            }
        }
        .quickLookPreview($quickLook)
        .alert("Rename scan", isPresented: $renaming) {
            TextField("Name", text: $newName)
            Button("Save") {
                var s = scan
                if !newName.trimmingCharacters(in: .whitespaces).isEmpty { s.name = newName }
                library.save(s)
            }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Delete this scan and all its files?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                library.delete(scan)
                dismiss()
            }
        }
        .alert("Problem", isPresented: Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })) {
            Button("OK") {}
        } message: {
            Text(errorText ?? "")
        }
    }

    @ViewBuilder
    private func quickActions(_ scan: ScanRecord, folder: URL) -> some View {
        let usdz = scan.model.map { folder.appendingPathComponent($0) }.flatMap { $0.pathExtension.lowercased() == "usdz" ? $0 : nil }
        let main = scan.exports.first
        if usdz != nil || main != nil {
            Section {
                HStack(spacing: 12) {
                    if let usdz {
                        actionButton("View in AR", icon: "arkit") { quickLook = usdz }
                    }
                    if let main {
                        actionButton("Share", icon: "square.and.arrow.up") { export(main, scan: scan) }
                    }
                    if let glb = scan.exports.first(where: { $0.path == "model.glb" }) {
                        actionButton("GLB", icon: "cube.fill") { export(glb, scan: scan) }
                    }
                }
                .buttonStyle(.plain)
                .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
            }
        }
    }

    private func actionButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: icon).font(.title3)
                Text(title).font(.caption.weight(.medium))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
            .foregroundStyle(Color.accentColor)
        }
    }

    private func export(_ item: ExportItem, scan: ScanRecord) {
        let url = library.folderURL(scan).appendingPathComponent(item.path)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            errorText = "That file is missing."
            return
        }
        if !isDir.boolValue {
            share = ShareItem(url: url)
            return
        }
        preparing = item.path
        let name = "\(scan.name) - \(url.lastPathComponent)".replacingOccurrences(of: "/", with: "-")
        Task.detached {
            let result = Result { try Zipper.zip(folder: url, named: name) }
            await MainActor.run {
                preparing = nil
                switch result {
                case .success(let zip): share = ShareItem(url: zip)
                case .failure(let error): errorText = error.localizedDescription
                }
            }
        }
    }

    private func buildObject(_ scan: ScanRecord) {
        working = true
        workStage = "Building model with photogrammetry…"
        workProgress = 0
        Task {
            do {
                _ = try await PhotogrammetryRunner.buildModel(for: scan, library: library) { workProgress = $0 }
            } catch {
                errorText = error.localizedDescription
            }
            working = false
        }
    }

    private func reprocess(_ scan: ScanRecord) {
        working = true
        workStage = "Starting…"
        workProgress = 0
        showPoints = false
        Task {
            do {
                _ = try await ScanJobs.processSpace(scan: scan, library: library, options: SpaceSettingsForm.savedOptions()) { stage, value in
                    workStage = stage
                    workProgress = value
                }
            } catch {
                errorText = error.localizedDescription
            }
            working = false
        }
    }
}
