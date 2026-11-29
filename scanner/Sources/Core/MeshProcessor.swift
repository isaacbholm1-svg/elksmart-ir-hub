import CoreGraphics
import Foundation
import simd

struct MeshProcessingOptions: Codable, Equatable {
    enum TextureQuality: String, Codable, CaseIterable, Identifiable {
        case standard, high, maximum
        var id: String { rawValue }
        var title: String {
            switch self {
            case .standard: return "Standard"
            case .high: return "High"
            case .maximum: return "Maximum"
            }
        }
        /// Texture atlas pages of up to 4096 × 4096.
        var maxPages: Int {
            switch self {
            case .standard: return 2
            case .high: return 4
            case .maximum: return 8
            }
        }
    }

    var smooth = true
    var removeFloaters = true
    var removeUntextured = false
    var balanceExposure = true
    /// Surfaces only seen from further than this are dropped (metres).
    var maxDistance: Float = 5
    var textureQuality = TextureQuality.high
}

struct ProcessedScan {
    var model: String?
    var exports: [ExportItem]
    var info: [InfoItem]
}

/// Turns a LiDAR mesh + keyframe photos into a clean, photo-textured model.
///
///  1. Weld the ARKit mesh chunks, fix winding, optionally smooth (Taubin) and
///     remove floating fragments.
///  2. For every triangle, score each photo that sees it: on-screen size,
///     how frontal the view is, sharpness and distance from the image edge.
///     Occlusion is checked against that photo's own LiDAR depth.
///  3. Smooth the choice across neighbours (fewer seams), group triangles into
///     charts, balance exposure between photos along seams.
///  4. Pack the charts into a few texture atlas pages, cut straight from the
///     full-resolution photos.
///  5. Export USDZ, GLB, OBJ, STL, PLY, a coloured point cloud and a
///     splat / NeRF dataset (transforms.json + COLMAP).
enum MeshProcessor {
    typealias Progress = (String, Double) -> Void

