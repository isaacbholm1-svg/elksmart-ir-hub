import Foundation
import simd

/// Buffered text output for large OBJ / COLMAP files.
final class TextWriter {
    private let handle: FileHandle
    private var buffer = [UInt8]()

    init(url: URL) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try FileHandle(forWritingTo: url)
        buffer.reserveCapacity(1 << 22)
    }

    func write(_ s: String) {
        buffer.append(contentsOf: s.utf8)
        if buffer.count > 1 << 22 { flush() }
    }

    func flush() {
        guard !buffer.isEmpty else { return }
        handle.write(Data(buffer))
        buffer.removeAll(keepingCapacity: true)
    }

    func close() {
        flush()
        try? handle.close()
    }
}

/// Binary data builder (little endian on all Apple hardware).
struct BinaryBuffer {
    var data = Data()

    mutating func append<T>(_ value: T) {
        var v = value
        withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
    }

    mutating func align(to n: Int, with byte: UInt8 = 0) {
        while data.count % n != 0 { data.append(byte) }
    }
}

/// Merges points into a voxel grid (one averaged, coloured point per voxel).
final class PointAccumulator {
    let voxel: Float
    private var index: [Int64: Int32] = [:]
    private var sums: [SIMD3<Float>] = []
    private var colors: [SIMD3<Float>] = []
    private var counts: [Float] = []

    init(voxel: Float) {
        self.voxel = voxel
    }

    var count: Int { sums.count }

    func add(_ p: SIMD3<Float>, color: SIMD3<Float>) {
        guard p.x.isFinite, p.y.isFinite, p.z.isFinite,
              abs(p.x) < 5000, abs(p.y) < 5000, abs(p.z) < 5000 else { return }
        let q = (p / voxel).rounded(.down)
        let mask: Int64 = 0x1FFFFF
        let key = ((Int64(q.x) & mask) << 42) | ((Int64(q.y) & mask) << 21) | (Int64(q.z) & mask)
        if let i = index[key] {
            let j = Int(i)
            sums[j] += p
            colors[j] += color
            counts[j] += 1
        } else {
            index[key] = Int32(sums.count)
            sums.append(p)
            colors.append(color)
            counts.append(1)
        }
    }

    /// Averaged points; drops voxels seen fewer than `minHits` times (noise).
    func points(minHits: Float = 1) -> (positions: [SIMD3<Float>], colors: [SIMD3<Float>]) {
        var p: [SIMD3<Float>] = [], c: [SIMD3<Float>] = []
        p.reserveCapacity(sums.count)
        c.reserveCapacity(sums.count)
        for i in 0..<sums.count where counts[i] >= minHits {
            p.append(sums[i] / counts[i])
            c.append((colors[i] / counts[i]).clamped(lowerBound: .zero, upperBound: SIMD3(repeating: 1)))
        }
        return (p, c)
    }
}

enum PointCloudFile {
    /// Binary PLY: x y z float, red green blue uchar.
    static func write(positions: [SIMD3<Float>], colors: [SIMD3<Float>], to url: URL) throws {
        var out = BinaryBuffer()
        out.data.reserveCapacity(positions.count * 15 + 256)
        let header = """
        ply
        format binary_little_endian 1.0
        comment Created by 3D Scanner (metres, Y up)
        element vertex \(positions.count)
        property float x
        property float y
        property float z
        property uchar red
        property uchar green
        property uchar blue
        end_header

        """
        out.data.append(Data(header.utf8))
        for i in 0..<positions.count {
            let p = positions[i]
            let c = (colors[i] * 255).rounded(.toNearestOrAwayFromZero).clamped(lowerBound: .zero, upperBound: SIMD3(repeating: 255))
            out.append(p.x); out.append(p.y); out.append(p.z)
            out.append(UInt8(c.x)); out.append(UInt8(c.y)); out.append(UInt8(c.z))
        }
        try out.data.write(to: url)
    }
}

/// One posed photo.
struct CameraFrame {
    /// Path relative to the dataset folder, e.g. "images/frame_00001.jpg".
    var file: String
    var transform: simd_float4x4
    var intrinsics: simd_float3x3
    var width: Int
    var height: Int
}

