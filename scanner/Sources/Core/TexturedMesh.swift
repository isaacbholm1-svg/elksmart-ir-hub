import Foundation
import ImageIO
import ModelIO
import SceneKit
import simd

/// A triangle mesh with per-vertex attributes and textured materials.
/// Texture coordinates use a top-left origin (like images and glTF).
struct TexturedMesh {
    struct Material {
        var name: String
        /// JPEG data of the base colour texture, if any.
        var texture: Data?
        var color: SIMD4<Float> = SIMD4(1, 1, 1, 1)
    }

    struct Part {
        var material: Int
        var indices: [UInt32]
    }

    var positions: [SIMD3<Float>] = []
    var normals: [SIMD3<Float>] = []
    var uvs: [SIMD2<Float>] = []
    var colors: [SIMD3<Float>] = []
    var materials: [Material] = []
    var parts: [Part] = []

    var triangleCount: Int { parts.reduce(0) { $0 + $1.indices.count / 3 } }

    var bounds: (min: SIMD3<Float>, max: SIMD3<Float>) {
        var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude), hi = -lo
        for p in positions {
            lo = simd_min(lo, p)
            hi = simd_max(hi, p)
        }
        if positions.isEmpty { return (.zero, .zero) }
        return (lo, hi)
    }

    var surfaceArea: Float {
        var area: Float = 0
        for part in parts {
            var i = 0
            while i + 2 < part.indices.count {
                let a = positions[Int(part.indices[i])], b = positions[Int(part.indices[i + 1])], c = positions[Int(part.indices[i + 2])]
                area += simd_length(simd_cross(b - a, c - a)) / 2
                i += 3
            }
        }
        return area
    }

    /// Fills in smooth vertex normals from the triangles (area weighted).
    mutating func computeNormals() {
        var n = [SIMD3<Float>](repeating: .zero, count: positions.count)
        for part in parts {
            var i = 0
            while i + 2 < part.indices.count {
                let ia = Int(part.indices[i]), ib = Int(part.indices[i + 1]), ic = Int(part.indices[i + 2])
                let f = simd_cross(positions[ib] - positions[ia], positions[ic] - positions[ia])
                n[ia] += f; n[ib] += f; n[ic] += f
                i += 3
            }
        }
        normals = n.map { v in
            let l = simd_length(v)
            return l > 1e-12 ? v / l : SIMD3(0, 1, 0)
        }
    }
}

enum MeshExporter {
    /// Writes every format and returns the export entries (paths relative to `folder`).
    static func exportAll(_ mesh: TexturedMesh, folder: URL, includeUSDZ: Bool, progress: (String) -> Void = { _ in }) throws -> (usdz: Bool, items: [ExportItem]) {
        var items: [ExportItem] = []
        progress("Writing OBJ")
        let objFolder = folder.appendingPathComponent("model_obj", isDirectory: true)
        try? FileManager.default.removeItem(at: objFolder)
        try writeOBJ(mesh, folder: objFolder)

        var usdzOK = false
        if includeUSDZ {
            progress("Packing USDZ")
            usdzOK = Self.writeUSDZ(mesh, objURL: objFolder.appendingPathComponent("model.obj"), to: folder.appendingPathComponent("model.usdz")) != nil
            if usdzOK {
                items.append(ExportItem(label: "USDZ (iPhone, Mac, AR Quick Look)", path: "model.usdz", icon: "arkit"))
            }
        }
        progress("Writing GLB")
        try writeGLB(mesh, to: folder.appendingPathComponent("model.glb"))
        items.append(ExportItem(label: "GLB / glTF (Blender, Sketchfab, web, games)", path: "model.glb", icon: "cube.fill"))
        items.append(ExportItem(label: "OBJ + MTL + textures (zip)", path: "model_obj", icon: "doc.zipper"))
        progress("Writing STL & PLY")
        try writeSTL(mesh, to: folder.appendingPathComponent("model_print.stl"))
        items.append(ExportItem(label: "STL for 3D printing (mm, Z up)", path: "model_print.stl", icon: "printer"))
        try writePLY(mesh, to: folder.appendingPathComponent("model_colors.ply"))
        items.append(ExportItem(label: "PLY mesh with vertex colours", path: "model_colors.ply", icon: "paintpalette"))
        return (usdzOK, items)
    }

