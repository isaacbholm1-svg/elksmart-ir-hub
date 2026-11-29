import CoreGraphics
import Foundation
import simd

// Core code (this folder) must not import ARKit, UIKit or RoomPlan:
// it is also compiled into a macOS test tool on CI (scanner/Tests).

extension SIMD4 where Scalar == Float {
    var xyz: SIMD3<Float> { SIMD3(x, y, z) }
}

extension simd_float4x4 {
    var position: SIMD3<Float> { columns.3.xyz }
    var rotation3x3: simd_float3x3 { simd_float3x3(columns.0.xyz, columns.1.xyz, columns.2.xyz) }

    /// Row-major nested array, as used by transforms.json.
    var rows: [[Double]] {
        (0..<4).map { r in [Double(columns.0[r]), Double(columns.1[r]), Double(columns.2[r]), Double(columns.3[r])] }
    }

    /// Column-major flat array (for saving).
    var flat: [Float] {
        [columns.0, columns.1, columns.2, columns.3].flatMap { [$0.x, $0.y, $0.z, $0.w] }
    }

    init(flat a: [Float]) {
        self.init(SIMD4(a[0], a[1], a[2], a[3]), SIMD4(a[4], a[5], a[6], a[7]),
                  SIMD4(a[8], a[9], a[10], a[11]), SIMD4(a[12], a[13], a[14], a[15]))
    }
}

extension simd_float3x3 {
    var flat: [Float] {
        [columns.0, columns.1, columns.2].flatMap { [$0.x, $0.y, $0.z] }
    }

    init(flat a: [Float]) {
        self.init(SIMD3(a[0], a[1], a[2]), SIMD3(a[3], a[4], a[5]), SIMD3(a[6], a[7], a[8]))
    }
}

/// Angle in radians between the orientations of two poses.
func rotationAngle(_ a: simd_float4x4, _ b: simd_float4x4) -> Float {
    let qa = simd_quatf(a.rotation3x3), qb = simd_quatf(b.rotation3x3)
    let angle = (qa.inverse * qb).angle
    return min(angle, 2 * .pi - angle)
}

/// Camera intrinsics scaled to another image size (same field of view).
func scaledIntrinsics(_ k: simd_float3x3, sx: Float, sy: Float) -> simd_float3x3 {
    var m = k
    m.columns.0.x *= sx
    m.columns.1.y *= sy
    m.columns.2.x *= sx
    m.columns.2.y *= sy
    return m
}

/// A pinhole camera in ARKit's convention: x right, y up, looking down -z,
/// image pixels with y pointing down (sensor / landscape orientation).
struct PinholeCamera {
    let worldToCamera: simd_float4x4
    let fx: Float, fy: Float, cx: Float, cy: Float
    let width: Float, height: Float

    init(transform: simd_float4x4, intrinsics k: simd_float3x3, width: Int, height: Int) {
        worldToCamera = transform.inverse
        fx = k.columns.0.x
        fy = k.columns.1.y
        cx = k.columns.2.x
        cy = k.columns.2.y
        self.width = Float(width)
        self.height = Float(height)
    }

    /// Pixel position and depth (distance along the view axis).
    @inline(__always)
    func project(_ p: SIMD3<Float>) -> (pixel: SIMD2<Float>, depth: Float) {
        let c = worldToCamera * SIMD4(p, 1)
        let d = -c.z
        guard d > 1e-4 else { return (SIMD2(-1, -1), d) }
        return (SIMD2(fx * c.x / d + cx, cy - fy * c.y / d), d)
    }

    /// Camera-space point for a pixel at a given depth.
    @inline(__always)
    func unprojectToCamera(px: Float, py: Float, depth d: Float) -> SIMD4<Float> {
        SIMD4((px - cx) * d / fx, -(py - cy) * d / fy, -d, 1)
    }

    @inline(__always)
    func inside(_ p: SIMD2<Float>, margin: Float) -> Bool {
        p.x >= margin && p.y >= margin && p.x <= width - margin && p.y <= height - margin
    }
}

/// "objectTooFar" -> "Object too far"
func prettyName(_ raw: String) -> String {
    var out = ""
    for ch in raw {
        if ch.isUppercase { out += " " + ch.lowercased() } else { out.append(ch) }
    }
    return out.prefix(1).uppercased() + out.dropFirst()
}

enum Units {
    static var imperial: Bool { UserDefaults.standard.string(forKey: "units") == "imperial" }

    static func length(_ m: Float) -> String {
        if imperial {
            let inches = Double(m) * 39.3701
            let ft = Int(inches / 12)
            let inch = inches - Double(ft) * 12
            return ft > 0 ? String(format: "%d′ %.1f″", ft, inch) : String(format: "%.1f″", inch)
        }
        return m < 1 ? String(format: "%.1f cm", m * 100) : String(format: "%.2f m", m)
    }

    static func lengthBoth(_ m: Float) -> String {
        String(format: "%.2f m (%.1f ft)", m, m * 3.28084)
    }

    static func area(_ m2: Float) -> String {
        imperial ? String(format: "%.0f ft² (%.1f m²)", m2 * 10.7639, m2) : String(format: "%.1f m² (%.0f ft²)", m2, m2 * 10.7639)
    }
}

struct ScanError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct InfoItem: Codable, Hashable {
    var key: String
    var value: String
}

struct ExportItem: Codable, Hashable {
    var label: String
    /// File or folder inside the scan folder. Folders are zipped when shared.
    var path: String
    var icon: String?
}
