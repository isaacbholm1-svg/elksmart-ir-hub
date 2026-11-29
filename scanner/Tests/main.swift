// macOS test tool for the scanner's Core code (run on CI, see .github/workflows/scanner.yml).
//
// Builds a synthetic room (checkerboard walls in different colours), renders
// "photos" and LiDAR depth maps from virtual cameras with slightly different
// exposures, runs the full MeshProcessor pipeline, then reloads the exported
// OBJ and USDZ and checks that the texture colour at every triangle matches the
// room's real colour there. Also checks raw save/load and the exports exist.

import CoreGraphics
import Foundation
import ImageIO
import simd

var failures = 0
func check(_ ok: Bool, _ message: String) {
    print(ok ? "PASS  \(message)" : "FAIL  \(message)")
    if !ok { failures += 1 }
}

let out = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : NSTemporaryDirectory() + "scantest")
try? FileManager.default.removeItem(at: out)
let images = out.appendingPathComponent("dataset/images", isDirectory: true)
try! FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)

// MARK: Synthetic room

let lo = SIMD3<Float>(-2, 0, -1.5), hi = SIMD3<Float>(2, 2.5, 1.5)

func trueColor(_ p: SIMD3<Float>) -> SIMD3<Float> {
    // Which surface the point is on: the axis it is closest to a bound on.
    var axis = 0, best = Float.greatestFiniteMagnitude, atLow = true
    for a in 0..<3 {
        if abs(p[a] - lo[a]) < best { best = abs(p[a] - lo[a]); axis = a; atLow = true }
        if abs(p[a] - hi[a]) < best { best = abs(p[a] - hi[a]); axis = a; atLow = false }
    }
    let base: SIMD3<Float>
    switch (axis, atLow) {
    case (1, true): base = SIMD3(0.75, 0.55, 0.35)   // floor: wood
    case (1, false): base = SIMD3(0.85, 0.85, 0.85)  // ceiling: white
    case (0, true): base = SIMD3(0.8, 0.3, 0.3)      // red wall
    case (0, false): base = SIMD3(0.3, 0.7, 0.35)    // green wall
    case (2, true): base = SIMD3(0.3, 0.45, 0.85)    // blue wall
    default: base = SIMD3(0.85, 0.75, 0.3)           // yellow wall
    }
    // Checkerboard in the plane of the surface (0.25 m squares).
    let q = (p / 0.25).rounded(.down)
    var sum = 0
    for a in 0..<3 where a != axis { sum += Int(q[a]) }
    return sum & 1 == 0 ? base : base * 0.5
}

/// One wall as a grid with its own vertices (so corners need welding), normals facing inward.
func addWall(_ mesh: inout MeshData, origin: SIMD3<Float>, u: SIMD3<Float>, v: SIMD3<Float>, normal: SIMD3<Float>, step: Float, flipSome: Bool) {
    let nu = Int((simd_length(u) / step).rounded()), nv = Int((simd_length(v) / step).rounded())
    let base = UInt32(mesh.positions.count)
    for j in 0...nv {
        for i in 0...nu {
            mesh.positions.append(origin + u * (Float(i) / Float(nu)) + v * (Float(j) / Float(nv)))
            mesh.normals.append(normal)
        }
    }
    var n = 0
    for j in 0..<nv {
        for i in 0..<nu {
            let a = base + UInt32(j * (nu + 1) + i), b = a + 1, c = a + UInt32(nu + 1), d = c + 1
            // Deliberately inconsistent winding on some triangles: fixWinding must repair it.
            let flip = flipSome && n % 3 == 0
            mesh.indices += flip ? [a, c, b] : [a, b, c]
            mesh.indices += [b, d, c]
            mesh.faceClasses += [0, 0]
            n += 1
        }
    }
}

