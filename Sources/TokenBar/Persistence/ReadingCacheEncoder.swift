import Foundation

/// Reuses stable trend JSON while retaining the existing single-file atomic format.
final class ReadingCacheEncoder {
    private struct TrendJSON {
        let value: QuotaUsageTrend
        let data: Data
    }
    private var trends: [String: [TrendJSON?]] = [:]
    private(set) var trendEncodeCount = 0

    func encode(_ values: [String: ReadingCache], schemaVersion: Int?, encoder: JSONEncoder) throws -> Data {
        var nextTrends: [String: [TrendJSON?]] = [:]
        var entries: [Data] = []
        for key in values.keys.sorted() {
            var record = values[key]!
            var readingJSON: Data?
            if var reading = record.reading {
                var windows: [Data] = []
                var cached: [TrendJSON?] = []
                for (index, var window) in reading.windows.enumerated() {
                    let trend = window.usageTrend
                    window.usageTrend = nil
                    var data = try encoder.encode(window)
                    if let trend {
                        let previous = trends[key].flatMap { index < $0.count ? $0[index] : nil }
                        let encoded: TrendJSON
                        if let previous, previous.value == trend { encoded = previous }
                        else {
                            encoded = TrendJSON(value: trend, data: try encoder.encode(trend))
                            trendEncodeCount += 1
                        }
                        cached.append(encoded)
                        data = adding("usageTrend", value: encoded.data, to: data)
                    } else { cached.append(nil) }
                    windows.append(data)
                }
                nextTrends[key] = cached
                reading.windows = []
                var data = try encoder.encode(reading)
                let emptyWindows = Data("\"windows\":[]".utf8)
                guard let range = data.range(of: emptyWindows) else { throw PersistenceError.invalidFile }
                data.replaceSubrange(range, with: Data("\"windows\":".utf8) + array(windows))
                readingJSON = data
                record.reading = nil
            }
            var data = try encoder.encode(record)
            if let readingJSON { data = adding("reading", value: readingJSON, to: data) }
            var entry = try encoder.encode(key)
            entry.append(58)
            entry.append(data)
            entries.append(entry)
        }
        var result = joined(entries, open: 123, close: 125)
        if let schemaVersion {
            var envelope = Data("{\"schemaVersion\":\(schemaVersion),\"value\":".utf8)
            envelope.append(result); envelope.append(125)
            result = envelope
        }
        trends = nextTrends
        return result
    }

    private func array(_ values: [Data]) -> Data { joined(values, open: 91, close: 93) }

    private func joined(_ values: [Data], open: UInt8, close: UInt8) -> Data {
        var data = Data([open])
        for (index, value) in values.enumerated() {
            if index > 0 { data.append(44) }
            data.append(value)
        }
        data.append(close)
        return data
    }

    private func adding(_ key: String, value: Data, to object: Data) -> Data {
        var result = object
        if key == "reading", let range = result.range(of: Data("\"sourceSignature\":".utf8), options: .backwards) {
            var field = Data("\"reading\":".utf8)
            field.append(value); field.append(44)
            result.insert(contentsOf: field, at: range.lowerBound)
            return result
        }
        result.removeLast()
        if result.count > 1 { result.append(44) }
        result.append(contentsOf: ("\"" + key + "\":").utf8)
        result.append(value); result.append(125)
        return result
    }
}

