import Metal
import SceneKit
import SwiftUI

/// Long-running work shared by the capture screens and the library.
enum ScanJobs {
    /// Builds (or rebuilds) a Space scan from its raw LiDAR mesh and photos.
    @MainActor
    static func processSpace(scan: ScanRecord, library: ScanLibrary, options: MeshProcessingOptions,
                             captured: (MeshData, [Keyframe])? = nil,
                             progress: @escaping (String, Double) -> Void) async throws -> ScanRecord {
        var s = scan
        let folder = library.folderURL(s)
        s.status = "processing"
        s.options = options
        library.save(s)
        let task = BackgroundTask()
        task.begin()
        defer { task.end() }

        do {
            let result = try await Task.detached(priority: .userInitiated) { () -> ProcessedScan in
                let (mesh, keyframes) = try captured ?? RawScan.load(from: folder)
                if captured != nil {
                    DispatchQueue.main.async { progress("Saving raw scan data", 0) }
                    try? RawScan.save(mesh: mesh, keyframes: keyframes, to: folder)
                }
                removeItems(["model.usdz", "model.glb", "model_obj", "model_print.stl", "model_colors.ply",
                             "dataset/sparse", "dataset/points3D.ply", "dataset/transforms.json"], in: folder)
                return try MeshProcessor.run(mesh: mesh, keyframes: keyframes, folder: folder, options: options) { stage, value in
                    DispatchQueue.main.async { progress(stage, value) }
                }
            }.value
            s.status = "ready"
            s.message = nil
            s.model = result.model
            s.exports = result.exports
            s.info = result.info
            s.thumbnail = Thumbnailer.make(for: s, folder: folder)
            library.save(s)
            Haptics.success()
            return s
        } catch {
            s.status = "failed"
            s.message = error.localizedDescription
            library.save(s)
            throw error
        }
    }

    /// Adds GLB / OBJ / STL / PLY exports for a USDZ (Object Capture, RoomPlan).
    static func convertExports(usdz: URL, folder: URL) async -> [ExportItem] {
        await Task.detached(priority: .userInitiated) { () -> [ExportItem] in
            guard let mesh = try? ModelConverter.load(usdz) else { return [] }
            var items: [ExportItem] = []
            if (try? MeshExporter.writeGLB(mesh, to: folder.appendingPathComponent("model.glb"))) != nil {
                items.append(ExportItem(label: "GLB / glTF (Blender, Sketchfab, web, games)", path: "model.glb", icon: "cube.fill"))
            }
            let obj = folder.appendingPathComponent("model_obj", isDirectory: true)
            try? FileManager.default.removeItem(at: obj)
            if (try? MeshExporter.writeOBJ(mesh, folder: obj)) != nil {
                items.append(ExportItem(label: "OBJ + MTL + textures (zip)", path: "model_obj", icon: "doc.zipper"))
            }
            if (try? MeshExporter.writeSTL(mesh, to: folder.appendingPathComponent("model_print.stl"))) != nil {
                items.append(ExportItem(label: "STL for 3D printing (mm, Z up)", path: "model_print.stl", icon: "printer"))
            }
            if (try? MeshExporter.writePLY(mesh, to: folder.appendingPathComponent("model_colors.ply"))) != nil {
                items.append(ExportItem(label: "PLY mesh", path: "model_colors.ply", icon: "paintpalette"))
            }
            return items
        }.value
    }
}

