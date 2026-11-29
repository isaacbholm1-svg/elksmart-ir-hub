import ARKit
import RealityKit
import SwiftUI

extension DepthSnapshot {
    /// Copies an ARKit depth frame out of its pixel buffers.
    init(_ data: ARDepthData) {
        let map = data.depthMap
        CVPixelBufferLockBaseAddress(map, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
        let w = CVPixelBufferGetWidth(map), h = CVPixelBufferGetHeight(map)
        var depth = [Float](repeating: 0, count: w * h)
        var confidence = [UInt8](repeating: 2, count: w * h)
        if let base = CVPixelBufferGetBaseAddress(map) {
            let rowBytes = CVPixelBufferGetBytesPerRow(map)
            for y in 0..<h {
                let row = base.advanced(by: y * rowBytes).assumingMemoryBound(to: Float32.self)
                for x in 0..<w { depth[y * w + x] = row[x] }
            }
        }
        if let conf = data.confidenceMap {
            CVPixelBufferLockBaseAddress(conf, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(conf, .readOnly) }
            if let base = CVPixelBufferGetBaseAddress(conf), CVPixelBufferGetWidth(conf) == w {
                let rowBytes = CVPixelBufferGetBytesPerRow(conf)
                for y in 0..<h {
                    let row = base.advanced(by: y * rowBytes).assumingMemoryBound(to: UInt8.self)
                    for x in 0..<w { confidence[y * w + x] = row[x] }
                }
            }
        }
        self.init(depth: depth, confidence: confidence, width: w, height: h)
    }

    /// Median depth in a small window at the centre of the frame.
    static func centerDistance(_ data: ARDepthData) -> Float? {
        let map = data.depthMap
        CVPixelBufferLockBaseAddress(map, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(map) else { return nil }
        let w = CVPixelBufferGetWidth(map), h = CVPixelBufferGetHeight(map)
        let rowBytes = CVPixelBufferGetBytesPerRow(map)
        var values: [Float] = []
        for y in (h / 2 - 3)...(h / 2 + 3) {
            let row = base.advanced(by: y * rowBytes).assumingMemoryBound(to: Float32.self)
            for x in (w / 2 - 3)...(w / 2 + 3) where row[x] > 0 { values.append(row[x]) }
        }
        guard !values.isEmpty else { return nil }
        values.sort()
        return values[values.count / 2]
    }
}

func trackingMessage(_ state: ARCamera.TrackingState) -> String {
    switch state {
    case .normal: return ""
    case .notAvailable: return "Tracking unavailable"
    case .limited(let reason):
        switch reason {
        case .initializing: return "Starting up… move the phone slowly"
        case .excessiveMotion: return "Slow down"
        case .insufficientFeatures: return "Not enough detail here. Add light or aim at textured areas"
        case .relocalizing: return "Relocalizing… go back to where you were"
        @unknown default: return "Tracking limited"
        }
    }
}

struct ARViewContainer: UIViewRepresentable {
    let arView: ARView
    func makeUIView(context: Context) -> ARView { arView }
    func updateUIView(_ uiView: ARView, context: Context) {}
}

enum Haptics {
    private static let light = UIImpactFeedbackGenerator(style: .light)
    private static let notify = UINotificationFeedbackGenerator()

    static var enabled: Bool { UserDefaults.standard.object(forKey: "haptics") as? Bool ?? true }

    static func tick() {
        guard enabled else { return }
        light.impactOccurred(intensity: 0.5)
    }

    static func success() {
        guard enabled else { return }
        notify.notificationOccurred(.success)
    }
}

/// Centre reticle with the LiDAR distance to whatever it points at.
struct DistanceReticle: View {
    let distance: Float?
    var good: ClosedRange<Float> = 0.3...4

    var body: some View {
        VStack(spacing: 6) {
            ZStack {
                Circle().stroke(.white.opacity(0.9), lineWidth: 2).frame(width: 34, height: 34)
                Circle().fill(.white).frame(width: 4, height: 4)
            }
            if let distance {
                Text(Units.length(distance))
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background((good.contains(distance) ? Color.black : Color.orange).opacity(0.55), in: Capsule())
                    .foregroundStyle(.white)
            }
        }
        .shadow(radius: 2)
        .allowsHitTesting(false)
    }
}

/// Keeps the app alive briefly if the user leaves during processing.
@MainActor
final class BackgroundTask {
    private var id: UIBackgroundTaskIdentifier = .invalid

    func begin() {
        id = UIApplication.shared.beginBackgroundTask(withName: "Processing scan") { [weak self] in self?.end() }
        UIApplication.shared.isIdleTimerDisabled = true
    }

    func end() {
        UIApplication.shared.isIdleTimerDisabled = false
        if id != .invalid {
            UIApplication.shared.endBackgroundTask(id)
            id = .invalid
        }
    }
}

func formatDuration(_ t: TimeInterval) -> String {
    let s = Int(t)
    return String(format: "%d:%02d", s / 60, s % 60)
}
