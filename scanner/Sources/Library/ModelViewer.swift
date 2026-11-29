import SceneKit
import SwiftUI

enum ViewerMode: String, CaseIterable, Identifiable {
    case texture, shaded, clay, wireframe
    var id: String { rawValue }
    var title: String {
        switch self {
        case .texture: return "Photo texture"
        case .shaded: return "Texture + light"
        case .clay: return "Clay (shape only)"
        case .wireframe: return "Wireframe"
        }
    }
    var icon: String {
        switch self {
        case .texture: return "photo"
        case .shaded: return "sun.max"
        case .clay: return "circle.lefthalf.filled"
        case .wireframe: return "square.grid.3x3"
        }
    }
}

/// Owns the SceneKit view and everything the viewer can do with a model.
final class ViewerController: NSObject, ObservableObject {
    @Published var loaded = false
    @Published var failed = false
    @Published var mode = ViewerMode.texture { didSet { applyMode() } }
    @Published var autoRotate = false { didSet { applyRotation() } }
    @Published var measuring = false {
        didSet {
            if measuring { autoRotate = false }
            clearMeasure()
        }
    }
    @Published var measurement: Float?
    @Published var measureHint = "Tap two points on the model"

    let view = SCNView()
    private var pivot = SCNNode()
    private var markers = SCNNode()
    private var originals: [(SCNMaterial, Any?, SCNMaterial.LightingModel)] = []
    private var picks: [SIMD3<Float>] = []
    private var modelSize: Float = 1
    private var loadedURL: URL?
    private var lights: [SCNNode] = []

    override init() {
        super.init()
        view.allowsCameraControl = true
        view.autoenablesDefaultLighting = false
        view.antialiasingMode = .multisampling4X
        view.backgroundColor = UIColor(red: 0.11, green: 0.12, blue: 0.16, alpha: 1)
        view.defaultCameraController.interactionMode = .orbitTurntable
        view.defaultCameraController.inertiaEnabled = true
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped(_:)))
        view.addGestureRecognizer(tap)
    }

    func load(_ url: URL) {
        guard url != loadedURL else { return }
        loadedURL = url
        loaded = false
        failed = false
        DispatchQueue.global(qos: .userInitiated).async {
            let scene = SceneLoader.load(url)
            DispatchQueue.main.async {
                guard self.loadedURL == url else { return }
                if let scene { self.setup(scene) } else { self.failed = true }
            }
        }
    }

    private func setup(_ scene: SCNScene) {
        // Put the model under a pivot at its centre so it can spin in place.
        let content = scene.rootNode.childNodes
        pivot = SCNNode()
        for node in content {
            node.removeFromParentNode()
            pivot.addChildNode(node)
        }
        scene.rootNode.addChildNode(pivot)
        if let (lo, hi) = SceneLoader.bounds(scene) {
            let center = (lo + hi) / 2
            modelSize = max(simd_length(hi - lo), 0.01)
            pivot.simdPivot = simd_float4x4(translation: center)
            pivot.simdPosition = center
        }
        markers = SCNNode()
        pivot.addChildNode(markers)

        originals = []
        pivot.enumerateHierarchy { node, _ in
            node.geometry?.materials.forEach { m in self.originals.append((m, m.diffuse.contents, m.lightingModel)) }
        }

        // Soft studio lighting for the lit modes.
        let key = SCNNode()
        key.light = SCNLight()
        key.light?.type = .directional
        key.light?.intensity = 900
        key.simdEulerAngles = SIMD3(-0.9, 0.6, 0)
        let fill = SCNNode()
        fill.light = SCNLight()
        fill.light?.type = .ambient
        fill.light?.intensity = 450
        lights = [key, fill]
        lights.forEach { scene.rootNode.addChildNode($0) }

        let camera = SceneLoader.addFramingCamera(to: scene)
        view.scene = scene
        view.pointOfView = camera
        if let (lo, hi) = SceneLoader.bounds(scene) {
            let c = (lo + hi) / 2
            view.defaultCameraController.target = SCNVector3(c.x, c.y, c.z)
        }
        applyMode()
        applyRotation()
        loaded = true
    }

    private func applyMode() {
        view.debugOptions = mode == .wireframe ? [.renderAsWireframe] : []
        for (m, contents, lighting) in originals {
            switch mode {
            case .texture, .wireframe:
                m.diffuse.contents = contents
                m.lightingModel = lighting
            case .shaded:
                m.diffuse.contents = contents
                m.lightingModel = .lambert
            case .clay:
                m.diffuse.contents = UIColor(white: 0.82, alpha: 1)
                m.lightingModel = .blinn
            }
        }
    }

    private func applyRotation() {
        if autoRotate {
            pivot.runAction(.repeatForever(.rotateBy(x: 0, y: .pi * 2, z: 0, duration: 24)), forKey: "spin")
        } else {
            pivot.removeAction(forKey: "spin")
        }
    }

    // MARK: Measuring

    @objc private func tapped(_ g: UITapGestureRecognizer) {
        guard measuring else { return }
        let point = g.location(in: view)
        let hits = view.hitTest(point, options: [.searchMode: SCNHitTestSearchMode.closest.rawValue])
        guard let hit = hits.first(where: { !$0.node.isInside(markers) }) else { return }
        if picks.count >= 2 { clearMeasure() }
        let local = pivot.simdConvertPosition(hit.simdWorldCoordinates, from: nil)
        picks.append(local)
        addMarker(at: local)
        if picks.count == 2 {
            let d = simd_distance(picks[0], picks[1])
            measurement = d
            addLine(picks[0], picks[1])
            measureHint = "Tap again to start a new measurement"
        } else {
            measurement = nil
            measureHint = "Now tap the second point"
        }
    }

    private func clearMeasure() {
        picks = []
        measurement = nil
        markers.childNodes.forEach { $0.removeFromParentNode() }
        measureHint = "Tap two points on the model"
    }

    private func addMarker(at p: SIMD3<Float>) {
        let sphere = SCNSphere(radius: CGFloat(modelSize * 0.008))
        sphere.firstMaterial?.diffuse.contents = UIColor.systemYellow
        sphere.firstMaterial?.lightingModel = .constant
        sphere.firstMaterial?.readsFromDepthBuffer = false
        let node = SCNNode(geometry: sphere)
        node.simdPosition = p
        node.renderingOrder = 10
        markers.addChildNode(node)
    }

    private func addLine(_ a: SIMD3<Float>, _ b: SIMD3<Float>) {
        let length = simd_distance(a, b)
        let cylinder = SCNCylinder(radius: CGFloat(modelSize * 0.0025), height: CGFloat(length))
        cylinder.firstMaterial?.diffuse.contents = UIColor.systemYellow
        cylinder.firstMaterial?.lightingModel = .constant
        cylinder.firstMaterial?.readsFromDepthBuffer = false
        let node = SCNNode(geometry: cylinder)
        node.simdPosition = (a + b) / 2
        let dir = simd_normalize(b - a)
        node.simdOrientation = simd_quatf(from: SIMD3(0, 1, 0), to: dir)
        node.renderingOrder = 10
        markers.addChildNode(node)
    }

    func snapshot() -> UIImage { view.snapshot() }
}

