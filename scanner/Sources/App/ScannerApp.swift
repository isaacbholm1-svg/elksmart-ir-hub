import ARKit
import RealityKit
import RoomPlan
import SwiftUI

@main
struct ScannerApp: App {
    @StateObject private var library = ScanLibrary()

    var body: some SwiftUI.Scene {
        WindowGroup {
            RootView()
                .environmentObject(library)
                .tint(Color(red: 0.25, green: 0.55, blue: 1.0))
        }
    }
}

struct RootView: View {
    @State private var tab = 0

    var body: some View {
        TabView(selection: $tab) {
            CaptureHomeView(onSaved: { tab = 1 })
                .tabItem { Label("Scan", systemImage: "viewfinder") }
                .tag(0)
            LibraryView()
                .tabItem { Label("Library", systemImage: "square.stack.3d.up") }
                .tag(1)
            SettingsView()
                .tabItem { Label("Settings", systemImage: "gearshape") }
                .tag(2)
        }
    }
}

extension ScanKind {
    @MainActor
    var isAvailable: Bool {
        switch self {
        case .object: return ObjectCaptureSession.isSupported
        case .space: return ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh)
        case .room: return RoomCaptureSession.isSupported
        case .photos: return ARWorldTrackingConfiguration.isSupported
        }
    }

    var gradient: [Color] {
        switch self {
        case .object: return [Color(red: 1.0, green: 0.55, blue: 0.25), Color(red: 0.95, green: 0.3, blue: 0.45)]
        case .space: return [Color(red: 0.25, green: 0.55, blue: 1.0), Color(red: 0.45, green: 0.3, blue: 0.95)]
        case .room: return [Color(red: 0.2, green: 0.75, blue: 0.55), Color(red: 0.1, green: 0.55, blue: 0.75)]
        case .photos: return [Color(red: 0.75, green: 0.35, blue: 0.95), Color(red: 0.95, green: 0.35, blue: 0.7)]
        }
    }

    var badge: String {
        switch self {
        case .object: return "Best detail"
        case .space: return "Fast · textured"
        case .room: return "Floor plans"
        case .photos: return "Splats · NeRF"
        }
    }
}

struct CaptureHomeView: View {
    @EnvironmentObject var library: ScanLibrary
    var onSaved: () -> Void
    @State private var active: ScanKind?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header
                    ForEach(ScanKind.allCases) { kind in
                        ModeCard(kind: kind) { active = kind }
                    }
                    if !library.scans.isEmpty { recent }
                    tips
                }
                .padding()
            }
            .navigationTitle("3D Scanner")
            .navigationBarTitleDisplayMode(.inline)
        }
        .fullScreenCover(item: $active) { kind in
            let finish: (Bool) -> Void = { saved in
                active = nil
                if saved { onSaved() }
            }
            switch kind {
            case .object: ObjectScanView(done: finish)
            case .space: SpaceScanView(done: finish)
            case .room: RoomScanView(done: finish)
            case .photos: PhotoScanView(done: finish)
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("What do you want to scan?").font(.title2.bold())
            Text("Everything is processed on your iPhone. Export to USDZ, GLB, OBJ, STL, PLY, floor plans or splat datasets.")
                .font(.subheadline).foregroundStyle(.secondary)
        }
        .padding(.top, 4)
    }

    private var recent: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Recent").font(.headline)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(library.scans.prefix(8)) { scan in
                        Button { onSaved() } label: {
                            ScanCard(scan: scan, folder: library.folderURL(scan)).frame(width: 150)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private var tips: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Tips for great scans", systemImage: "lightbulb").font(.headline)
            Text("• Bright, even light. Avoid harsh shadows and direct sun.")
            Text("• Move slowly. Overlap each view with the last one.")
            Text("• Shiny, glass, black or see-through things scan badly.")
            Text("• Objects: use a plain surface you can walk all the way around.")
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 18))
    }
}

struct ModeCard: View {
    let kind: ScanKind
    let action: () -> Void

    var body: some View {
        let available = kind.isAvailable
        Button(action: action) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: kind.icon)
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 54, height: 54)
                    .background(LinearGradient(colors: kind.gradient, startPoint: .topLeading, endPoint: .bottomTrailing),
                                in: RoundedRectangle(cornerRadius: 14))
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(kind.title).font(.headline)
                        Text(kind.badge)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(kind.gradient[0].opacity(0.18), in: Capsule())
                            .foregroundStyle(kind.gradient[0])
                    }
                    Text(kind.summary).font(.subheadline).foregroundStyle(.secondary)
                    Text(available ? kind.requirement : "Not supported on this device. \(kind.requirement)")
                        .font(.caption)
                        .foregroundStyle(available ? Color.secondary : Color.orange)
                }
                .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").foregroundStyle(.tertiary).padding(.top, 4)
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 18))
        }
        .buttonStyle(.plain)
        .disabled(!available)
        .opacity(available ? 1 : 0.55)
    }
}

/// Shared top bar + bottom panel styling for the capture screens.
struct CaptureChrome<Top: View, Bottom: View>: View {
    @ViewBuilder var top: Top
    @ViewBuilder var bottom: Bottom

    var body: some View {
        VStack {
            top
                .padding(12)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
            Spacer()
            bottom
                .padding(14)
                .frame(maxWidth: .infinity)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20))
        }
        .padding()
    }
}

struct ProcessingOverlay: View {
    let title: String
    let detail: String
    let progress: Double?

    var body: some View {
        ZStack {
            Color.black.opacity(0.6).ignoresSafeArea()
            VStack(spacing: 14) {
                Text(title).font(.headline)
                if let progress {
                    ProgressView(value: min(max(progress, 0), 1))
                    Text("\(Int(progress * 100))%").monospacedDigit()
                } else {
                    ProgressView()
                }
                Text(detail).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            .padding(24)
            .frame(maxWidth: 340)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22))
        }
    }
}
