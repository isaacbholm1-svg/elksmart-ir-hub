import RoomPlan
import UIKit
import simd

struct RoomExportResult {
    var model: String?
    var floorPlan: String?
    var info: [InfoItem]
    var exports: [ExportItem]
}

/// Plain copy of the parts of a RoomPlan result the floor plan needs.
private struct PlanInput {
    var walls: [CapturedRoom.Surface]
    var doors: [CapturedRoom.Surface]
    var windows: [CapturedRoom.Surface]
    var openings: [CapturedRoom.Surface]
    var floors: [CapturedRoom.Surface]
    var objects: [CapturedRoom.Object]
    /// Floors of each room, for per-room labels and areas.
    var rooms: [[CapturedRoom.Surface]]
}

enum RoomExporter {
    @MainActor
    static func export(rooms: [CapturedRoom], to folder: URL) async throws -> RoomExportResult {
        let usdz = folder.appendingPathComponent("room.usdz")
        var exports: [ExportItem] = []
        var plan: PlanInput

        do {
            let builder = StructureBuilder(options: [.beautifyObjects])
            let structure = try await builder.capturedStructure(from: rooms)
            try structure.export(to: usdz)
            plan = PlanInput(walls: structure.walls, doors: structure.doors, windows: structure.windows,
                             openings: structure.openings, floors: structure.floors, objects: structure.objects,
                             rooms: structure.rooms.map(\.floors))
            if let json = try? JSONEncoder().encode(structure) {
                try? json.write(to: folder.appendingPathComponent("room.json"))
            }
        } catch {
            // Fall back to the first room on its own.
            let room = rooms[0]
            try room.export(to: usdz)
            plan = PlanInput(walls: room.walls, doors: room.doors, windows: room.windows,
                             openings: room.openings, floors: room.floors, objects: room.objects, rooms: [room.floors])
            if let json = try? JSONEncoder().encode(room) {
                try? json.write(to: folder.appendingPathComponent("room.json"))
            }
        }
        exports.append(ExportItem(label: "USDZ 3D floor plan (iPhone, Mac, AR)", path: "room.usdz", icon: "arkit"))

        // Measurements.
        var floorArea: Float = 0
        for floor in plan.floors { floorArea += polygonArea(worldCorners(floor)) }
        let roomAreas = plan.rooms.map { floors in floors.reduce(Float(0)) { $0 + polygonArea(worldCorners($1)) } }
        let heights = plan.walls.map { $0.dimensions.y }.filter { $0 > 0.5 }
        let wallLength = plan.walls.reduce(Float(0)) { $0 + $1.dimensions.x }
        let wallArea = plan.walls.reduce(Float(0)) { $0 + $1.dimensions.x * $1.dimensions.y }
        var objectCounts: [String: Int] = [:]
        for o in plan.objects { objectCounts[prettyName("\(o.category)"), default: 0] += 1 }

        var info = [InfoItem(key: "Rooms", value: "\(max(plan.rooms.count, 1))")]
        if floorArea > 0 { info.append(InfoItem(key: "Floor area", value: Units.area(floorArea))) }
        if plan.rooms.count > 1 {
            for (i, a) in roomAreas.enumerated() where a > 0 {
                info.append(InfoItem(key: "Room \(i + 1)", value: Units.area(a)))
            }
        }
        if !heights.isEmpty {
            info.append(InfoItem(key: "Ceiling height", value: Units.lengthBoth(heights.reduce(0, +) / Float(heights.count))))
        }
        info.append(InfoItem(key: "Walls", value: "\(plan.walls.count) · \(String(format: "%.1f", wallLength)) m long · \(Units.area(wallArea))"))
        info.append(InfoItem(key: "Doors / windows / openings", value: "\(plan.doors.count) / \(plan.windows.count) / \(plan.openings.count)"))
        if !objectCounts.isEmpty {
            info.append(InfoItem(key: "Furniture", value: objectCounts.sorted { $0.key < $1.key }.map { "\($0.key) ×\($0.value)" }.joined(separator: ", ")))
        }

        // Floor plan as PNG and vector PDF.
        let layout = Layout(plan)
        let png = UIGraphicsImageRenderer(size: layout.size, format: {
            let f = UIGraphicsImageRendererFormat()
            f.scale = 1
            return f
        }()).image { ctx in draw(plan, layout: layout, area: floorArea, roomAreas: roomAreas, in: ctx.cgContext) }
        var floorPlan: String?
        if let data = png.pngData() {
            try data.write(to: folder.appendingPathComponent("floorplan.png"))
            floorPlan = "floorplan.png"
            exports.append(ExportItem(label: "Floor plan image (PNG)", path: "floorplan.png", icon: "photo"))
        }
        let pdf = UIGraphicsPDFRenderer(bounds: CGRect(origin: .zero, size: layout.size)).pdfData { ctx in
            ctx.beginPage()
            draw(plan, layout: layout, area: floorArea, roomAreas: roomAreas, in: ctx.cgContext)
        }
        try? pdf.write(to: folder.appendingPathComponent("floorplan.pdf"))
        exports.append(ExportItem(label: "Floor plan, printable vector (PDF)", path: "floorplan.pdf", icon: "doc.richtext"))

        exports += await ScanJobs.convertExports(usdz: usdz, folder: folder)
        if FileManager.default.fileExists(atPath: folder.appendingPathComponent("room.json").path) {
            exports.append(ExportItem(label: "Room data: walls, doors, furniture (JSON)", path: "room.json", icon: "curlybraces"))
        }
        return RoomExportResult(model: "room.usdz", floorPlan: floorPlan, info: info, exports: exports)
    }