extension SCNNode {
    func isInside(_ ancestor: SCNNode) -> Bool {
        var node: SCNNode? = self
        while let n = node {
            if n === ancestor { return true }
            node = n.parent
        }
        return false
    }
}

extension simd_float4x4 {
    init(translation t: SIMD3<Float>) {
        self = matrix_identity_float4x4
        columns.3 = SIMD4(t, 1)
    }
}

struct ModelViewer: UIViewRepresentable {
    @ObservedObject var controller: ViewerController
    func makeUIView(context: Context) -> SCNView { controller.view }
    func updateUIView(_ view: SCNView, context: Context) {}
}

/// Viewer with its controls (display mode, spin, measure, snapshot, full screen).
struct ModelViewerPanel: View {
    let url: URL
    var allowFullScreen = true
    @StateObject private var controller = ViewerController()
    @State private var fullScreen = false
    @State private var share: ShareItem?

    var body: some View {
        ZStack {
            ModelViewer(controller: controller)
            if !controller.loaded && !controller.failed {
                ProgressView("Loading model…").tint(.white).foregroundStyle(.white)
            }
            if controller.failed {
                Label("Couldn't show this model", systemImage: "exclamationmark.triangle").foregroundStyle(.white)
            }
            VStack {
                if controller.measuring {
                    Text(controller.measurement.map { Units.length($0) } ?? controller.measureHint)
                        .font(controller.measurement == nil ? .footnote : .title3.monospacedDigit().bold())
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.top, 10)
                }
                Spacer()
                HStack(spacing: 8) {
                    Menu {
                        Picker("Display", selection: $controller.mode) {
                            ForEach(ViewerMode.allCases) { Label($0.title, systemImage: $0.icon).tag($0) }
                        }
                    } label: {
                        Image(systemName: controller.mode.icon)
                    }
                    toolButton(controller.autoRotate ? "rotate.3d.fill" : "rotate.3d", active: controller.autoRotate) {
                        controller.autoRotate.toggle()
                    }
                    toolButton("ruler", active: controller.measuring) { controller.measuring.toggle() }
                    toolButton("camera", active: false) {
                        let image = controller.snapshot()
                        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Snapshot.png")
                        if let data = image.pngData(), (try? data.write(to: url)) != nil { share = ShareItem(url: url) }
                    }
                    Spacer()
                    if allowFullScreen {
                        toolButton("arrow.up.left.and.arrow.down.right", active: false) { fullScreen = true }
                    }
                }
                .font(.system(size: 16, weight: .semibold))
                .padding(10)
            }
        }
        .onAppear { controller.load(url) }
        .onChange(of: url) { _, newValue in controller.load(newValue) }
        .sheet(item: $share) { ShareSheet(items: [$0.url]) }
        .fullScreenCover(isPresented: $fullScreen) {
            ZStack(alignment: .topTrailing) {
                ModelViewerPanel(url: url, allowFullScreen: false).ignoresSafeArea()
                Button {
                    fullScreen = false
                } label: {
                    Image(systemName: "xmark").font(.headline).padding(12).background(.ultraThinMaterial, in: Circle())
                }
                .padding()
            }
            .background(Color.black)
        }
    }

    private func toolButton(_ icon: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .frame(width: 38, height: 38)
                .background(active ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.ultraThinMaterial), in: Circle())
                .foregroundStyle(active ? Color.white : Color.primary)
        }
    }
}