    static func run(mesh input: MeshData, keyframes: [Keyframe], folder: URL,
                    options: MeshProcessingOptions, progress: @escaping Progress) throws -> ProcessedScan {
        guard input.triangleCount > 0 else { throw ScanError("No surfaces were captured. Scan again and move around the space more.") }
        guard !keyframes.isEmpty else { throw ScanError("No photos were captured. Move slower and keep the phone steady.") }
        let dataset = folder.appendingPathComponent("dataset", isDirectory: true)

        // 1. Geometry clean-up.
        progress("Cleaning up the mesh", 0.01)
        var geo = weld(input, cell: 0.002)
        fixWinding(&geo)
        var adjacency = Adjacency(indices: geo.indices, vertexCount: geo.positions.count)
        if options.smooth {
            progress("Smoothing surfaces", 0.03)
            taubinSmooth(&geo.positions, adjacency: adjacency, iterations: 4)
        }
        if options.removeFloaters {
            let minFaces = max(40, geo.indices.count / 3 / 1500)
            if removeSmallComponents(&geo, adjacency: adjacency, minFaces: minFaces) {
                adjacency = Adjacency(indices: geo.indices, vertexCount: geo.positions.count)
            }
        }
        geo.normals = vertexNormals(geo.positions, geo.indices)
        let N = geo.positions.count
        let T = geo.indices.count / 3
        guard T > 0 else { throw ScanError("Nothing was left after clean-up. Try turning off \"Remove floating bits\".") }

        var faceNormal = [SIMD3<Float>](repeating: .zero, count: T)
        var faceCenter = [SIMD3<Float>](repeating: .zero, count: T)
        for t in 0..<T {
            let a = geo.positions[Int(geo.indices[3 * t])], b = geo.positions[Int(geo.indices[3 * t + 1])], c = geo.positions[Int(geo.indices[3 * t + 2])]
            let n = simd_cross(b - a, c - a)
            let l = simd_length(n)
            faceNormal[t] = l > 0 ? n / l : .zero
            faceCenter[t] = (a + b + c) / 3
        }

        // 2. Score photos per triangle (keep the best three candidates).
        let K = keyframes.count
        let sharp = keyframes.map(\.sharpness).sorted()
        let medianSharp = max(sharp[sharp.count / 2], 1e-6)
        var thumbs = [RGBImage?](repeating: nil, count: K)
        var candKF = [Int32](repeating: -1, count: T * 3)
        var candScore = [Float](repeating: 0, count: T * 3)
        var minDist = [Float](repeating: .greatestFiniteMagnitude, count: T)
        var visible = [Bool](repeating: false, count: N)
        var pix = [SIMD2<Float>](repeating: .zero, count: N)

        for (k, kf) in keyframes.enumerated() {
            progress("Choosing the best photo for each surface", 0.05 + 0.35 * Double(k) / Double(K))
            autoreleasepool {
                thumbs[k] = RGBImage.load(dataset.appendingPathComponent(kf.file), maxSize: 320)
            }
            let cam = kf.imageCamera, dcam = kf.depthCamera
            let depth = kf.depth
            let camPos = kf.transform.position
            let sharpWeight = min(max(kf.sharpness / medianSharp, 0.35), 1.4)
            let margin: Float = 0.01 * cam.width

            for v in 0..<N {
                visible[v] = false
                let p = geo.positions[v]
                let (px, d) = cam.project(p)
                guard d > 0.08, d < 8, cam.inside(px, margin: margin) else { continue }
                let (dp, dd) = dcam.project(p)
                let dx = Int(dp.x), dy = Int(dp.y)
                if dx >= 0, dy >= 0, dx < depth.width, dy < depth.height {
                    let measured = depth.depth[dy * depth.width + dx]
                    if measured > 0 && dd > measured + 0.03 + 0.025 * measured { continue } // hidden behind something
                }
                visible[v] = true
                pix[v] = px
            }

            for t in 0..<T {
                let a = Int(geo.indices[3 * t]), b = Int(geo.indices[3 * t + 1]), c = Int(geo.indices[3 * t + 2])
                guard visible[a], visible[b], visible[c] else { continue }
                let toCam = camPos - faceCenter[t]
                let dist = simd_length(toCam)
                let facing = simd_dot(faceNormal[t], toCam / dist)
                guard facing > 0.12 else { continue }
                let e1 = pix[b] - pix[a], e2 = pix[c] - pix[a]
                let area = abs(e1.x * e2.y - e1.y * e2.x) * 0.5
                let center = (pix[a] + pix[b] + pix[c]) / 3
                let off = SIMD2(center.x / cam.width - 0.5, center.y / cam.height - 0.5)
                let edgeWeight = 1 - min(0.65, simd_length(off) * 0.9)
                let score = (area + 0.01) * facing * edgeWeight * sharpWeight
                minDist[t] = min(minDist[t], dist)
                // Insert into the top-3 list.
                let o = 3 * t
                if score > candScore[o + 2] {
                    var j = 2
                    while j > 0 && score > candScore[o + j - 1] {
                        candScore[o + j] = candScore[o + j - 1]
                        candKF[o + j] = candKF[o + j - 1]
                        j -= 1
                    }
                    candScore[o + j] = score
                    candKF[o + j] = Int32(k)
                }
            }
        }

        // Range crop + untextured handling.
        progress("Smoothing texture seams", 0.42)
        var keep = [Bool](repeating: true, count: T)
        for t in 0..<T {
            if candKF[3 * t] >= 0 {
                if minDist[t] > options.maxDistance { keep[t] = false }
            } else if options.removeUntextured {
                keep[t] = false
            } else {
                var nearest = Float.greatestFiniteMagnitude
                for kf in keyframes { nearest = min(nearest, simd_distance(kf.transform.position, faceCenter[t])) }
                if nearest > options.maxDistance { keep[t] = false }
            }
        }

        // 3a. Label smoothing (iterated conditional modes over the top-3 candidates).
        var label = [Int32](repeating: -1, count: T)
        for t in 0..<T where keep[t] { label[t] = candKF[3 * t] }
        for _ in 0..<5 {
            for t in 0..<T where label[t] >= 0 {
                let o = 3 * t
                let best = candScore[o]
                var bestEnergy: Float = -1, bestLabel = label[t]
                for j in 0..<3 {
                    let k = candKF[o + j]
                    if k < 0 { break }
                    var same: Float = 0
                    adjacency.forEachFaceNeighbor(t) { n in if label[n] == k { same += 1 } }
                    let energy = candScore[o + j] / best + 0.4 * same
                    if energy > bestEnergy {
                        bestEnergy = energy
                        bestLabel = k
                    }
                }
                label[t] = bestLabel
            }
        }

        // 3b. Charts: connected faces sharing a photo.
        var chartOf = [Int32](repeating: -1, count: T)
        var charts: [Chart] = []
        var stack: [Int] = []
        for t in 0..<T where label[t] >= 0 && chartOf[t] < 0 {
            let id = Int32(charts.count)
            var chart = Chart(keyframe: Int(label[t]))
            chartOf[t] = id
            stack.append(t)
            while let f = stack.popLast() {
                chart.faces.append(Int32(f))
                adjacency.forEachFaceNeighbor(f) { n in
                    if chartOf[n] < 0 && label[n] == label[t] {
                        chartOf[n] = id
                        stack.append(n)
                    }
                }
            }
            charts.append(chart)
        }

        // 3c. Exposure balancing along seams.
        var gains = [SIMD3<Float>](repeating: SIMD3(repeating: 1), count: K)
        if options.balanceExposure {
            progress("Balancing colours between photos", 0.47)
            gains = solveGains(geo: geo, label: label, adjacency: adjacency, keyframes: keyframes, thumbs: thumbs)
        }

        // 4. Texture atlas.
        progress("Building texture atlas", 0.5)
        var textured = try buildAtlas(geo: geo, charts: &charts, keyframes: keyframes, gains: gains, dataset: dataset,
                                      quality: options.textureQuality) { f in
            progress("Building texture atlas", 0.5 + 0.25 * f)
        }
        // Untextured but kept faces: grey part.
        var grey: [UInt32] = []
        var greyIndex = [UInt32](repeating: .max, count: N)
        for t in 0..<T where keep[t] && label[t] < 0 {
            for j in 0..<3 {
                let v = Int(geo.indices[3 * t + j])
                if greyIndex[v] == .max {
                    greyIndex[v] = UInt32(textured.positions.count)
                    textured.positions.append(geo.positions[v])
                    textured.normals.append(geo.normals[v])
                    textured.uvs.append(.zero)
                    textured.colors.append(SIMD3(repeating: 0.6))
                }
                grey.append(greyIndex[v])
            }
        }
        if !grey.isEmpty {
            textured.materials.append(TexturedMesh.Material(name: "untextured", texture: nil, color: SIMD4(0.6, 0.6, 0.6, 1)))
            textured.parts.append(TexturedMesh.Part(material: textured.materials.count - 1, indices: grey))
        }
        guard textured.triangleCount > 0 else { throw ScanError("No surface was close enough to a photo. Increase the range or scan closer.") }

        // 5a. Coloured point cloud + splat / NeRF dataset.
        progress("Building point cloud", 0.78)
        let cloud = PointAccumulator(voxel: 0.006)
        for (k, kf) in keyframes.enumerated() {
            guard let thumb = thumbs[k] else { continue }
            let cam = kf.imageCamera, dcam = kf.depthCamera, depth = kf.depth
            let gain = gains[k]
            let limit = min(options.maxDistance, 5)
            var y = 0
            while y < depth.height {
                var x = 0
                while x < depth.width {
                    let i = y * depth.width + x
                    let d = depth.depth[i]
                    if depth.confidence[i] >= 2, d > 0.1, d < limit {
                        let world = (kf.depthTransform * dcam.unprojectToCamera(px: Float(x) + 0.5, py: Float(y) + 0.5, depth: d)).xyz
                        let (px, _) = cam.project(world)
                        if cam.inside(px, margin: 0) {
                            cloud.add(world, color: thumb.sample(SIMD2(px.x / cam.width, px.y / cam.height)) * gain)
                        }
                    }
                    x += 2
                }
                y += 2
            }
        }
        let points = cloud.points(minHits: keyframes.count > 20 ? 2 : 1)
        try PointCloudFile.write(positions: points.positions, colors: points.colors, to: dataset.appendingPathComponent("points3D.ply"))
        let frames = keyframes.map { CameraFrame(file: $0.file, transform: $0.transform, intrinsics: $0.intrinsics, width: $0.width, height: $0.height) }
        try DatasetWriter.writeTransforms(frames: frames, plyFile: "points3D.ply", to: dataset.appendingPathComponent("transforms.json"))
        try DatasetWriter.writeColmap(frames: frames, points: points.positions, colors: points.colors, datasetFolder: dataset)

        // 5b. Model files.
        progress("Writing model files", 0.85)
        let export = try MeshExporter.exportAll(textured, folder: folder, includeUSDZ: true) { stage in
            progress(stage, 0.9)
        }
        var exports = export.items
        exports.append(ExportItem(label: "Coloured point cloud (PLY)", path: "dataset/points3D.ply", icon: "circle.dotted"))
        exports.append(ExportItem(label: "Splat / NeRF dataset: photos + poses + COLMAP (zip)", path: "dataset", icon: "sparkles"))

        // Stats.
        let (lo, hi) = textured.bounds
        let size = hi - lo
        let texturedFaces = charts.reduce(0) { $0 + $1.faces.count }
        let pageCount = textured.materials.filter { $0.texture != nil }.count
        let photo = keyframes[0]
        let info = [
            InfoItem(key: "Size (W × H × D)", value: String(format: "%.2f × %.2f × %.2f m", size.x, size.y, size.z)),
            InfoItem(key: "Surface area", value: Units.area(textured.surfaceArea)),
            InfoItem(key: "Triangles", value: textured.triangleCount.formatted()),
            InfoItem(key: "Textured", value: String(format: "%.0f%%", Double(texturedFaces) / Double(max(textured.triangleCount, 1)) * 100)),
            InfoItem(key: "Texture", value: "\(pageCount) atlas page\(pageCount == 1 ? "" : "s"), \(charts.count.formatted()) patches"),
            InfoItem(key: "Photos", value: "\(keyframes.count) at \(photo.width)×\(photo.height)"),
            InfoItem(key: "Point cloud", value: "\(points.positions.count.formatted()) points"),
            InfoItem(key: "Storage", value: folderSize(folder)),
        ]
        progress("Done", 1)
        return ProcessedScan(model: export.usdz ? "model.usdz" : "model_obj/model.obj", exports: exports, info: info)
    }