    // MARK: Geometry helpers

    private static func worldCorners(_ s: CapturedRoom.Surface) -> [SIMD2<Float>] {
        s.polygonCorners.map { c in
            let w = s.transform * SIMD4(c, 1)
            return SIMD2(w.x, w.z)
        }
    }

    private static func polygonArea(_ p: [SIMD2<Float>]) -> Float {
        guard p.count >= 3 else { return 0 }
        var a: Float = 0
        for i in 0..<p.count {
            let j = (i + 1) % p.count
            a += p[i].x * p[j].y - p[j].x * p[i].y
        }
        return abs(a) / 2
    }

    private static func centroid(_ p: [SIMD2<Float>]) -> SIMD2<Float> {
        guard !p.isEmpty else { return .zero }
        return p.reduce(SIMD2<Float>.zero, +) / Float(p.count)
    }

    /// The two ends of a wall / door / window seen from above (x, z).
    private static func segment(_ s: CapturedRoom.Surface) -> (SIMD2<Float>, SIMD2<Float>) {
        let c = s.transform.position
        let axis = s.transform.columns.0.xyz
        let h = s.dimensions.x / 2
        let a = c - axis * h, b = c + axis * h
        return (SIMD2(a.x, a.z), SIMD2(b.x, b.z))
    }

    private static func footprint(_ o: CapturedRoom.Object) -> [SIMD2<Float>] {
        let c = o.transform.position
        let ax = o.transform.columns.0.xyz * (o.dimensions.x / 2)
        let az = o.transform.columns.2.xyz * (o.dimensions.z / 2)
        return [c - ax - az, c + ax - az, c + ax + az, c - ax + az].map { SIMD2($0.x, $0.z) }
    }

    // MARK: Drawing

    private struct Layout {
        let lo: SIMD2<Float>
        let scale: CGFloat
        let size: CGSize
        let margin: CGFloat = 150
        let header: CGFloat = 90

        init(_ plan: PlanInput) {
            var pts: [SIMD2<Float>] = []
            for w in plan.walls { let (a, b) = RoomExporter.segment(w); pts += [a, b] }
            for f in plan.floors { pts += RoomExporter.worldCorners(f) }
            for o in plan.objects { pts += RoomExporter.footprint(o) }
            if pts.isEmpty { pts = [SIMD2(0, 0), SIMD2(1, 1)] }
            let lo = pts.reduce(SIMD2<Float>(repeating: .greatestFiniteMagnitude)) { simd_min($0, $1) }
            let hi = pts.reduce(SIMD2<Float>(repeating: -.greatestFiniteMagnitude)) { simd_max($0, $1) }
            let span = simd_max(hi - lo, SIMD2(repeating: 0.5))
            let maxSide: CGFloat = 2400
            let scale = min((maxSide - 300) / CGFloat(span.x), (maxSide - 300) / CGFloat(span.y))
            self.lo = lo
            self.scale = scale
            size = CGSize(width: CGFloat(span.x) * scale + 300, height: CGFloat(span.y) * scale + 300 + 90)
        }