enum DatasetWriter {
    /// nerfstudio transforms.json. ARKit's camera convention (x right, y up,
    /// looking down -z) is the OpenGL convention nerfstudio expects.
    static func writeTransforms(frames: [CameraFrame], plyFile: String?, to url: URL) throws {
        func intrinsics(_ f: CameraFrame) -> [String: Any] {
            [
                "fl_x": Double(f.intrinsics.columns.0.x),
                "fl_y": Double(f.intrinsics.columns.1.y),
                "cx": Double(f.intrinsics.columns.2.x),
                "cy": Double(f.intrinsics.columns.2.y),
                "w": f.width,
                "h": f.height,
            ]
        }
        var root: [String: Any] = [
            "camera_model": "OPENCV",
            "k1": 0, "k2": 0, "p1": 0, "p2": 0,
            "frames": frames.map { f -> [String: Any] in
                var d = intrinsics(f)
                d["file_path"] = f.file
                d["transform_matrix"] = f.transform.rows
                return d
            },
        ]
        if let first = frames.first {
            root.merge(intrinsics(first)) { a, _ in a }
        }
        if let plyFile { root["ply_file_path"] = plyFile }
        let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: url)
    }

    /// COLMAP text model in <dataset>/sparse/0 (cameras.txt, images.txt, points3D.txt),
    /// as used by Gaussian splatting tools (3DGS, gsplat, Brush, Postshot…).
    /// Image names are relative to <dataset>/images.
    static func writeColmap(frames: [CameraFrame], points: [SIMD3<Float>], colors: [SIMD3<Float>], datasetFolder: URL) throws {
        let sparse = datasetFolder.appendingPathComponent("sparse/0", isDirectory: true)
        try FileManager.default.createDirectory(at: sparse, withIntermediateDirectories: true)

        var cameras = "# Camera list with one line of data per camera:\n#   CAMERA_ID, MODEL, WIDTH, HEIGHT, PARAMS[]\n# Number of cameras: \(frames.count)\n"
        var images = "# Image list with two lines of data per image:\n#   IMAGE_ID, QW, QX, QY, QZ, TX, TY, TZ, CAMERA_ID, NAME\n#   POINTS2D[] as (X, Y, POINT3D_ID)\n# Number of images: \(frames.count)\n"
        // OpenGL (ARKit) camera axes -> OpenCV / COLMAP axes: flip camera y and z.
        let flip = simd_float4x4(diagonal: SIMD4(1, -1, -1, 1))
        for (i, f) in frames.enumerated() {
            let id = i + 1
            let k = f.intrinsics
            cameras += "\(id) PINHOLE \(f.width) \(f.height) \(k.columns.0.x) \(k.columns.1.y) \(k.columns.2.x) \(k.columns.2.y)\n"
            let w2c = (f.transform * flip).inverse
            let q = simd_quatf(w2c.rotation3x3)
            let t = w2c.columns.3
            let name = (f.file as NSString).lastPathComponent
            images += "\(id) \(q.real) \(q.imag.x) \(q.imag.y) \(q.imag.z) \(t.x) \(t.y) \(t.z) \(id) \(name)\n\n"
        }
        try cameras.write(to: sparse.appendingPathComponent("cameras.txt"), atomically: true, encoding: .utf8)
        try images.write(to: sparse.appendingPathComponent("images.txt"), atomically: true, encoding: .utf8)

        let out = try TextWriter(url: sparse.appendingPathComponent("points3D.txt"))
        out.write("# 3D point list with one line of data per point:\n#   POINT3D_ID, X, Y, Z, R, G, B, ERROR, TRACK[] as (IMAGE_ID, POINT2D_IDX)\n")
        let step = max(1, points.count / 1_000_000)
        var id = 1
        var i = 0
        while i < points.count {
            let p = points[i]
            let c = (colors[i] * 255).rounded(.toNearestOrAwayFromZero).clamped(lowerBound: .zero, upperBound: SIMD3(repeating: 255))
            out.write("\(id) \(p.x) \(p.y) \(p.z) \(Int(c.x)) \(Int(c.y)) \(Int(c.z)) 0\n")
            id += 1
            i += step
        }
        out.close()
    }
}

enum Zipper {
    /// Zips a folder with the system's built-in zip support (NSFileCoordinator .forUploading).
    static func zip(folder: URL, named name: String) throws -> URL {
        let dest = FileManager.default.temporaryDirectory.appendingPathComponent(name + ".zip")
        var coordError: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(readingItemAt: folder, options: [.forUploading], error: &coordError) { zipped in
            do {
                if FileManager.default.fileExists(atPath: dest.path) { try FileManager.default.removeItem(at: dest) }
                try FileManager.default.copyItem(at: zipped, to: dest)
            } catch {
                copyError = error
            }
        }
        if let e = coordError ?? copyError { throw e }
        return dest
    }
}

func fileCount(in folder: URL, extensions: Set<String>) -> Int {
    let items = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
    return items.filter { extensions.contains($0.pathExtension.lowercased()) }.count
}

func folderBytes(_ url: URL) -> Int64 {
    var total: Int64 = 0
    if let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) {
        for case let f as URL in e {
            total += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
    }
    return total
}

func folderSize(_ url: URL) -> String {
    ByteCountFormatter.string(fromByteCount: folderBytes(url), countStyle: .file)
}

func removeItems(_ names: [String], in folder: URL) {
    for n in names { try? FileManager.default.removeItem(at: folder.appendingPathComponent(n)) }
}