    // MARK: - Geometry helpers

    struct Geo {
        var positions: [SIMD3<Float>]
        var normals: [SIMD3<Float>]
        var indices: [UInt32]
    }

    /// Merges vertices closer than `cell` (ARKit mesh chunks overlap at their borders)
    /// and drops degenerate triangles. Keeps ARKit's normals as orientation hints.
    static func weld(_ m: MeshData, cell: Float) -> Geo {
        var map: [SIMD3<Int32>: UInt32] = [:]
        map.reserveCapacity(m.positions.count)
        var remap = [UInt32](repeating: 0, count: m.positions.count)
        var positions: [SIMD3<Float>] = [], normalSums: [SIMD3<Float>] = []
        for (i, p) in m.positions.enumerated() {
            let q = SIMD3<Int32>((p / cell).clamped(lowerBound: SIMD3(repeating: -1e8), upperBound: SIMD3(repeating: 1e8)), rounding: .toNearestOrAwayFromZero)
            if let j = map[q] {
                remap[i] = j
                normalSums[Int(j)] += i < m.normals.count ? m.normals[i] : .zero
            } else {
                let j = UInt32(positions.count)
                map[q] = j
                remap[i] = j
                positions.append(p)
                normalSums.append(i < m.normals.count ? m.normals[i] : .zero)
            }
        }
        var indices: [UInt32] = []
        indices.reserveCapacity(m.indices.count)
        var seen = Set<SIMD3<UInt32>>()
        var t = 0
        while t + 2 < m.indices.count {
            let a = remap[Int(m.indices[t])], b = remap[Int(m.indices[t + 1])], c = remap[Int(m.indices[t + 2])]
            t += 3
            if a == b || b == c || a == c { continue }
            let area = simd_length(simd_cross(positions[Int(b)] - positions[Int(a)], positions[Int(c)] - positions[Int(a)]))
            if area < 1e-9 { continue }
            // Drop exact duplicates (same triangle from two overlapping chunks).
            let sorted = SIMD3(min(a, b, c), a + b + c - min(a, b, c) - max(a, b, c), max(a, b, c))
            if !seen.insert(sorted).inserted { continue }
            indices += [a, b, c]
        }
        let normals = normalSums.map { n -> SIMD3<Float> in
            let l = simd_length(n)
            return l > 0 ? n / l : SIMD3(0, 1, 0)
        }
        return Geo(positions: positions, normals: normals, indices: indices)
    }