var mesh = MeshData()
let s: Float = 0.1
addWall(&mesh, origin: SIMD3(lo.x, lo.y, lo.z), u: SIMD3(4, 0, 0), v: SIMD3(0, 0, 3), normal: SIMD3(0, 1, 0), step: s, flipSome: true)   // floor
addWall(&mesh, origin: SIMD3(lo.x, hi.y, lo.z), u: SIMD3(0, 0, 3), v: SIMD3(4, 0, 0), normal: SIMD3(0, -1, 0), step: s, flipSome: false) // ceiling
addWall(&mesh, origin: SIMD3(lo.x, lo.y, lo.z), u: SIMD3(0, 0, 3), v: SIMD3(0, 2.5, 0), normal: SIMD3(1, 0, 0), step: s, flipSome: false) // -x
addWall(&mesh, origin: SIMD3(hi.x, lo.y, lo.z), u: SIMD3(0, 2.5, 0), v: SIMD3(0, 0, 3), normal: SIMD3(-1, 0, 0), step: s, flipSome: true) // +x
addWall(&mesh, origin: SIMD3(lo.x, lo.y, lo.z), u: SIMD3(0, 2.5, 0), v: SIMD3(4, 0, 0), normal: SIMD3(0, 0, 1), step: s, flipSome: false) // -z
addWall(&mesh, origin: SIMD3(lo.x, lo.y, hi.z), u: SIMD3(4, 0, 0), v: SIMD3(0, 2.5, 0), normal: SIMD3(0, 0, -1), step: s, flipSome: false) // +z
// A tiny floating fragment that "Remove floating bits" should delete.
let fb = UInt32(mesh.positions.count)
mesh.positions += [SIMD3(0, 1, 0), SIMD3(0.02, 1, 0), SIMD3(0, 1.02, 0)]
mesh.normals += [SIMD3(0, 0, 1), SIMD3(0, 0, 1), SIMD3(0, 0, 1)]
mesh.indices += [fb, fb + 1, fb + 2]
mesh.faceClasses += [0]
let inputTriangles = mesh.triangleCount
print("Synthetic room: \(mesh.positions.count) vertices, \(inputTriangles) triangles")

// MARK: Virtual cameras

func intersectRoom(origin o: SIMD3<Float>, dir d: SIMD3<Float>) -> Float {
    var t = Float.greatestFiniteMagnitude
    for axis in 0..<3 where abs(d[axis]) > 1e-6 {
        let bound = d[axis] > 0 ? hi[axis] : lo[axis]
        t = min(t, (bound - o[axis]) / d[axis])
    }
    return t
}

let W = 640, H = 480
let fx: Float = 420, fy: Float = 420, cx: Float = 320, cy: Float = 240
let K = simd_float3x3(SIMD3(fx, 0, 0), SIMD3(0, fy, 0), SIMD3(cx, cy, 1))
let DW = 64, DH = 48
var keyframes: [Keyframe] = []
var exposures: [Float] = []