/// Library thumbnails: a rendered 3/4 view of the model, the floor plan, or the first photo.
enum Thumbnailer {
    @MainActor
    static func make(for scan: ScanRecord, folder: URL) -> String? {
        var image: UIImage?
        if let plan = scan.floorPlan, let full = UIImage(contentsOfFile: folder.appendingPathComponent(plan).path) {
            image = full.preparingThumbnail(of: fit(full.size, 600))
        } else if let model = scan.model {
            image = render(folder.appendingPathComponent(model), size: CGSize(width: 600, height: 600))
        }
        if image == nil {
            for dir in ["dataset/images", "Images"] {
                let d = folder.appendingPathComponent(dir)
                if let first = (try? FileManager.default.contentsOfDirectory(at: d, includingPropertiesForKeys: nil))?
                    .filter({ ["jpg", "jpeg", "heic", "png"].contains($0.pathExtension.lowercased()) })
                    .sorted(by: { $0.lastPathComponent < $1.lastPathComponent }).first,
                   let cg = loadCGImage(first, maxSize: 600) {
                    image = UIImage(cgImage: cg, scale: 1, orientation: .right)
                    break
                }
            }
        }
        guard let image, let data = image.jpegData(compressionQuality: 0.8) else { return nil }
        try? data.write(to: folder.appendingPathComponent("thumbnail.jpg"))
        return "thumbnail.jpg"
    }

    private static func fit(_ size: CGSize, _ max: CGFloat) -> CGSize {
        let s = min(1, max / Swift.max(size.width, size.height))
        return CGSize(width: size.width * s, height: size.height * s)
    }

    static func render(_ url: URL, size: CGSize) -> UIImage? {
        guard let scene = SceneLoader.load(url), let device = MTLCreateSystemDefaultDevice() else { return nil }
        let renderer = SCNRenderer(device: device, options: nil)
        renderer.scene = scene
        renderer.autoenablesDefaultLighting = true
        scene.background.contents = UIColor(red: 0.11, green: 0.12, blue: 0.16, alpha: 1)
        renderer.pointOfView = SceneLoader.addFramingCamera(to: scene)
        return renderer.snapshot(atTime: 0, with: size, antialiasingMode: .multisampling4X)
    }
}

/// Loads models for display (USDZ / OBJ through SceneKit, our PLY point clouds directly).
enum SceneLoader {
    static func load(_ url: URL) -> SCNScene? {
        if url.pathExtension.lowercased() == "ply" {
            return PointCloudLoader.scene(from: url)
        }
        guard let scene = try? SCNScene(url: url, options: [.checkConsistency: false]) else { return nil }
        scene.rootNode.enumerateHierarchy { node, _ in
            node.geometry?.materials.forEach { m in
                m.isDoubleSided = true
                // Scans already contain real lighting in their photos.
                if m.diffuse.contents != nil { m.lightingModel = .constant }
            }
        }
        return scene
    }

    /// Bounding box of everything with geometry, in world space.
    static func bounds(_ scene: SCNScene) -> (SIMD3<Float>, SIMD3<Float>)? {
        var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude), hi = -lo
        var found = false
        scene.rootNode.enumerateHierarchy { node, _ in
            guard node.geometry != nil, node.camera == nil else { return }
            let (a, b) = node.boundingBox
            for corner in [SIMD3(a.x, a.y, a.z), SIMD3(b.x, b.y, b.z), SIMD3(a.x, b.y, a.z), SIMD3(b.x, a.y, b.z)] {
                let w = node.simdConvertPosition(SIMD3<Float>(Float(corner.x), Float(corner.y), Float(corner.z)), to: nil)
                lo = simd_min(lo, w)
                hi = simd_max(hi, w)
                found = true
            }
        }
        return found ? (lo, hi) : nil
    }

    /// Adds a camera looking at the model from a raised 3/4 angle.
    @discardableResult
    static func addFramingCamera(to scene: SCNScene, fieldOfView: CGFloat = 45) -> SCNNode {
        let node = SCNNode()
        node.name = "framing-camera"
        let camera = SCNCamera()
        camera.fieldOfView = fieldOfView
        node.camera = camera
        if let (lo, hi) = bounds(scene) {
            let center = (lo + hi) / 2
            let radius = max(simd_length(hi - lo) / 2, 0.05)
            let distance = radius / sin(Float(fieldOfView) * .pi / 360) * 1.05
            let dir = simd_normalize(SIMD3<Float>(0.75, 0.65, 1))
            node.simdPosition = center + dir * distance
            node.simdLook(at: center)
            camera.zNear = Double(distance) * 0.01
            camera.zFar = Double(distance) * 10
        }
        scene.rootNode.addChildNode(node)
        return node
    }
}
