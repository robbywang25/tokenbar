import Foundation

final class PathReader: NSObject, XMLParserDelegate {
    var values: [String] = []
    var viewBox: [Double]?
    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes: [String: String]) {
        if elementName == "path", let data = attributes["d"] { values.append(data) }
        if elementName == "svg", let value = attributes["viewBox"] {
            viewBox = value.split(whereSeparator: { $0.isWhitespace || $0 == "," }).compactMap { Double($0) }
        }
    }
}

let arguments = CommandLine.arguments
precondition(arguments.count >= 3, "Expected output and brand SVG resources")
var entries: [String] = []
var viewBoxes: [String] = []
let encoder = JSONEncoder()
encoder.outputFormatting = .withoutEscapingSlashes
func literal(_ value: String) throws -> String { String(decoding: try encoder.encode(value), as: UTF8.self) }
for name in arguments.dropFirst(2) {
    let url = URL(fileURLWithPath: name)
    let handle = try FileHandle(forReadingFrom: url)
    let data = try handle.read(upToCount: 256 * 1_024 + 1) ?? Data()
    try handle.close()
    precondition(data.count <= 256 * 1_024, "Brand SVG is too large")
    let reader = PathReader(), parser = XMLParser(data: data)
    parser.shouldResolveExternalEntities = false
    parser.delegate = reader
    precondition(parser.parse() && reader.values.count == 1, "Expected one SVG path")
    guard let box = reader.viewBox, box.count == 4, box.allSatisfy({ $0.isFinite && abs($0) <= 1_000_000 }), box[2] > 0, box[3] > 0 else {
        preconditionFailure("Expected a valid SVG viewBox")
    }
    viewBoxes.append("        \(try literal(url.deletingPathExtension().lastPathComponent)): [" + box.map { String($0) }.joined(separator: ", ") + "]")
    entries.append("        \(try literal(url.deletingPathExtension().lastPathComponent)): \(try literal(reader.values[0]))")
}
let source = "// Generated from Resources/BrandLogos; edit the SVG sources.\n" +
    "enum BrandLogoPaths {\n    static let data: [String: String] = [\n" + entries.joined(separator: ",\n") + "\n    ]\n    static let viewBoxes: [String: [Double]] = [\n" + viewBoxes.joined(separator: ",\n") + "\n    ]\n}\n"
let output = URL(fileURLWithPath: arguments[1])
let data = Data(source.utf8)
// Avoid Foundation's item-replacement directory lookup, which can stall on mounts.
// Leave identical output untouched so subsequent builds do not recompile it.
if (try? Data(contentsOf: output)) != data {
    try data.write(to: output)
}