    /// Makes each triangle's winding agree with the scanner's normals (which point toward where it was seen from).
    static func fixWinding(_ g: inout Geo) {
        var t = 0
        while t + 2 < g.indices.count {
            let a = Int(g.indices[t]), b = Int(g.indices[t + 1]), c = Int(g.indices[t + 2])
            let n = simd_cross(g.positions[b] - g.positions[a], g.positions[c] - g.positions[a])
            if simd_dot(n, g.normals[a] + g.normals[b] + g.normals[c]) < 0 {
                g.indices.swapAt(t + 1, t + 2)
            }
            t += 3
        }
    }

    static func vertexNormals(_ positions: [SIMD3<Float>], _ indices: [UInt32]) -> [SIMD3<Float>] {
        var n = [SIMD3<Float>](repeating: .zero, count: positions.count)
        var t = 0
        while t + 2 < indices.count {
            let a = Int(indices[t]), b = Int(indices[t + 1]), c = Int(indices[t + 2])
            let f = simd_cross(positions[b] - positions[a], positions[c] - positions[a])
            n[a] += f; n[b] += f; n[c] += f
            t += 3
        }
        return n.map { v in
            let l = simd_length(v)
            return l > 1e-12 ? v / l : SIMD3(0, 1, 0)
        }
    }

