import CoreGraphics
import Foundation

/// SVG path data only; XML and styling remain outside the geometry parser.
struct SVGPathParser {
    enum ParseError: Error { case invalidPath }
    // The largest bundled logo has 159 elements. Keep ample headroom while bounding synchronous work.
    private static let maximumCommands = 4_096
    private static let maximumElements = 4_096
    private let bytes: [UInt8]
    private var index = 0
    private var commandCount = 0
    private var elementCount = 0
    private var point = CGPoint.zero
    private var start = CGPoint.zero
    private var cubicControl: CGPoint?
    private var quadControl: CGPoint?
    private let path = CGMutablePath()

    init(_ data: String) { bytes = Array(data.utf8) }

    static func parse(_ data: String) throws -> CGPath {
        guard data.utf8.count <= 256 * 1_024 else { throw ParseError.invalidPath }
        var parser = Self(data)
        return try parser.parse()
    }

    private mutating func parse() throws -> CGPath {
        var command: UInt8?
        var first = true
        while skipSeparators() {
            guard commandCount < Self.maximumCommands else { throw ParseError.invalidPath }
            commandCount += 1
            if isLetter(bytes[index]) { command = bytes[index]; index += 1 }
            guard let activeCommand = command else { throw ParseError.invalidPath }
            let upper = activeCommand & ~32
            let relative = activeCommand >= 97
            if first && upper != 77 { throw ParseError.invalidPath }
            first = false
            // Arcs reserve their expanded cubic elements separately; implicit repetitions count too.
            if upper != 65 { try reserveElements(1) }
            if upper == 90 {
                path.closeSubpath(); point = start; cubicControl = nil; quadControl = nil
                // Close has no implicit numeric repetitions.
                command = nil
                continue
            }
            let before = index
            let oldCubic = cubicControl, oldQuad = quadControl
            cubicControl = nil; quadControl = nil
            switch upper {
            case 77, 76:
                let next = try coordinate(relative)
                if upper == 77 { path.move(to: next); start = next }
                else { path.addLine(to: next) }
                point = next
            case 72:
                let x = try number() + (relative ? point.x : 0)
                point.x = x; path.addLine(to: point)
            case 86:
                let y = try number() + (relative ? point.y : 0)
                point.y = y; path.addLine(to: point)
            case 67:
                let a = try coordinate(relative), b = try coordinate(relative), end = try coordinate(relative)
                path.addCurve(to: end, control1: a, control2: b); point = end; cubicControl = b
            case 83:
                let a = oldCubic.map { reflected($0) } ?? point
                let b = try coordinate(relative), end = try coordinate(relative)
                path.addCurve(to: end, control1: a, control2: b); point = end; cubicControl = b
            case 81:
                let control = try coordinate(relative), end = try coordinate(relative)
                path.addQuadCurve(to: end, control: control); point = end; quadControl = control
            case 84:
                let control = oldQuad.map { reflected($0) } ?? point
                let end = try coordinate(relative)
                path.addQuadCurve(to: end, control: control); point = end; quadControl = control
            case 65:
                let rx = try number(), ry = try number(), rotation = try number()
                let large = try flag(), sweep = try flag(), end = try coordinate(relative)
                try addArc(rx: rx, ry: ry, rotation: rotation, large: large, sweep: sweep, end: end)
                point = end
            default: throw ParseError.invalidPath
            }
            guard index > before else { throw ParseError.invalidPath }
            // Additional coordinate pairs after moveto are lineto commands.
            if upper == 77 { command = relative ? 108 : 76 }
        }
        guard !first else { throw ParseError.invalidPath }
        return path.copy()!
    }

    private mutating func reserveElements(_ count: Int) throws {
        guard count <= Self.maximumElements - elementCount else { throw ParseError.invalidPath }
        elementCount += count
    }

    private func reflected(_ control: CGPoint) -> CGPoint {
        CGPoint(x: 2 * point.x - control.x, y: 2 * point.y - control.y)
    }

    private mutating func coordinate(_ relative: Bool) throws -> CGPoint {
        let x = try number(), y = try number()
        return CGPoint(x: x + (relative ? point.x : 0), y: y + (relative ? point.y : 0))
    }

    @discardableResult private mutating func skipSeparators() -> Bool {
        while index < bytes.count && (bytes[index] == 44 || bytes[index] == 32 || bytes[index] == 9 || bytes[index] == 10 || bytes[index] == 13) { index += 1 }
        return index < bytes.count
    }

