import ARKit
import RealityKit
import RoomPlan
import SwiftUI

struct SettingsView: View {
    @EnvironmentObject var library: ScanLibrary
    @AppStorage("units") private var units = "metric"
    @AppStorage("haptics") private var haptics = true
    @AppStorage("photos.highRes") private var photosHighRes = true
    @State private var confirmDeleteAll = false
    @State private var storage = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("General") {
                    Picker("Units", selection: $units) {
                        Text("Metric (m, cm)").tag("metric")
                        Text("Imperial (ft, in)").tag("imperial")
                    }
                    Toggle("Haptic feedback", isOn: $haptics)
                }
                Section("Scan defaults") {
                    NavigationLink {
                        Form { SpaceSettingsForm() }.navigationTitle("Space scans")
                    } label: {
                        Label("Space scan quality & clean-up", systemImage: "cube.transparent")
                    }
                    Toggle(isOn: $photosHighRes) {
                        Label("Photo dataset: high-res stills", systemImage: "camera.on.rectangle")
                    }
                    .disabled(!PhotoCapture.supportsHighRes)
                }
                Section("This device") {
                    capability("LiDAR scanner", ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh))
                    capability("Object Capture", ObjectCaptureSession.isSupported)
                    capability("On-device photogrammetry", PhotogrammetrySession.isSupported)
                    capability("RoomPlan", RoomCaptureSession.isSupported)
                    capability("12 MP stills while scanning", MeshCapture.supportsHighRes)
                }
                Section {
                    LabeledContent("Scans", value: "\(library.scans.count)")
                    LabeledContent("Storage used", value: storage.isEmpty ? "…" : storage)
                    Button("Delete all scans", role: .destructive) { confirmDeleteAll = true }
                        .disabled(library.scans.isEmpty)
                } header: {
                    Text("Storage")
                } footer: {
                    Text("Scans are kept in the Files app under On My iPhone → 3D Scanner → Scans, so you can also copy them to iCloud Drive or a computer from there.")
                }
                Section("Help") {
                    NavigationLink { HelpView() } label: { Label("Getting great scans", systemImage: "lightbulb") }
                    NavigationLink { FormatsView() } label: { Label("Which file format do I need?", systemImage: "doc.on.doc") }
                }
                Section {
                    LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0")
                } footer: {
                    Text("3D Scanner runs entirely on your device. Nothing is uploaded.")
                }
            }
            .navigationTitle("Settings")
            .task { await refreshStorage() }
            .confirmationDialog("Delete all \(library.scans.count) scans? This can't be undone.", isPresented: $confirmDeleteAll, titleVisibility: .visible) {
                Button("Delete everything", role: .destructive) {
                    library.scans.forEach(library.delete)
                    Task { await refreshStorage() }
                }
            }
        }
    }

    private func refreshStorage() async {
        let root = library.root
        let bytes = await Task.detached { folderBytes(root) }.value
        storage = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func capability(_ name: String, _ ok: Bool) -> some View {
        LabeledContent(name) {
            Image(systemName: ok ? "checkmark.circle.fill" : "xmark.circle")
                .foregroundStyle(ok ? .green : .secondary)
        }
    }
}

struct HelpView: View {
    var body: some View {
        List {
            Section("Light") {
                tip("sun.max", "Bright, even light. Overcast daylight or lots of lamps is ideal. Avoid harsh sun and deep shadows.")
                tip("lightbulb.slash", "Don't change the lighting during a scan.")
            }
            Section("Movement") {
                tip("tortoise", "Move slowly and smoothly. Fast moves blur photos; the app skips blurry ones.")
                tip("arrow.triangle.2.circlepath", "See every surface from two or three angles. Overlap a lot.")
                tip("ruler", "Stay 0.5–3 m away for LiDAR scans. Closer gives sharper colour.")
            }
            Section("Subjects") {
                tip("sparkles", "Shiny, mirrored, glass, black or see-through things scan badly. Matte spray or powder helps.")
                tip("square.on.circle", "For Object mode put the item on a plain, contrasting surface you can walk all the way around, then flip it for the bottom.")
                tip("person", "People: ask them to stay completely still and use Space mode with range set to Object.")
            }
            Section("Which mode?") {
                tip("cube", "Object: best quality for small and medium things (shoes, food, statues, products).")
                tip("cube.transparent", "Space: rooms, furniture, cars, buildings. Fast and measurable.")
                tip("house", "Room Plan: clean floor plans with measurements, not photo-real.")
                tip("camera.on.rectangle", "Photo dataset: for Gaussian splats or the highest-detail photogrammetry on a computer.")
            }
        }
        .navigationTitle("Getting great scans")
    }

    private func tip(_ icon: String, _ text: String) -> some View {
        Label { Text(text) } icon: { Image(systemName: icon).foregroundStyle(Color.accentColor) }
    }
}

struct FormatsView: View {
    var body: some View {
        List {
            row("USDZ", "iPhone, iPad, Mac, AR Quick Look, Reality Composer, Keynote. Opens with a tap in Files and Messages.")
            row("GLB / glTF", "The web and games standard: Blender, Sketchfab, three.js, Unity, Unreal, Windows 3D Viewer, Facebook/Instagram 3D posts.")
            row("OBJ + MTL", "Classic format every 3D program reads (Blender, Maya, 3ds Max, MeshLab, CAD). Textures are separate JPEGs in the zip.")
            row("STL", "3D printing (Cura, PrusaSlicer, Bambu Studio). In millimetres with Z up. No colour.")
            row("PLY mesh", "Mesh with colour per vertex. MeshLab, CloudCompare, Blender.")
            row("PLY point cloud", "Coloured LiDAR points. CloudCompare, MeshLab, Blender, splat training initialisation.")
            row("Floor plan PNG / PDF", "Print or share floor plans with wall lengths and areas.")
            row("Splat / NeRF dataset", "Photos + camera poses in both nerfstudio (transforms.json) and COLMAP (sparse/0) formats, plus LiDAR points. Train with Postshot, Brush, nerfstudio, gsplat or 3DGS.")
        }
        .navigationTitle("File formats")
    }

    private func row(_ name: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(name).font(.headline)
            Text(text).font(.subheadline).foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }
}