    /// Volume-preserving smoothing: alternating shrink (λ) and inflate (μ) Laplacian steps.
    static func taubinSmooth(_ positions: inout [SIMD3<Float>], adjacency: Adjacency, iterations: Int) {
        let lambda: Float = 0.5, mu: Float = -0.53
        var next = positions
        for i in 0..<(iterations * 2) {
            let w = i % 2 == 0 ? lambda : mu
            for v in 0..<positions.count {
                let ns = adjacency.vertexNeighbors(v)
                guard ns.count >= 3, !adjacency.isBoundary[v] else { next[v] = positions[v]; continue }
                var avg = SIMD3<Float>.zero
                for n in ns { avg += positions[Int(n)] }
                avg /= Float(ns.count)
                next[v] = positions[v] + w * (avg - positions[v])
            }
            swap(&positions, &next)
        }
    }

    /// Removes connected pieces with fewer than `minFaces` triangles. Returns true if anything changed.
    static func removeSmallComponents(_ g: inout Geo, adjacency: Adjacency, minFaces: Int) -> Bool {
        let T = g.indices.count / 3
        var comp = [Int32](repeating: -1, count: T)
        var sizes: [Int] = []
        var stack: [Int] = []
        for t in 0..<T where comp[t] < 0 {
            let id = Int32(sizes.count)
            var size = 0
            comp[t] = id
            stack.append(t)
            while let f = stack.popLast() {
                size += 1
                adjacency.forEachFaceNeighbor(f) { n in
                    if comp[n] < 0 {
                        comp[n] = id
                        stack.append(n)
                    }
                }
            }
            sizes.append(size)
        }
        guard sizes.contains(where: { $0 < minFaces }) else { return false }
        var kept: [UInt32] = []
        kept.reserveCapacity(g.indices.count)
        for t in 0..<T where sizes[Int(comp[t])] >= minFaces {
            kept += [g.indices[3 * t], g.indices[3 * t + 1], g.indices[3 * t + 2]]
        }
        // Compact unused vertices.
        var remap = [Int32](repeating: -1, count: g.positions.count)
        var positions: [SIMD3<Float>] = [], normals: [SIMD3<Float>] = []
        for i in 0..<kept.count {
            let v = Int(kept[i])
            if remap[v] < 0 {
                remap[v] = Int32(positions.count)
                positions.append(g.positions[v])
                normals.append(g.normals[v])
            }
            kept[i] = UInt32(remap[v])
        }
        g = Geo(positions: positions, normals: normals, indices: kept)
        return true
    }

    // MARK: - Exposure