    private func isLetter(_ byte: UInt8) -> Bool { (65...90).contains(byte) || (97...122).contains(byte) }
    private func isDigit(_ byte: UInt8) -> Bool { (48...57).contains(byte) }

    private mutating func number() throws -> CGFloat {
        guard skipSeparators() else { throw ParseError.invalidPath }
        let begin = index
        if bytes[index] == 43 || bytes[index] == 45 { index += 1 }
        var digits = 0
        while index < bytes.count && isDigit(bytes[index]) { index += 1; digits += 1 }
        if index < bytes.count && bytes[index] == 46 {
            index += 1
            while index < bytes.count && isDigit(bytes[index]) { index += 1; digits += 1 }
        }
        guard digits > 0 else { throw ParseError.invalidPath }
        if index < bytes.count && (bytes[index] == 69 || bytes[index] == 101) {
            index += 1
            if index < bytes.count && (bytes[index] == 43 || bytes[index] == 45) { index += 1 }
            let exponent = index
            while index < bytes.count && isDigit(bytes[index]) { index += 1 }
            guard index > exponent else { throw ParseError.invalidPath }
        }
        guard let value = Double(String(decoding: bytes[begin..<index], as: UTF8.self)), value.isFinite,
              abs(value) <= 1_000_000 else { throw ParseError.invalidPath }
        return CGFloat(value)
    }

    private mutating func flag() throws -> Bool {
        guard skipSeparators(), bytes[index] == 48 || bytes[index] == 49 else { throw ParseError.invalidPath }
        let value = bytes[index] == 49; index += 1; return value
    }

    private mutating func addArc(rx rawRX: CGFloat, ry rawRY: CGFloat, rotation: CGFloat, large: Bool, sweep: Bool, end: CGPoint) throws {
        guard end != point else { return }
        var rx = abs(rawRX), ry = abs(rawRY)
        guard rx > 0, ry > 0 else { try reserveElements(1); path.addLine(to: end); return }
        let phi = rotation.truncatingRemainder(dividingBy: 360) * .pi / 180
        let c = cos(phi), s = sin(phi)
        let dx = (point.x - end.x) / 2, dy = (point.y - end.y) / 2
        let x = c * dx + s * dy, y = -s * dx + c * dy
        let scale = x * x / (rx * rx) + y * y / (ry * ry)
        guard scale.isFinite else { try reserveElements(1); path.addLine(to: end); return }
        if scale > 1 { rx *= sqrt(scale); ry *= sqrt(scale) }
        let numerator = max(0, rx * rx * ry * ry - rx * rx * y * y - ry * ry * x * x)
        let denominator = rx * rx * y * y + ry * ry * x * x
        guard denominator > 0, denominator.isFinite else { try reserveElements(1); path.addLine(to: end); return }
        let coefficient = (large == sweep ? -1.0 : 1.0) * sqrt(numerator / denominator)
        let cx = coefficient * rx * y / ry, cy = -coefficient * ry * x / rx
        let center = CGPoint(x: c * cx - s * cy + (point.x + end.x) / 2,
                             y: s * cx + c * cy + (point.y + end.y) / 2)
        let theta = atan2((y - cy) / ry, (x - cx) / rx)
        var delta = atan2((-y - cy) / ry, (-x - cx) / rx) - theta
        if sweep && delta < 0 { delta += 2 * .pi }
        if !sweep && delta > 0 { delta -= 2 * .pi }
        let count = max(1, Int(ceil(abs(delta) / (.pi / 2))))
        try reserveElements(count)
        let step = delta / CGFloat(count)
        func position(_ angle: CGFloat) -> CGPoint {
            CGPoint(x: center.x + c * rx * cos(angle) - s * ry * sin(angle),
                    y: center.y + s * rx * cos(angle) + c * ry * sin(angle))
        }
        func tangent(_ angle: CGFloat) -> CGPoint {
            CGPoint(x: -c * rx * sin(angle) - s * ry * cos(angle),
                    y: -s * rx * sin(angle) + c * ry * cos(angle))
        }
        for segment in 0..<count {
            let a = theta + CGFloat(segment) * step, b = a + step
            let k = 4 / 3 * tan(step / 4), p0 = position(a), p1 = position(b), t0 = tangent(a), t1 = tangent(b)
            path.addCurve(to: segment == count - 1 ? end : p1,
                          control1: CGPoint(x: p0.x + k * t0.x, y: p0.y + k * t0.y),
                          control2: CGPoint(x: p1.x - k * t1.x, y: p1.y - k * t1.y))
        }
    }
}
