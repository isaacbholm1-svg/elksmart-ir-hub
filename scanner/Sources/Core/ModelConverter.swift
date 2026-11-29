import CoreGraphics
import Foundation
import ModelIO
import simd

/// Reads any model ModelIO understands (USDZ from Object Capture / RoomPlan /
/// SceneKit, OBJ…) into a TexturedMesh so it can be exported to GLB, OBJ, STL, PLY.
enum ModelConverter {
    static func load(_ url: URL) throws -> TexturedMesh {
        let asset = MDLAsset(url: url)
        asset.loadTextures()
        let meshes = meshesIn(asset)
        guard !meshes.isEmpty else { throw ScanError("No geometry found in \(url.lastPathComponent).") }

        var out = TexturedMesh()
        var materialKeys: [String: Int] = [:]
        var allHaveUV = true

        for mesh in meshes {
            let world = MDLTransform.globalTransform(with: mesh, atTime: 0)
            let rot = world.rotation3x3
            let normalMatrix = simd_transpose(simd_inverse(rot))
            if mesh.vertexAttributeData(forAttributeNamed: MDLVertexAttributeNormal, as: .float3) == nil {
                mesh.addNormals(withAttributeNamed: MDLVertexAttributeNormal, creaseThreshold: 0.5)
            }
            guard let pos = mesh.vertexAttributeData(forAttributeNamed: MDLVertexAttributePosition, as: .float3) else { continue }
            let nrm = mesh.vertexAttributeData(forAttributeNamed: MDLVertexAttributeNormal, as: .float3)
            let tex = mesh.vertexAttributeData(forAttributeNamed: MDLVertexAttributeTextureCoordinate, as: .float2)
            if tex == nil { allHaveUV = false }

            let base = UInt32(out.positions.count)
            for i in 0..<mesh.vertexCount {
                let p = pos.dataStart.advanced(by: i * pos.stride).assumingMemoryBound(to: Float.self)
                out.positions.append((world * SIMD4(p[0], p[1], p[2], 1)).xyz)
                if let nrm {
                    let n = nrm.dataStart.advanced(by: i * nrm.stride).assumingMemoryBound(to: Float.self)
                    let v = normalMatrix * SIMD3(n[0], n[1], n[2])
                    let l = simd_length(v)
                    out.normals.append(l > 0 ? v / l : SIMD3(0, 1, 0))
                } else {
                    out.normals.append(SIMD3(0, 1, 0))
                }
                if let tex {
                    let t = tex.dataStart.advanced(by: i * tex.stride).assumingMemoryBound(to: Float.self)
                    out.uvs.append(SIMD2(t[0], modelIOReturnsTopLeftUV ? t[1] : 1 - t[1]))
                } else {
                    out.uvs.append(.zero)
                }
            }

            for case let sub as MDLSubmesh in mesh.submeshes ?? [] {
                guard sub.geometryType == .triangles else { continue }
                let buffer = sub.indexBuffer(asIndexType: .uInt32)
                let map = buffer.map()
                let ptr = map.bytes.assumingMemoryBound(to: UInt32.self)
                var indices = [UInt32](repeating: 0, count: sub.indexCount)
                for j in 0..<sub.indexCount { indices[j] = base + ptr[j] }

                let key = sub.material.map { "\(ObjectIdentifier($0).hashValue)" } ?? "none"
                let materialIndex: Int
                if let existing = materialKeys[key] {
                    materialIndex = existing
                } else {
                    out.materials.append(material(from: sub.material, index: out.materials.count))
                    materialIndex = out.materials.count - 1
                    materialKeys[key] = materialIndex
                }
                out.parts.append(TexturedMesh.Part(material: materialIndex, indices: indices))
            }
        }
        if !allHaveUV && !out.materials.contains(where: { $0.texture != nil }) {
            out.uvs = []
        }
        guard out.triangleCount > 0 else { throw ScanError("No triangles found in \(url.lastPathComponent).") }
        return out
    }

    private static func meshesIn(_ asset: MDLAsset) -> [MDLMesh] {
        var result: [MDLMesh] = []
        func walk(_ object: MDLObject) {
            if let mesh = object as? MDLMesh { result.append(mesh) }
            for child in object.children.objects { walk(child) }
        }
        for i in 0..<asset.count { walk(asset.object(at: i)) }
        return result
    }

    private static func material(from mat: MDLMaterial?, index: Int) -> TexturedMesh.Material {
        var out = TexturedMesh.Material(name: mat?.name.isEmpty == false ? mat!.name : "material_\(index)", texture: nil,
                                        color: SIMD4(0.8, 0.8, 0.8, 1))
        guard let mat, let prop = mat.property(with: .baseColor) else { return out }
        switch prop.type {
        case .texture:
            if let image = prop.textureSamplerValue?.texture?.imageFromTexture()?.takeUnretainedValue() {
                out.texture = encodeJPEG(image, quality: 0.9)
                out.color = SIMD4(1, 1, 1, 1)
            }
        case .URL:
            if let url = prop.urlValue, let image = loadCGImage(url) {
                out.texture = encodeJPEG(image, quality: 0.9)
                out.color = SIMD4(1, 1, 1, 1)
            }
        case .string:
            if let s = prop.stringValue, let image = loadCGImage(URL(fileURLWithPath: s)) {
                out.texture = encodeJPEG(image, quality: 0.9)
                out.color = SIMD4(1, 1, 1, 1)
            }
        case .float3:
            out.color = SIMD4(prop.float3Value, 1)
        case .float4:
            out.color = prop.float4Value
        case .color:
            if let c = prop.color, let comps = c.components, comps.count >= 3 {
                out.color = SIMD4(Float(comps[0]), Float(comps[1]), Float(comps[2]), comps.count > 3 ? Float(comps[3]) : 1)
            }
        case .float:
            out.color = SIMD4(repeating: prop.floatValue)
            out.color.w = 1
        default:
            break
        }
        return out
    }

    /// Whether ModelIO hands back texture coordinates with a top-left origin.
    /// Checked once at runtime with a tiny OBJ, whose `vt` use a bottom-left origin.
    static let modelIOReturnsTopLeftUV: Bool = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("uv-probe-\(UUID().uuidString).obj")
        let obj = "v 0 0 0\nv 1 0 0\nv 0 1 0\nvt 0 0.25\nvt 1 0.25\nvt 0 0.25\nvn 0 0 1\nf 1/1/1 2/2/1 3/3/1\n"
        defer { try? FileManager.default.removeItem(at: url) }
        guard (try? obj.write(to: url, atomically: true, encoding: .utf8)) != nil else { return false }
        let asset = MDLAsset(url: url)
        guard let mesh = meshesIn(asset).first,
              let tex = mesh.vertexAttributeData(forAttributeNamed: MDLVertexAttributeTextureCoordinate, as: .float2),
              mesh.vertexCount > 0 else { return false }
        let v = tex.dataStart.assumingMemoryBound(to: Float.self)[1]
        return abs(v - 0.75) < 0.01
    }()
}