    /// Per-photo RGB gains so neighbouring texture patches from different photos match.
    /// Least squares on log colour differences sampled along seams, with a pull toward 1.
    static func solveGains(geo: Geo, label: [Int32], adjacency: Adjacency, keyframes: [Keyframe], thumbs: [RGBImage?]) -> [SIMD3<Float>] {
        let K = keyframes.count
        var sa: [Int32] = [], sb: [Int32] = [], diff: [SIMD3<Float>] = []
        let cams = keyframes.map(\.imageCamera)
        func sample(_ k: Int, _ p: SIMD3<Float>) -> SIMD3<Float>? {
            guard let thumb = thumbs[k] else { return nil }
            let (px, d) = cams[k].project(p)
            guard d > 0, cams[k].inside(px, margin: 1) else { return nil }
            return thumb.sample(SIMD2(px.x / cams[k].width, px.y / cams[k].height))
        }
        for (key, f1, f2) in adjacency.sharedEdges {
            let la = label[Int(f1)], lb = label[Int(f2)]
            guard la >= 0, lb >= 0, la != lb else { continue }
            let v0 = Int(key >> 32), v1 = Int(key & 0xFFFF_FFFF)
            let mid = (geo.positions[v0] + geo.positions[v1]) / 2
            guard let ca = sample(Int(la), mid), let cb = sample(Int(lb), mid) else { continue }
            let lumA = simd_reduce_add(ca) / 3, lumB = simd_reduce_add(cb) / 3
            guard lumA > 0.04, lumA < 0.96, lumB > 0.04, lumB < 0.96 else { continue }
            let lca = simd_max(ca, SIMD3(repeating: 0.02)), lcb = simd_max(cb, SIMD3(repeating: 0.02))
            sa.append(la)
            sb.append(lb)
            diff.append(SIMD3(log(lcb.x) - log(lca.x), log(lcb.y) - log(lca.y), log(lcb.z) - log(lca.z)))
            if diff.count > 300_000 { break }
        }
        guard !diff.isEmpty else { return [SIMD3<Float>](repeating: SIMD3(repeating: 1), count: K) }

        // Per photo list of its samples.
        var count = [Int](repeating: 0, count: K + 1)
        for i in 0..<diff.count { count[Int(sa[i]) + 1] += 1; count[Int(sb[i]) + 1] += 1 }
        for k in 0..<K { count[k + 1] += count[k] }
        var fill = count
        var list = [Int32](repeating: 0, count: diff.count * 2)
        for i in 0..<diff.count {
            list[fill[Int(sa[i])]] = Int32(i); fill[Int(sa[i])] += 1
            list[fill[Int(sb[i])]] = Int32(i); fill[Int(sb[i])] += 1
        }

        var x = [SIMD3<Float>](repeating: .zero, count: K)
        let prior: Float = 3
        for _ in 0..<60 {
            for k in 0..<K {
                var sum = SIMD3<Float>.zero
                var n: Float = 0
                for j in count[k]..<count[k + 1] {
                    let i = Int(list[j])
                    // x_a + log ca = x_b + log cb  =>  x_a = x_b + d ;  x_b = x_a - d
                    if Int(sa[i]) == k { sum += x[Int(sb[i])] + diff[i] } else { sum += x[Int(sa[i])] - diff[i] }
                    n += 1
                }
                x[k] = sum / (n + prior)
            }
        }
        return x.map { v in
            SIMD3(exp(v.x), exp(v.y), exp(v.z)).clamped(lowerBound: SIMD3(repeating: 0.6), upperBound: SIMD3(repeating: 1.6))
        }
    }

    // MARK: - Texture atlas

    struct Chart {
        var keyframe: Int
        var faces: [Int32] = []
        var minPx = SIMD2<Float>(repeating: .greatestFiniteMagnitude)
        var maxPx = SIMD2<Float>(repeating: -.greatestFiniteMagnitude)
        var page = 0
        var x = 0, y = 0, w = 0, h = 0
    }

