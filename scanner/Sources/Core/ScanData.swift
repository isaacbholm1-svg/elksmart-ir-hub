import Foundation
import simd

/// Mesh copied out of ARKit's mesh anchors, in world space (metres, y up).
struct MeshData {
    var positions: [SIMD3<Float>] = []
    var normals: [SIMD3<Float>] = []
    var indices: [UInt32] = []
    var faceClasses: [UInt8] = []

    var triangleCount: Int { indices.count / 3 }
}

/// LiDAR depth (metres) and confidence (0 low, 1 medium, 2 high).
struct DepthSnapshot {
    var depth: [Float]
    var confidence: [UInt8]
    var width: Int
    var height: Int
}

/// A photo kept for texturing, with its camera pose and the LiDAR depth seen at that moment.
struct Keyframe {
    /// Path relative to the dataset folder, e.g. "images/kf_0001.jpg".
    var file: String
    var transform: simd_float4x4
    var intrinsics: simd_float3x3
    var width: Int
    var height: Int
    var depth: DepthSnapshot
    var depthTransform: simd_float4x4
    /// Intrinsics scaled to the depth map's resolution.
    var depthIntrinsics: simd_float3x3
    var sharpness: Float = 1

    var imageCamera: PinholeCamera { PinholeCamera(transform: transform, intrinsics: intrinsics, width: width, height: height) }
    var depthCamera: PinholeCamera { PinholeCamera(transform: depthTransform, intrinsics: depthIntrinsics, width: depth.width, height: depth.height) }
}

/// Saves everything needed to re-process a Space scan later with other settings.
enum RawScan {
    private struct Meta: Codable {
        var file: String
        var transform: [Float]
        var intrinsics: [Float]
        var width: Int
        var height: Int
        var depthWidth: Int
        var depthHeight: Int
        var depthTransform: [Float]
        var depthIntrinsics: [Float]
        var sharpness: Float
    }

    static func exists(in folder: URL) -> Bool {
        FileManager.default.fileExists(atPath: folder.appendingPathComponent("raw/mesh.bin").path)
    }

    static func save(mesh: MeshData, keyframes: [Keyframe], to folder: URL) throws {
        let raw = folder.appendingPathComponent("raw", isDirectory: true)
        try FileManager.default.createDirectory(at: raw, withIntermediateDirectories: true)

        var m = BinaryBuffer()
        m.append(UInt32(mesh.positions.count))
        m.append(UInt32(mesh.triangleCount))
        for p in mesh.positions { m.append(p.x); m.append(p.y); m.append(p.z) }
        for n in mesh.normals { m.append(n.x); m.append(n.y); m.append(n.z) }
        for i in mesh.indices { m.append(i) }
        m.data.append(contentsOf: mesh.faceClasses)
        try m.data.write(to: raw.appendingPathComponent("mesh.bin"))

        var d = BinaryBuffer()
        var metas: [Meta] = []
        for k in keyframes {
            metas.append(Meta(file: k.file, transform: k.transform.flat, intrinsics: k.intrinsics.flat,
                              width: k.width, height: k.height, depthWidth: k.depth.width, depthHeight: k.depth.height,
                              depthTransform: k.depthTransform.flat, depthIntrinsics: k.depthIntrinsics.flat,
                              sharpness: k.sharpness))
            for v in k.depth.depth { d.append(UInt16(min(max(v * 1000, 0), 65535))) }
            d.data.append(contentsOf: k.depth.confidence)
        }
        try d.data.write(to: raw.appendingPathComponent("depth.bin"))
        try JSONEncoder().encode(metas).write(to: raw.appendingPathComponent("keyframes.json"))
    }

    static func load(from folder: URL) throws -> (MeshData, [Keyframe]) {
        let raw = folder.appendingPathComponent("raw", isDirectory: true)
        let m = try Data(contentsOf: raw.appendingPathComponent("mesh.bin"))
        let metas = try JSONDecoder().decode([Meta].self, from: Data(contentsOf: raw.appendingPathComponent("keyframes.json")))
        let d = try Data(contentsOf: raw.appendingPathComponent("depth.bin"))

        var mesh = MeshData()
        try m.withUnsafeBytes { buf in
            guard buf.count >= 8 else { throw ScanError("Saved mesh is damaged.") }
            let n = Int(buf.loadUnaligned(fromByteOffset: 0, as: UInt32.self))
            let t = Int(buf.loadUnaligned(fromByteOffset: 4, as: UInt32.self))
            guard buf.count >= 8 + n * 24 + t * 12 + t else { throw ScanError("Saved mesh is damaged.") }
            var o = 8
            func f() -> Float { let v = buf.loadUnaligned(fromByteOffset: o, as: Float.self); o += 4; return v }
            mesh.positions.reserveCapacity(n)
            for _ in 0..<n { mesh.positions.append(SIMD3(f(), f(), f())) }
            for _ in 0..<n { mesh.normals.append(SIMD3(f(), f(), f())) }
            mesh.indices.reserveCapacity(t * 3)
            for _ in 0..<(t * 3) {
                mesh.indices.append(buf.loadUnaligned(fromByteOffset: o, as: UInt32.self))
                o += 4
            }
            mesh.faceClasses = Array(buf[o..<(o + t)])
        }

        var keyframes: [Keyframe] = []
        try d.withUnsafeBytes { buf in
            var o = 0
            for meta in metas {
                let count = meta.depthWidth * meta.depthHeight
                guard buf.count >= o + count * 3 else { throw ScanError("Saved depth data is damaged.") }
                var depth = [Float](repeating: 0, count: count)
                for i in 0..<count {
                    depth[i] = Float(buf.loadUnaligned(fromByteOffset: o + i * 2, as: UInt16.self)) / 1000
                }
                o += count * 2
                let conf = Array(buf[o..<(o + count)])
                o += count
                keyframes.append(Keyframe(
                    file: meta.file, transform: simd_float4x4(flat: meta.transform), intrinsics: simd_float3x3(flat: meta.intrinsics),
                    width: meta.width, height: meta.height,
                    depth: DepthSnapshot(depth: depth, confidence: conf, width: meta.depthWidth, height: meta.depthHeight),
                    depthTransform: simd_float4x4(flat: meta.depthTransform), depthIntrinsics: simd_float3x3(flat: meta.depthIntrinsics),
                    sharpness: meta.sharpness))
            }
        }
        return (mesh, keyframes)
    }
}
