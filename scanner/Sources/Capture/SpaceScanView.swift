import ARKit
import RealityKit
import SwiftUI

enum RangePreset: String, CaseIterable, Identifiable {
    case object, room, large
    var id: String { rawValue }
    var title: String {
        switch self {
        case .object: return "Object"
        case .room: return "Room"
        case .large: return "Large"
        }
    }
    var meters: Float {
        switch self {
        case .object: return 1.6
        case .room: return 4.5
        case .large: return 7
        }
    }
    var hint: String {
        switch self {
        case .object: return "Keeps only what you scanned from up close (furniture, statues, cars, people). Background is cut away."
        case .room: return "Rooms and interiors."
        case .large: return "Big spaces, facades, outdoors. Far surfaces are less detailed."
        }
    }
}

/// Settings for Space scans, remembered between scans.
struct SpaceSettingsForm: View {
    @AppStorage("space.ultra") var ultra = false
    @AppStorage("space.range") var range = RangePreset.room.rawValue
    @AppStorage("space.quality") var quality = MeshProcessingOptions.TextureQuality.high.rawValue
    @AppStorage("space.smooth") var smooth = true
    @AppStorage("space.floaters") var floaters = true
    @AppStorage("space.untextured") var untextured = false
    @AppStorage("space.exposure") var exposure = true
    var showCaptureOptions = true

    /// The saved options, read straight from UserDefaults (usable outside a view).
    static func savedOptions() -> MeshProcessingOptions {
        let d = UserDefaults.standard
        func bool(_ key: String, _ fallback: Bool) -> Bool { d.object(forKey: key) as? Bool ?? fallback }
        return MeshProcessingOptions(
            smooth: bool("space.smooth", true), removeFloaters: bool("space.floaters", true),
            removeUntextured: bool("space.untextured", false), balanceExposure: bool("space.exposure", true),
            maxDistance: (RangePreset(rawValue: d.string(forKey: "space.range") ?? "") ?? .room).meters,
            textureQuality: MeshProcessingOptions.TextureQuality(rawValue: d.string(forKey: "space.quality") ?? "") ?? .high)
    }

    var body: some View {
        Section {
            Picker("What are you scanning?", selection: $range) {
                ForEach(RangePreset.allCases) { Text($0.title).tag($0.rawValue) }
            }
            .pickerStyle(.segmented)
            Text((RangePreset(rawValue: range) ?? .room).hint).font(.footnote).foregroundStyle(.secondary)
        } header: {
            Text("Range")
        }
        Section {
            if showCaptureOptions {
                Toggle("Ultra-sharp photos (12 MP stills)", isOn: $ultra)
                    .disabled(!MeshCapture.supportsHighRes)
            }
            Picker("Texture resolution", selection: $quality) {
                ForEach(MeshProcessingOptions.TextureQuality.allCases) { Text($0.title).tag($0.rawValue) }
            }
            Toggle("Balance colours between photos", isOn: $exposure)
        } header: {
            Text("Colour & texture")
        } footer: {
            Text(showCaptureOptions
                 ? "Ultra-sharp photos give much crisper textures but use more storage, and the preview may stutter. Higher texture resolution makes bigger files."
                 : "Higher texture resolution makes bigger files.")
        }
        Section {
            Toggle("Smooth surfaces", isOn: $smooth)
            Toggle("Remove floating bits", isOn: $floaters)
            Toggle("Remove surfaces no photo saw", isOn: $untextured)
        } header: {
            Text("Clean-up")
        }
    }
}

/// LiDAR "space" scan: rooms, buildings, furniture, cars, anything bigger than a shoebox.
struct SpaceScanView: View {
    @EnvironmentObject var library: ScanLibrary
    let done: (Bool) -> Void

    @StateObject private var capture = MeshCapture()
    @State private var stage = Stage.setup
    @State private var scan: ScanRecord?
    @State private var errorText: String?
    @AppStorage("space.ultra") private var ultra = false

    enum Stage { case setup, scanning, processing }

    var body: some View {
        ZStack {
            switch stage {
            case .setup:
                setup
            case .scanning, .processing:
                ARViewContainer(arView: capture.arView).ignoresSafeArea()
                if stage == .scanning {
                    DistanceReticle(distance: capture.centerDistance, good: 0.3...4.5)
                    scanningHUD
                }
                if stage == .processing {
                    ProcessingOverlay(title: "Building your 3D model", detail: "\(capture.stage)\nKeep the app open.",
                                      progress: capture.progress)
                }
            }
        }
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
        .alert("Scan problem", isPresented: Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })) {
            Button("OK") { done(true) }
        } message: {
            Text((errorText ?? "") + "\n\nThe raw scan is kept. You can re-process it from the Library.")
        }
    }

    private var setup: some View {
        NavigationStack {
            Form {
                Section {
                    Label("Walk slowly. The mesh appears as you go.", systemImage: "figure.walk")
                    Label("Photos for colour are taken automatically when the phone is steady and sharp.", systemImage: "camera.aperture")
                    Label("Look at every surface from 2–3 angles, 0.5–3 m away.", systemImage: "arrow.triangle.2.circlepath")
                    Label("Good, even light gives the best colours.", systemImage: "sun.max")
                }
                .font(.subheadline)
                SpaceSettingsForm()
                Section {
                    Button {
                        start()
                    } label: {
                        Label("Start scanning", systemImage: "record.circle").frame(maxWidth: .infinity).padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .listRowBackground(Color.clear)
                }
            }
            .navigationTitle("Space scan")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { done(false) } } }
        }
    }

    private var scanningHUD: some View {
        CaptureChrome {
            HStack(alignment: .top) {
                Button("Cancel") { cancel() }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text(capture.message).font(.subheadline.weight(.medium)).multilineTextAlignment(.trailing)
                    Text(formatDuration(capture.elapsed)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
        } bottom: {
            VStack(spacing: 10) {
                if capture.tooFast {
                    Label("Slow down for sharper colours", systemImage: "tortoise.fill").foregroundStyle(.orange)
                } else if capture.blurry {
                    Label("Hold steady: image is blurry", systemImage: "camera.metering.unknown").foregroundStyle(.orange)
                }
                HStack(spacing: 18) {
                    Label("\(capture.keyframeCount)", systemImage: "photo")
                    Label(capture.triangleCount.formatted(), systemImage: "triangle")
                    Spacer()
                    Toggle(isOn: $capture.showMesh) { Image(systemName: "square.grid.3x3") }
                        .toggleStyle(.button)
                        .accessibilityLabel("Show mesh")
                }
                .font(.subheadline.monospacedDigit())
                Button {
                    finish()
                } label: {
                    Text("Finish & build model").frame(maxWidth: .infinity).padding(.vertical, 4)
                }
                .buttonStyle(.borderedProminent)
                .disabled(capture.keyframeCount < 3)
            }
        }
    }

    private func start() {
        let s = library.create(kind: .space)
        scan = s
        capture.start(datasetFolder: library.folderURL(s).appendingPathComponent("dataset"), highRes: ultra)
        stage = .scanning
    }

    private func cancel() {
        capture.cancel()
        if let scan { library.delete(scan) }
        done(false)
    }

    private func finish() {
        guard let s = scan else { return }
        stage = .processing
        let cap = capture
        let options = SpaceSettingsForm.savedOptions()
        Task {
            let captured = await cap.finish()
            do {
                _ = try await ScanJobs.processSpace(scan: s, library: library, options: options, captured: captured) { stage, value in
                    cap.stage = stage
                    cap.progress = value
                }
                done(true)
            } catch {
                errorText = error.localizedDescription
            }
        }
    }
}