    // MARK: OBJ

    static func writeOBJ(_ m: TexturedMesh, folder: URL, name: String = "model") throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var mtl = "# 3D Scanner materials\n"
        for (i, mat) in m.materials.enumerated() {
            mtl += "newmtl \(objName(mat, i))\nKa 1 1 1\nKd \(mat.color.x) \(mat.color.y) \(mat.color.z)\nKs 0 0 0\nNs 0\nillum 1\n"
            if let tex = mat.texture {
                let file = "\(objName(mat, i)).jpg"
                try tex.write(to: folder.appendingPathComponent(file))
                mtl += "map_Kd \(file)\n"
            }
            mtl += "\n"
        }
        try mtl.write(to: folder.appendingPathComponent("\(name).mtl"), atomically: true, encoding: .utf8)

        let out = try TextWriter(url: folder.appendingPathComponent("\(name).obj"))
        out.write("# 3D Scanner. Units: metres, Y up.\nmtllib \(name).mtl\n")
        let hasUV = m.uvs.count == m.positions.count
        let hasN = m.normals.count == m.positions.count
        for p in m.positions { out.write("v \(p.x) \(p.y) \(p.z)\n") }
        if hasUV { for t in m.uvs { out.write("vt \(t.x) \(1 - t.y)\n") } }
        if hasN { for n in m.normals { out.write("vn \(n.x) \(n.y) \(n.z)\n") } }
        for part in m.parts {
            out.write("usemtl \(objName(m.materials[part.material], part.material))\n")
            var i = 0
            while i + 2 < part.indices.count {
                let a = part.indices[i] + 1, b = part.indices[i + 1] + 1, c = part.indices[i + 2] + 1
                if hasUV && hasN {
                    out.write("f \(a)/\(a)/\(a) \(b)/\(b)/\(b) \(c)/\(c)/\(c)\n")
                } else if hasN {
                    out.write("f \(a)//\(a) \(b)//\(b) \(c)//\(c)\n")
                } else if hasUV {
                    out.write("f \(a)/\(a) \(b)/\(b) \(c)/\(c)\n")
                } else {
                    out.write("f \(a) \(b) \(c)\n")
                }
                i += 3
            }
        }
        out.close()
    }

    private static func objName(_ m: TexturedMesh.Material, _ i: Int) -> String {
        let clean = m.name.filter { $0.isLetter || $0.isNumber || $0 == "_" }
        return clean.isEmpty ? "material_\(i)" : clean
    }

    // MARK: USDZ

    enum USDZMethod: String, CaseIterable {
        /// SceneKit scene built directly from the mesh, textures as CGImages.
        case sceneKitMesh
        /// Same, with V flipped (in case SceneKit's texture origin is bottom-left).
        case sceneKitMeshFlipped
        /// ModelIO reading the OBJ, then exporting USDZ.
        case modelIO
        /// SceneKit reading the OBJ, then exporting USDZ.
        case sceneKitOBJ
    }

    /// The method proven on CI to keep textures and colours correct (see scanner/Tests).
    /// CI result: sceneKitMesh keeps textures with correct colours (SceneKit UVs are top-left);
    /// the flipped variant is wrong, modelIO cannot export USDZ, sceneKitOBJ drops textures.
    static var preferredUSDZ: [USDZMethod] = [.sceneKitMesh, .sceneKitOBJ]

    /// Writes a textured USDZ, trying methods in order until one keeps its textures.
    @discardableResult
    static func writeUSDZ(_ m: TexturedMesh, objURL: URL, to url: URL, methods: [USDZMethod] = preferredUSDZ) -> USDZMethod? {
        let wantsTexture = m.materials.contains { $0.texture != nil }
        for method in methods {
            try? FileManager.default.removeItem(at: url)
            guard writeUSDZ(m, objURL: objURL, to: url, method: method) else { continue }
            if !wantsTexture || usdzHasTextures(url) { return method }
        }
        return nil
    }

    static func writeUSDZ(_ m: TexturedMesh, objURL: URL, to url: URL, method: USDZMethod) -> Bool {
        switch method {
        case .sceneKitMesh, .sceneKitMeshFlipped:
            let scene = SCNScene()
            scene.rootNode.addChildNode(SCNNode(geometry: sceneKitGeometry(m, flipV: method == .sceneKitMeshFlipped)))
            return scene.write(to: url, options: nil, delegate: nil, progressHandler: nil) && FileManager.default.fileExists(atPath: url.path)
        case .modelIO:
            guard MDLAsset.canExportFileExtension("usdz") else { return false }
            let asset = MDLAsset(url: objURL)
            asset.loadTextures()
            return (try? asset.export(to: url)) != nil && FileManager.default.fileExists(atPath: url.path)
        case .sceneKitOBJ:
            guard let scene = try? SCNScene(url: objURL, options: nil) else { return false }
            scene.rootNode.enumerateHierarchy { node, _ in
                node.geometry?.materials.forEach { $0.isDoubleSided = true }
            }
            return scene.write(to: url, options: nil, delegate: nil, progressHandler: nil) && FileManager.default.fileExists(atPath: url.path)
        }
    }

    /// True if the USDZ (a zip) contains image files.
    static func usdzHasTextures(_ url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return false }
        for ext in [".png", ".jpg", ".jpeg", ".exr"] {
            if data.range(of: Data(ext.utf8)) != nil { return true }
        }
        return false
    }

    static func sceneKitGeometry(_ m: TexturedMesh, flipV: Bool) -> SCNGeometry {
        var sources = [SCNGeometrySource(vertices: m.positions.map { SCNVector3($0.x, $0.y, $0.z) })]
        if m.normals.count == m.positions.count {
            sources.append(SCNGeometrySource(normals: m.normals.map { SCNVector3($0.x, $0.y, $0.z) }))
        }
        if m.uvs.count == m.positions.count {
            sources.append(SCNGeometrySource(textureCoordinates: m.uvs.map { CGPoint(x: CGFloat($0.x), y: CGFloat(flipV ? 1 - $0.y : $0.y)) }))
        }
        var elements: [SCNGeometryElement] = []
        var materials: [SCNMaterial] = []
        for part in m.parts where !part.indices.isEmpty {
            elements.append(SCNGeometryElement(indices: part.indices, primitiveType: .triangles))
            let mat = m.materials[part.material]
            let material = SCNMaterial()
            material.name = mat.name
            material.isDoubleSided = true
            material.lightingModel = .physicallyBased
            material.roughness.contents = 1.0
            material.metalness.contents = 0.0
            if let data = mat.texture, let src = CGImageSourceCreateWithData(data as CFData, nil),
               let image = CGImageSourceCreateImageAtIndex(src, 0, nil) {
                material.diffuse.contents = image
            } else {
                material.diffuse.contents = CGColor(red: CGFloat(mat.color.x), green: CGFloat(mat.color.y), blue: CGFloat(mat.color.z), alpha: 1)
            }
            materials.append(material)
        }
        let geometry = SCNGeometry(sources: sources, elements: elements)
        geometry.materials = materials
        return geometry
    }

    // MARK: GLB (binary glTF 2.0)

    static func writeGLB(_ m: TexturedMesh, to url: URL) throws {
        guard !m.positions.isEmpty, m.triangleCount > 0 else { throw ScanError("The model is empty.") }
        var bin = BinaryBuffer()
        var bufferViews: [[String: Any]] = []
        var accessors: [[String: Any]] = []

        func addView(_ data: Data, target: Int?) -> Int {
            bin.align(to: 4)
            var v: [String: Any] = ["buffer": 0, "byteOffset": bin.data.count, "byteLength": data.count]
            if let target { v["target"] = target }
            bin.data.append(data)
            bufferViews.append(v)
            return bufferViews.count - 1
        }
        func floats(_ a: [SIMD3<Float>]) -> Data {
            var b = BinaryBuffer()
            b.data.reserveCapacity(a.count * 12)
            for v in a { b.append(v.x); b.append(v.y); b.append(v.z) }
            return b.data
        }

        let (lo, hi) = m.bounds
        let posView = addView(floats(m.positions), target: 34962)
        accessors.append(["bufferView": posView, "componentType": 5126, "count": m.positions.count, "type": "VEC3",
                          "min": [Double(lo.x), Double(lo.y), Double(lo.z)], "max": [Double(hi.x), Double(hi.y), Double(hi.z)]])
        var attributes: [String: Int] = ["POSITION": 0]

        if m.normals.count == m.positions.count {
            let unit = m.normals.map { n -> SIMD3<Float> in
                let l = simd_length(n)
                return l > 1e-6 && l.isFinite ? n / l : SIMD3(0, 1, 0)
            }
            let v = addView(floats(unit), target: 34962)
            accessors.append(["bufferView": v, "componentType": 5126, "count": unit.count, "type": "VEC3"])
            attributes["NORMAL"] = accessors.count - 1
        }
        if m.uvs.count == m.positions.count {
            var b = BinaryBuffer()
            for t in m.uvs { b.append(t.x); b.append(t.y) }
            let v = addView(b.data, target: 34962)
            accessors.append(["bufferView": v, "componentType": 5126, "count": m.uvs.count, "type": "VEC2"])
            attributes["TEXCOORD_0"] = accessors.count - 1
        }
        if m.colors.count == m.positions.count {
            let c = m.colors.map { $0.clamped(lowerBound: .zero, upperBound: SIMD3(repeating: 1)) }
            let v = addView(floats(c), target: 34962)
            accessors.append(["bufferView": v, "componentType": 5126, "count": c.count, "type": "VEC3"])
            attributes["COLOR_0"] = accessors.count - 1
        }

        var images: [[String: Any]] = []
        var textures: [[String: Any]] = []
        var materials: [[String: Any]] = []
        for mat in m.materials {
            var pbr: [String: Any] = [
                "baseColorFactor": [Double(mat.color.x), Double(mat.color.y), Double(mat.color.z), Double(mat.color.w)],
                "metallicFactor": 0.0,
                "roughnessFactor": 1.0,
            ]
            if let tex = mat.texture, attributes["TEXCOORD_0"] != nil {
                let v = addView(tex, target: nil)
                images.append(["bufferView": v, "mimeType": "image/jpeg"])
                textures.append(["source": images.count - 1, "sampler": 0])
                pbr["baseColorTexture"] = ["index": textures.count - 1]
                pbr["baseColorFactor"] = [1.0, 1.0, 1.0, 1.0]
            }
            materials.append([
                "name": mat.name,
                "pbrMetallicRoughness": pbr,
                "doubleSided": true,
                "extensions": ["KHR_materials_unlit": [String: Any]()],
            ])
        }

        var primitives: [[String: Any]] = []
        for part in m.parts where !part.indices.isEmpty {
            var b = BinaryBuffer()
            b.data.reserveCapacity(part.indices.count * 4)
            var maxIndex: UInt32 = 0, minIndex: UInt32 = .max
            for i in part.indices {
                b.append(i)
                maxIndex = max(maxIndex, i)
                minIndex = min(minIndex, i)
            }
            let v = addView(b.data, target: 34963)
            accessors.append(["bufferView": v, "componentType": 5125, "count": part.indices.count, "type": "SCALAR",
                              "min": [Int(minIndex)], "max": [Int(maxIndex)]])
            primitives.append(["attributes": attributes, "indices": accessors.count - 1, "material": part.material, "mode": 4])
        }
        bin.align(to: 4)

        var json: [String: Any] = [
            "asset": ["version": "2.0", "generator": "3D Scanner"],
            "scene": 0,
            "scenes": [["nodes": [0]]],
            "nodes": [["mesh": 0, "name": "Scan"]],
            "meshes": [["name": "Scan", "primitives": primitives]],
            "accessors": accessors,
            "bufferViews": bufferViews,
            "buffers": [["byteLength": bin.data.count]],
            "materials": materials,
            "extensionsUsed": ["KHR_materials_unlit"],
        ]
        if !images.isEmpty {
            json["images"] = images
            json["textures"] = textures
            json["samplers"] = [["magFilter": 9729, "minFilter": 9987, "wrapS": 33071, "wrapT": 33071]]
        }
        var jsonData = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
        while jsonData.count % 4 != 0 { jsonData.append(0x20) }

        var out = BinaryBuffer()
        out.append(UInt32(0x4654_6C67)) // "glTF"
        out.append(UInt32(2))
        out.append(UInt32(12 + 8 + jsonData.count + 8 + bin.data.count))
        out.append(UInt32(jsonData.count))
        out.append(UInt32(0x4E4F_534A)) // "JSON"
        out.data.append(jsonData)
        out.append(UInt32(bin.data.count))
        out.append(UInt32(0x004E_4942)) // "BIN\0"
        out.data.append(bin.data)
        try out.data.write(to: url)
    }

    // MARK: STL (binary, millimetres, Z up — what slicers expect)

    static func writeSTL(_ m: TexturedMesh, to url: URL) throws {
        var out = BinaryBuffer()
        let header = "3D Scanner STL, millimetres, Z up".utf8
        out.data.append(contentsOf: header)
        out.data.append(contentsOf: [UInt8](repeating: 0x20, count: 80 - header.count))
        out.append(UInt32(m.triangleCount))
        out.data.reserveCapacity(84 + m.triangleCount * 50)
        func zUp(_ p: SIMD3<Float>) -> SIMD3<Float> { SIMD3(p.x, -p.z, p.y) * 1000 }
        for part in m.parts {
            var i = 0
            while i + 2 < part.indices.count {
                let a = zUp(m.positions[Int(part.indices[i])])
                let b = zUp(m.positions[Int(part.indices[i + 1])])
                let c = zUp(m.positions[Int(part.indices[i + 2])])
                var n = simd_cross(b - a, c - a)
                let l = simd_length(n)
                n = l > 0 ? n / l : .zero
                for v in [n, a, b, c] { out.append(v.x); out.append(v.y); out.append(v.z) }
                out.append(UInt16(0))
                i += 3
            }
        }
        try out.data.write(to: url)
    }

    // MARK: PLY mesh with vertex colours

    static func writePLY(_ m: TexturedMesh, to url: URL) throws {
        let colors = m.colors.count == m.positions.count
            ? m.colors
            : [SIMD3<Float>](repeating: SIMD3(repeating: 0.8), count: m.positions.count)
        let normals = m.normals.count == m.positions.count
            ? m.normals
            : [SIMD3<Float>](repeating: SIMD3(0, 1, 0), count: m.positions.count)
        var out = BinaryBuffer()
        let header = """
        ply
        format binary_little_endian 1.0
        comment Created by 3D Scanner (metres, Y up)
        element vertex \(m.positions.count)
        property float x
        property float y
        property float z
        property float nx
        property float ny
        property float nz
        property uchar red
        property uchar green
        property uchar blue
        element face \(m.triangleCount)
        property list uchar int vertex_indices
        end_header

        """
        out.data.append(Data(header.utf8))
        out.data.reserveCapacity(header.utf8.count + m.positions.count * 27 + m.triangleCount * 13)
        for i in 0..<m.positions.count {
            let p = m.positions[i], n = normals[i]
            let c = (colors[i] * 255).rounded(.toNearestOrAwayFromZero).clamped(lowerBound: .zero, upperBound: SIMD3(repeating: 255))
            out.append(p.x); out.append(p.y); out.append(p.z)
            out.append(n.x); out.append(n.y); out.append(n.z)
            out.append(UInt8(c.x)); out.append(UInt8(c.y)); out.append(UInt8(c.z))
        }
        for part in m.parts {
            var i = 0
            while i + 2 < part.indices.count {
                out.append(UInt8(3))
                out.append(Int32(part.indices[i]))
                out.append(Int32(part.indices[i + 1]))
                out.append(Int32(part.indices[i + 2]))
                i += 3
            }
        }
        try out.data.write(to: url)
    }
}