enum PointCloudLoader {
    /// Reads the binary PLY files this app writes (x y z float, red green blue uchar).
    static func scene(from url: URL, maxPoints: Int = 1_500_000) -> SCNScene? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              let headerEnd = data.range(of: Data("end_header\n".utf8)) else { return nil }
        let header = String(decoding: data[..<headerEnd.lowerBound], as: UTF8.self)
        guard header.contains("binary_little_endian"),
              let line = header.split(separator: "\n").first(where: { $0.hasPrefix("element vertex") }),
              let count = Int(line.split(separator: " ").last ?? "") else { return nil }
        let stride = 15
        let start = headerEnd.upperBound
        guard data.count >= start + count * stride, count > 0 else { return nil }
        let step = max(1, count / maxPoints)

        var positions: [SCNVector3] = []
        var colors: [Float] = []
        positions.reserveCapacity(count / step)
        colors.reserveCapacity(count / step * 3)
        data.withUnsafeBytes { raw in
            var i = 0
            while i < count {
                let o = start + i * stride
                let x = raw.loadUnaligned(fromByteOffset: o, as: Float.self)
                let y = raw.loadUnaligned(fromByteOffset: o + 4, as: Float.self)
                let z = raw.loadUnaligned(fromByteOffset: o + 8, as: Float.self)
                positions.append(SCNVector3(x, y, z))
                colors.append(Float(raw[o + 12]) / 255)
                colors.append(Float(raw[o + 13]) / 255)
                colors.append(Float(raw[o + 14]) / 255)
                i += step
            }
        }

        let vertexSource = SCNGeometrySource(vertices: positions)
        let colorData = colors.withUnsafeBufferPointer { Data(buffer: $0) }
        let colorSource = SCNGeometrySource(data: colorData, semantic: .color, vectorCount: positions.count,
                                            usesFloatComponents: true, componentsPerVector: 3,
                                            bytesPerComponent: MemoryLayout<Float>.size, dataOffset: 0,
                                            dataStride: MemoryLayout<Float>.size * 3)
        let indices = (0..<UInt32(positions.count)).map { $0 }
        let element = SCNGeometryElement(indices: indices, primitiveType: .point)
        element.pointSize = 3
        element.minimumPointScreenSpaceRadius = 1.5
        element.maximumPointScreenSpaceRadius = 5
        let geometry = SCNGeometry(sources: [vertexSource, colorSource], elements: [element])
        let material = SCNMaterial()
        material.lightingModel = .constant
        geometry.materials = [material]

        let scene = SCNScene()
        scene.rootNode.addChildNode(SCNNode(geometry: geometry))
        return scene
    }
}
