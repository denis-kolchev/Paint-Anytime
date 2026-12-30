import Foundation

/// Public, provider-independent command format. No executable code is accepted.
nonisolated struct DrawingScript: Codable, Sendable, Equatable {
    static let transferKey = "drawingScript"
    static let maximumBytes = 2 * 1024 * 1024
    var version: Int
    var title: String
    var width: Int
    var height: Int
    var commands: [Command]

    struct Command: Codable, Sendable, Equatable {
        var op: String
        var brush: String?
        var color: [Float]?
        var width: Float?
        var opacity: Float?
        var points: [[Float]]?
        var duration: Double?
        var layer: Int?
        /// Cubic Bezier segments: [c1x,c1y,c2x,c2y,endX,endY,endPressure].
        var start: [Float]?
        var curves: [[Float]]?
    }

    enum Invalid: LocalizedError {
        case message(String)
        var errorDescription: String? {
            if case .message(let value) = self { return value }
            return nil
        }
    }

    static func read(_ url: URL) throws -> Self {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maximumBytes + 1) ?? Data()
        return try decode(data)
    }

    static func decode(_ data: Data) throws -> Self {
        guard data.count <= maximumBytes else { throw Invalid.message("Drawing script exceeds 2 MB.") }
        let script = try JSONDecoder().decode(Self.self, from: data)
        try script.validate()
        return script
    }

    func validate(initialLayers: Int = 1) throws {
        guard (1...2).contains(version), (16...1024).contains(width), (16...1024).contains(height),
              !title.isEmpty, title.count <= 120, !commands.isEmpty, commands.count <= 1000 else {
            throw Invalid.message("Unsupported script version, canvas size, title or command count.")
        }
        var pointCount = 0
        var seconds = 0.0
        var layers = initialLayers
        var hasBrush = false
        let brushes = ["monoline", "pen", "fountainPen", "marker", "pencil", "crayon", "reed", "watercolor", "eraser"]
        for (index, command) in commands.enumerated() {
            var valid = true
            switch command.op {
            case "set_brush":
                valid = command.brush.map { brushes.contains($0) } == true
                    && command.width.map { $0.isFinite && (1...64).contains($0) } == true
                    && command.color.map { $0.count == 3 && $0.allSatisfy { $0.isFinite && (0...1).contains($0) } } == true
                    && (command.opacity ?? 1).isFinite && (0...1).contains(command.opacity ?? 1)
                hasBrush = valid
            case "draw_stroke":
                let points = command.points ?? []
                let duration = command.duration ?? 1
                valid = hasBrush && (2...2048).contains(points.count)
                    && duration.isFinite && (0.1...30).contains(duration)
                    && points.allSatisfy { point in
                        (point.count == 2 || point.count == 3)
                            && point.allSatisfy { $0.isFinite && (0...1).contains($0) }
                    }
                pointCount += points.count
                seconds += duration
            case "draw_path":
                let start = command.start ?? []
                let curves = command.curves ?? []
                let duration = command.duration ?? 1
                valid = version == 2 && hasBrush && start.count == 3
                    && start.allSatisfy { $0.isFinite && (0...1).contains($0) }
                    && (1...64).contains(curves.count)
                    && curves.allSatisfy { $0.count == 7 && $0.allSatisfy { $0.isFinite && (0...1).contains($0) } }
                    && duration.isFinite && (0.1...30).contains(duration)
                pointCount += 1 + curves.count * 3
                seconds += duration
            case "add_layer":
                layers += 1
                valid = layers <= 32
            case "select_layer":
                valid = command.layer.map { (0..<layers).contains($0) } == true
            default: valid = false
            }
            guard valid else { throw Invalid.message("Invalid drawing command \(index + 1): \(command.op).") }
        }
        guard pointCount <= 20000, seconds <= 600 else {
            throw Invalid.message("Drawing script exceeds 20,000 points or 10 minutes.")
        }
    }
}