        func map(_ p: SIMD2<Float>) -> CGPoint {
            CGPoint(x: CGFloat(p.x - lo.x) * scale + margin, y: CGFloat(p.y - lo.y) * scale + margin + header)
        }
    }

    /// Draws in UIKit coordinates (origin top-left); used for both PNG and PDF.
    private static func draw(_ plan: PlanInput, layout: Layout, area: Float, roomAreas: [Float], in cg: CGContext) {
        let size = layout.size
        UIGraphicsPushContext(cg)
        defer { UIGraphicsPopContext() }
        UIColor.white.setFill()
        cg.fill(CGRect(origin: .zero, size: size))

        func polygon(_ pts: [CGPoint]) -> UIBezierPath {
            let path = UIBezierPath()
            guard let first = pts.first else { return path }
            path.move(to: first)
            pts.dropFirst().forEach { path.addLine(to: $0) }
            path.close()
            return path
        }

        // Floors, one tint per room.
        let tints: [UIColor] = [
            UIColor(red: 0.93, green: 0.95, blue: 1.0, alpha: 1), UIColor(red: 0.95, green: 1.0, blue: 0.94, alpha: 1),
            UIColor(red: 1.0, green: 0.96, blue: 0.92, alpha: 1), UIColor(red: 0.98, green: 0.94, blue: 1.0, alpha: 1),
        ]
        if plan.rooms.isEmpty || plan.rooms.allSatisfy({ $0.isEmpty }) {
            UIColor(white: 0.94, alpha: 1).setFill()
            for f in plan.floors { polygon(worldCorners(f).map(layout.map)).fill() }
        } else {
            for (i, floors) in plan.rooms.enumerated() {
                tints[i % tints.count].setFill()
                for f in floors { polygon(worldCorners(f).map(layout.map)).fill() }
            }
        }

        // Furniture.
        let labelFont = UIFont.systemFont(ofSize: 22, weight: .medium)
        for o in plan.objects {
            let path = polygon(footprint(o).map(layout.map))
            UIColor(red: 0.86, green: 0.9, blue: 0.98, alpha: 1).setFill()
            path.fill()
            UIColor(red: 0.45, green: 0.55, blue: 0.8, alpha: 1).setStroke()
            path.lineWidth = 2
            path.stroke()
            let center = layout.map(SIMD2(o.transform.position.x, o.transform.position.z))
            drawText(prettyName("\(o.category)"), at: center, font: labelFont, color: UIColor(red: 0.25, green: 0.3, blue: 0.5, alpha: 1))
        }

        // Walls, then openings / windows / doors cut into them.
        cg.setLineCap(.square)
        for w in plan.walls {
            let (a, b) = segment(w)
            strokeLine(cg, layout.map(a), layout.map(b), width: 10, color: UIColor(white: 0.12, alpha: 1))
        }
        for o in plan.openings {
            let (a, b) = segment(o)
            strokeLine(cg, layout.map(a), layout.map(b), width: 12, color: .white)
            cg.setLineDash(phase: 0, lengths: [10, 8])
            strokeLine(cg, layout.map(a), layout.map(b), width: 2, color: .gray)
            cg.setLineDash(phase: 0, lengths: [])
        }
        let windowColor = UIColor(red: 0.2, green: 0.6, blue: 0.95, alpha: 1)
        for wnd in plan.windows {
            let (a, b) = segment(wnd)
            strokeLine(cg, layout.map(a), layout.map(b), width: 12, color: .white)
            strokeLine(cg, layout.map(a), layout.map(b), width: 4, color: windowColor)
        }
        let doorColor = UIColor(red: 0.95, green: 0.55, blue: 0.15, alpha: 1)
        for d in plan.doors {
            let (a, b) = segment(d)
            let pa = layout.map(a), pb = layout.map(b)
            strokeLine(cg, pa, pb, width: 12, color: .white)
            strokeLine(cg, pa, pb, width: 4, color: doorColor)
            let radius = hypot(pb.x - pa.x, pb.y - pa.y)
            let start = atan2(pb.y - pa.y, pb.x - pa.x)
            let arc = UIBezierPath(arcCenter: pa, radius: radius, startAngle: start, endAngle: start - .pi / 2, clockwise: false)
            doorColor.withAlphaComponent(0.6).setStroke()
            arc.lineWidth = 2
            arc.stroke()
        }

        // Wall lengths.
        let dimFont = UIFont.monospacedDigitSystemFont(ofSize: 22, weight: .semibold)
        for w in plan.walls where w.dimensions.x >= 0.4 {
            let (a, b) = segment(w)
            let pa = layout.map(a), pb = layout.map(b)
            let mid = CGPoint(x: (pa.x + pb.x) / 2, y: (pa.y + pb.y) / 2)
            let len = max(hypot(pb.x - pa.x, pb.y - pa.y), 1)
            let normal = CGPoint(x: -(pb.y - pa.y) / len, y: (pb.x - pa.x) / len)
            let ft = w.dimensions.x * 3.28084
            let label = String(format: "%.2f m · %d′%d″", w.dimensions.x, Int(ft), Int((ft - Float(Int(ft))) * 12))
            drawText(label, at: CGPoint(x: mid.x + normal.x * 30, y: mid.y + normal.y * 30), font: dimFont, color: UIColor(white: 0.2, alpha: 1))
        }

        // Room labels.
        if plan.rooms.count > 1 {
            let roomFont = UIFont.systemFont(ofSize: 30, weight: .bold)
            for (i, floors) in plan.rooms.enumerated() {
                let corners = floors.flatMap { worldCorners($0) }
                guard !corners.isEmpty else { continue }
                let c = layout.map(centroid(corners))
                drawText("Room \(i + 1)", at: CGPoint(x: c.x, y: c.y - 18), font: roomFont, color: UIColor(white: 0.15, alpha: 1))
                if i < roomAreas.count, roomAreas[i] > 0 {
                    drawText(Units.area(roomAreas[i]), at: CGPoint(x: c.x, y: c.y + 18), font: dimFont, color: UIColor(white: 0.3, alpha: 1))
                }
            }
        }

        // Title, legend, scale bar.
        let title = area > 0 ? "Floor plan · \(Units.area(area))" : "Floor plan"
        (title as NSString).draw(at: CGPoint(x: layout.margin, y: 40), withAttributes: [
            .font: UIFont.systemFont(ofSize: 42, weight: .bold), .foregroundColor: UIColor.black,
        ])
        let y0 = size.height - 60
        strokeLine(cg, CGPoint(x: layout.margin, y: y0), CGPoint(x: layout.margin + layout.scale, y: y0), width: 6, color: .black)
        drawText("1 m", at: CGPoint(x: layout.margin + layout.scale / 2, y: y0 - 26), font: dimFont, color: .black)
        var lx = layout.margin + layout.scale + 60
        for (name, color) in [("Door", doorColor), ("Window", windowColor)] {
            strokeLine(cg, CGPoint(x: lx, y: y0), CGPoint(x: lx + 40, y: y0), width: 5, color: color)
            (name as NSString).draw(at: CGPoint(x: lx + 50, y: y0 - 14), withAttributes: [.font: dimFont, .foregroundColor: UIColor.darkGray])
            lx += 190
        }
    }

    private static func strokeLine(_ cg: CGContext, _ a: CGPoint, _ b: CGPoint, width: CGFloat, color: UIColor) {
        cg.setStrokeColor(color.cgColor)
        cg.setLineWidth(width)
        cg.move(to: a)
        cg.addLine(to: b)
        cg.strokePath()
    }

    private static func drawText(_ text: String, at center: CGPoint, font: UIFont, color: UIColor) {
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .backgroundColor: UIColor.white.withAlphaComponent(0.75)]
        let s = text as NSString
        let size = s.size(withAttributes: attrs)
        s.draw(at: CGPoint(x: center.x - size.width / 2, y: center.y - size.height / 2), withAttributes: attrs)
    }
}