for i in 0..<28 {
    let yaw = Float(i) * (2 * .pi / 14)
    let pitch: Float = i < 14 ? 0.35 : -0.45
    let center = SIMD3<Float>(0.5 * sin(yaw * 0.5), 1.3, 0.3 * cos(yaw * 0.5))
    let f = SIMD3<Float>(sin(yaw) * cos(pitch), sin(pitch), -cos(yaw) * cos(pitch))
    let z = -f
    let x = simd_normalize(simd_cross(SIMD3(0, 1, 0), z))
    let y = simd_cross(z, x)
    let pose = simd_float4x4(SIMD4(x, 0), SIMD4(y, 0), SIMD4(z, 0), SIMD4(center, 1))
    let exposure: Float = 1 + 0.15 * sin(Float(i) * 1.7)
    exposures.append(exposure)

    var rgba = [UInt8](repeating: 255, count: W * H * 4)
    for py in 0..<H {
        for px in 0..<W {
            let dc = SIMD3<Float>((Float(px) + 0.5 - cx) / fx, -(Float(py) + 0.5 - cy) / fy, -1)
            let dw = (pose * SIMD4(dc, 0)).xyz
            let t = intersectRoom(origin: center, dir: dw)
            let c = (trueColor(center + dw * t) * exposure * 255).clamped(lowerBound: .zero, upperBound: SIMD3(repeating: 255))
            let o = (py * W + px) * 4
            rgba[o] = UInt8(c.x); rgba[o + 1] = UInt8(c.y); rgba[o + 2] = UInt8(c.z)
        }
    }
    let ctx = rgba.withUnsafeMutableBytes { buf in
        CGContext(data: buf.baseAddress, width: W, height: H, bitsPerComponent: 8, bytesPerRow: W * 4,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!.makeImage()!
    }
    let name = String(format: "images/kf_%04d.jpg", i)
    try! encodeJPEG(ctx, quality: 0.95)!.write(to: out.appendingPathComponent("dataset/" + name))

    var depth = [Float](repeating: 0, count: DW * DH)
    for dy in 0..<DH {
        for dx in 0..<DW {
            let px = (Float(dx) + 0.5) * Float(W) / Float(DW), py = (Float(dy) + 0.5) * Float(H) / Float(DH)
            let dc = SIMD3<Float>((px - cx) / fx, -(py - cy) / fy, -1)
            depth[dy * DW + dx] = intersectRoom(origin: center, dir: (pose * SIMD4(dc, 0)).xyz) // == depth along -z
        }
    }
    keyframes.append(Keyframe(
        file: name, transform: pose, intrinsics: K, width: W, height: H,
        depth: DepthSnapshot(depth: depth, confidence: [UInt8](repeating: 2, count: DW * DH), width: DW, height: DH),
        depthTransform: pose, depthIntrinsics: scaledIntrinsics(K, sx: Float(DW) / Float(W), sy: Float(DH) / Float(H)),
        sharpness: 100))
}
let meanExposure = exposures.reduce(0, +) / Float(exposures.count)
print("Rendered \(keyframes.count) keyframes")

// MARK: Raw save / load

try! RawScan.save(mesh: mesh, keyframes: keyframes, to: out)
let (mesh2, kf2) = try! RawScan.load(from: out)
check(mesh2.positions == mesh.positions && mesh2.indices == mesh.indices, "raw mesh round-trips")
check(kf2.count == keyframes.count && kf2[3].transform == keyframes[3].transform && abs(kf2[3].depth.depth[100] - keyframes[3].depth.depth[100]) < 0.002,
      "raw keyframes round-trip")

// MARK: Full pipeline

let start = Date()
var lastStage = ""
let result = try! MeshProcessor.run(mesh: mesh, keyframes: keyframes, folder: out, options: MeshProcessingOptions()) { stage, _ in
    if stage != lastStage { print("  … \(stage)"); lastStage = stage }
}
print(String(format: "Pipeline took %.1f s", Date().timeIntervalSince(start)))
for item in result.info { print("  \(item.key): \(item.value)") }
for e in result.exports {
    check(FileManager.default.fileExists(atPath: out.appendingPathComponent(e.path).path), "export exists: \(e.path)")
}
for f in ["dataset/transforms.json", "dataset/sparse/0/cameras.txt", "dataset/sparse/0/images.txt", "dataset/sparse/0/points3D.txt", "model.usdz"] {
    check(FileManager.default.fileExists(atPath: out.appendingPathComponent(f).path), "file exists: \(f)")
}
check(result.model == "model.usdz", "main model is USDZ")

// MARK: Colour accuracy of exported models

func colourError(_ url: URL, label: String, required: Bool = true) {
    func report(_ ok: Bool, _ message: String) {
        if required { check(ok, message) } else { print((ok ? "info  ok    " : "info  no    ") + message) }
    }
    guard let m = try? ModelConverter.load(url) else { report(false, "\(label): loads"); return }
    report(true, "\(label): loads (\(m.triangleCount) triangles, \(m.materials.count) materials)")
    var textures: [Int: RGBImage] = [:]
    for (i, mat) in m.materials.enumerated() {
        if let data = mat.texture, let src = CGImageSourceCreateWithData(data as CFData, nil),
           let img = CGImageSourceCreateImageAtIndex(src, 0, nil), let rgb = RGBImage(img) {
            textures[i] = rgb
        }
    }
    var errors: [Float] = []
    var untextured = 0
    for part in m.parts {
        guard let tex = textures[part.material], m.uvs.count == m.positions.count else {
            untextured += part.indices.count / 3
            continue
        }
        var i = 0
        while i + 2 < part.indices.count {
            let ia = Int(part.indices[i]), ib = Int(part.indices[i + 1]), ic = Int(part.indices[i + 2])
            let p = (m.positions[ia] + m.positions[ib] + m.positions[ic]) / 3
            let uv = (m.uvs[ia] + m.uvs[ib] + m.uvs[ic]) / 3
            // Skip triangles touching a checker edge (the colour legitimately changes there).
            let q = p / 0.25
            let frac = q - q.rounded(.down)
            let nearEdge = (0..<3).contains { a in
                let onAxis = abs(p[a] - lo[a]) < 0.01 || abs(p[a] - hi[a]) < 0.01
                return !onAxis && (frac[a] < 0.12 || frac[a] > 0.88)
            }
            if !nearEdge {
                let expected = trueColor(p) * meanExposure
                errors.append(simd_reduce_max(simd_abs(tex.sample(uv) - expected)))
            }
            i += 3
        }
    }
    errors.sort()
    guard !errors.isEmpty else { report(false, "\(label): has textured triangles"); return }
    let median = errors[errors.count / 2], p90 = errors[errors.count * 9 / 10]
    print(String(format: "  %@: %d checked, median error %.3f, 90th pct %.3f, untextured %d", label, errors.count, median, p90, untextured))
    report(median < 0.08, "\(label): median colour error < 0.08")
    report(p90 < 0.2, "\(label): 90% of triangles within 0.2")
}

print("ModelIO returns top-left UVs: \(ModelConverter.modelIOReturnsTopLeftUV)")
colourError(out.appendingPathComponent("model_obj/model.obj"), label: "OBJ")
// Every USDZ writing method, so CI shows which ones keep textures and colours right.
if let objMesh = try? ModelConverter.load(out.appendingPathComponent("model_obj/model.obj")) {
    for method in MeshExporter.USDZMethod.allCases {
        let url = out.appendingPathComponent("variant_\(method.rawValue).usdz")
        let ok = MeshExporter.writeUSDZ(objMesh, objURL: out.appendingPathComponent("model_obj/model.obj"), to: url, method: method)
        print("USDZ via \(method.rawValue): written=\(ok) textures=\(ok && MeshExporter.usdzHasTextures(url))")
        if ok { colourError(url, label: "USDZ[\(method.rawValue)]", required: false) }
    }
}
check(MeshExporter.usdzHasTextures(out.appendingPathComponent("model.usdz")), "model.usdz contains textures")
colourError(out.appendingPathComponent("model.usdz"), label: "USDZ")

// Floater removed, all walls kept.
if let m = try? ModelConverter.load(out.appendingPathComponent("model_obj/model.obj")) {
    let floaterGone = !m.positions.contains { simd_distance($0, SIMD3(0.01, 1.01, 0)) < 0.02 }
    check(floaterGone, "floating fragment removed")
    check(m.triangleCount > inputTriangles * 9 / 10, "most of the room kept (\(m.triangleCount) of \(inputTriangles))")
    let (bmin, bmax) = m.bounds
    check(simd_distance(bmin, lo) < 0.05 && simd_distance(bmax, hi) < 0.05, "model bounds match the room")
}

// COLMAP pose check: project a known point with the first image's pose.
if let txt = try? String(contentsOf: out.appendingPathComponent("dataset/sparse/0/images.txt")) {
    let line = txt.split(separator: "\n").first { !$0.hasPrefix("#") }!
    let v = line.split(separator: " ").compactMap { Float($0) }
    let q = simd_quatf(ix: v[2], iy: v[3], iz: v[4], r: v[1])
    let t = SIMD3(v[5], v[6], v[7])
    let kf = keyframes[0]
    let world = kf.transform.position + simd_normalize((kf.transform * SIMD4(0, 0, -1, 0)).xyz) * 2  // 2 m in front
    let pc = q.act(world) + t
    check(abs(pc.x) < 0.01 && abs(pc.y) < 0.01 && abs(pc.z - 2) < 0.01, "COLMAP pose puts a point 2 m ahead on the optical axis (got \(pc))")
}

// Re-process from raw data with other options.
let result2 = try? MeshProcessor.run(mesh: mesh2, keyframes: kf2, folder: out,
                                     options: MeshProcessingOptions(smooth: false, removeFloaters: false, removeUntextured: true,
                                                                    balanceExposure: false, maxDistance: 3, textureQuality: .standard)) { _, _ in }
check(result2 != nil, "re-processing from raw data with different options works")

print(failures == 0 ? "\nALL CHECKS PASSED" : "\n\(failures) CHECK(S) FAILED")
exit(failures == 0 ? 0 : 1)