    static func buildAtlas(geo: Geo, charts: inout [Chart], keyframes: [Keyframe], gains: [SIMD3<Float>],
                           dataset: URL, quality: MeshProcessingOptions.TextureQuality,
                           progress: (Double) -> Void) throws -> TexturedMesh {
        let cams = keyframes.map(\.imageCamera)
        // Source rectangles in photo pixels.
        var area: Float = 0
        var maxSide: Float = 1
        for c in 0..<charts.count {
            let cam = cams[charts[c].keyframe]
            for f in charts[c].faces {
                for j in 0..<3 {
                    let (px, _) = cam.project(geo.positions[Int(geo.indices[3 * Int(f) + j])])
                    charts[c].minPx = simd_min(charts[c].minPx, px)
                    charts[c].maxPx = simd_max(charts[c].maxPx, px)
                }
            }
            charts[c].minPx = simd_max(charts[c].minPx - 2, SIMD2(0, 0))
            charts[c].maxPx = simd_min(charts[c].maxPx + 2, SIMD2(cam.width, cam.height))
            let s = charts[c].maxPx - charts[c].minPx
            area += max(s.x, 1) * max(s.y, 1)
            maxSide = max(maxSide, s.x, s.y)
        }

        // Pick page size and texel scale so everything fits.
        let pad = 3
        var pageSize = 4096
        let budget = Float(quality.maxPages) * 4096 * 4096 * 0.55
        var scale = min(1, sqrt(budget / max(area, 1)))
        let needed = area * scale * scale / 0.55
        if needed < 1024 * 1024 { pageSize = 1024 } else if needed < 2048 * 2048 { pageSize = 2048 }
        scale = min(scale, Float(pageSize - 2 * pad - 2) / maxSide)

        // Shelf packing, photo by photo so each photo is decoded once per page.
        let order = charts.indices.sorted { a, b in
            if charts[a].keyframe != charts[b].keyframe { return charts[a].keyframe < charts[b].keyframe }
            return (charts[a].maxPx.y - charts[a].minPx.y) > (charts[b].maxPx.y - charts[b].minPx.y)
        }
        var pages = 0
        for _ in 0..<12 {
            var page = 0, x = 0, y = 0, shelf = 0
            for c in order {
                let s = (charts[c].maxPx - charts[c].minPx) * scale
                let w = max(Int(s.x.rounded(.up)), 1) + 2 * pad, h = max(Int(s.y.rounded(.up)), 1) + 2 * pad
                if x + w > pageSize { x = 0; y += shelf; shelf = 0 }
                if y + h > pageSize { page += 1; x = 0; y = 0; shelf = 0 }
                charts[c].page = page
                charts[c].x = x
                charts[c].y = y
                charts[c].w = w
                charts[c].h = h
                x += w
                shelf = max(shelf, h)
            }
            pages = page + 1
            if pages <= quality.maxPages { break }
            scale *= 0.85
        }

        // Output vertices: one per (chart, mesh vertex).
        var out = TexturedMesh()
        var stamp = [Int32](repeating: -1, count: geo.positions.count)
        var outIndex = [UInt32](repeating: 0, count: geo.positions.count)
        var pageIndices = [[UInt32]](repeating: [], count: pages)
        var vertexPage: [Int32] = []
        let P = Float(pageSize)
        for (ci, chart) in charts.enumerated() {
            let cam = cams[chart.keyframe]
            for f in chart.faces {
                for j in 0..<3 {
                    let v = Int(geo.indices[3 * Int(f) + j])
                    if stamp[v] != Int32(ci) {
                        stamp[v] = Int32(ci)
                        outIndex[v] = UInt32(out.positions.count)
                        let (px, _) = cam.project(geo.positions[v])
                        let local = (px - chart.minPx) * scale
                        let u = (Float(chart.x + pad) + local.x) / P
                        let w = (Float(chart.y + pad) + local.y) / P
                        out.positions.append(geo.positions[v])
                        out.normals.append(geo.normals[v])
                        out.uvs.append(SIMD2(min(max(u, 0), 1), min(max(w, 0), 1)))
                        out.colors.append(SIMD3(repeating: 0.6))
                        vertexPage.append(Int32(chart.page))
                    }
                    pageIndices[chart.page].append(outIndex[v])
                }
            }
        }

        // Render pages.
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        for page in 0..<pages {
            progress(Double(page) / Double(pages))
            let pageCharts = order.filter { charts[$0].page == page }
            guard !pageCharts.isEmpty,
                  let ctx = CGContext(data: nil, width: pageSize, height: pageSize, bitsPerComponent: 8, bytesPerRow: pageSize * 4,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
                  let data = ctx.data else { continue }
            ctx.setFillColor(CGColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: pageSize, height: pageSize))
            ctx.interpolationQuality = .high
            let pixels = data.assumingMemoryBound(to: UInt8.self)

            var loadedKF = -1
            var image: CGImage?
            for c in pageCharts {
                let chart = charts[c]
                if chart.keyframe != loadedKF {
                    loadedKF = chart.keyframe
                    image = autoreleasepool { loadCGImage(dataset.appendingPathComponent(keyframes[chart.keyframe].file)) }
                }
                guard let image else { continue }
                let cam = cams[chart.keyframe]
                // Top-left page coordinates -> CoreGraphics bottom-left coordinates.
                let drawX = CGFloat(chart.x + pad) - CGFloat(chart.minPx.x * scale)
                let drawTop = CGFloat(chart.y + pad) - CGFloat(chart.minPx.y * scale)
                let drawW = CGFloat(cam.width * scale), drawH = CGFloat(cam.height * scale)
                ctx.saveGState()
                ctx.clip(to: CGRect(x: chart.x, y: pageSize - chart.y - chart.h, width: chart.w, height: chart.h))
                ctx.draw(image, in: CGRect(x: drawX, y: CGFloat(pageSize) - drawTop - drawH, width: drawW, height: drawH))
                ctx.restoreGState()

                let g = gains[chart.keyframe]
                if abs(g.x - 1) > 0.01 || abs(g.y - 1) > 0.01 || abs(g.z - 1) > 0.01 {
                    for row in chart.y..<min(chart.y + chart.h, pageSize) {
                        var p = row * pageSize * 4 + chart.x * 4
                        for _ in 0..<min(chart.w, pageSize - chart.x) {
                            pixels[p] = UInt8(min(Float(pixels[p]) * g.x, 255))
                            pixels[p + 1] = UInt8(min(Float(pixels[p + 1]) * g.y, 255))
                            pixels[p + 2] = UInt8(min(Float(pixels[p + 2]) * g.z, 255))
                            p += 4
                        }
                    }
                }
            }

            // Vertex colours straight from the finished page.
            for v in 0..<out.positions.count where vertexPage[v] == Int32(page) {
                let px = min(max(Int(out.uvs[v].x * P), 0), pageSize - 1)
                let py = min(max(Int(out.uvs[v].y * P), 0), pageSize - 1)
                let o = (py * pageSize + px) * 4
                out.colors[v] = SIMD3(Float(pixels[o]), Float(pixels[o + 1]), Float(pixels[o + 2])) / 255
            }

            guard let cg = ctx.makeImage(), let jpeg = encodeJPEG(cg, quality: 0.9) else {
                throw ScanError("Couldn't encode the texture.")
            }
            out.materials.append(TexturedMesh.Material(name: "atlas_\(page)", texture: jpeg))
            out.parts.append(TexturedMesh.Part(material: out.materials.count - 1, indices: pageIndices[page]))
        }
        return out
    }
}

/// Face and vertex neighbourhoods of a triangle mesh.
struct Adjacency {
    /// Up to 3 edge-sharing neighbours per face (-1 = none).
    private(set) var faceNbr: [Int32]
    /// Vertex neighbours in CSR form.
    private(set) var vOffsets: [Int32]
    private(set) var vList: [Int32]
    private(set) var isBoundary: [Bool]
    /// (edge key = v0 << 32 | v1, face1, face2) for every interior edge.
    private(set) var sharedEdges: [(UInt64, Int32, Int32)]

    init(indices: [UInt32], vertexCount: Int) {
        let T = indices.count / 3
        var edges: [(UInt64, Int32)] = []
        edges.reserveCapacity(T * 3)
        for t in 0..<T {
            for j in 0..<3 {
                let a = indices[3 * t + j], b = indices[3 * t + (j + 1) % 3]
                let key = (UInt64(min(a, b)) << 32) | UInt64(max(a, b))
                edges.append((key, Int32(t)))
            }
        }
        edges.sort { $0.0 < $1.0 }

        var nbr = [Int32](repeating: -1, count: T * 3)
        var boundary = [Bool](repeating: false, count: vertexCount)
        var shared: [(UInt64, Int32, Int32)] = []
        var unique: [UInt64] = []
        unique.reserveCapacity(edges.count / 2 + 1)

        func link(_ f: Int32, _ g: Int32) {
            let o = Int(f) * 3
            for j in 0..<3 where nbr[o + j] < 0 || nbr[o + j] == g {
                nbr[o + j] = g
                return
            }
        }
        var i = 0
        while i < edges.count {
            var j = i + 1
            while j < edges.count && edges[j].0 == edges[i].0 { j += 1 }
            let key = edges[i].0
            unique.append(key)
            if j - i == 1 {
                boundary[Int(key >> 32)] = true
                boundary[Int(key & 0xFFFF_FFFF)] = true
            } else {
                for a in i..<(j - 1) {
                    link(edges[a].1, edges[a + 1].1)
                    link(edges[a + 1].1, edges[a].1)
                    shared.append((key, edges[a].1, edges[a + 1].1))
                }
            }
            i = j
        }

        var degree = [Int32](repeating: 0, count: vertexCount + 1)
        for key in unique {
            degree[Int(key >> 32) + 1] += 1
            degree[Int(key & 0xFFFF_FFFF) + 1] += 1
        }
        for v in 0..<vertexCount { degree[v + 1] += degree[v] }
        var fill = degree
        var list = [Int32](repeating: 0, count: Int(degree[vertexCount]))
        for key in unique {
            let a = Int(key >> 32), b = Int(key & 0xFFFF_FFFF)
            list[Int(fill[a])] = Int32(b); fill[a] += 1
            list[Int(fill[b])] = Int32(a); fill[b] += 1
        }

        faceNbr = nbr
        isBoundary = boundary
        sharedEdges = shared
        vOffsets = degree
        vList = list
    }

    @inline(__always)
    func forEachFaceNeighbor(_ t: Int, _ body: (Int) -> Void) {
        for j in 0..<3 {
            let n = faceNbr[t * 3 + j]
            if n >= 0 { body(Int(n)) }
        }
    }

    @inline(__always)
    func vertexNeighbors(_ v: Int) -> ArraySlice<Int32> {
        vList[Int(vOffsets[v])..<Int(vOffsets[v + 1])]
    }
}
