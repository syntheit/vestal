import Foundation

/// The `toggleHabit` action: marks a day of one habit done in a habits file
/// (`{"habits": [{"name", "days": ["2026-10-01", ...]}]}`), or clears it. It
/// edits the text, and only that habit's list of days: the file may be
/// anyone's to write, and keeps its order and layout.
enum HabitsFile {
    static func mark(_ name: String, on date: String, done: Bool, path: String) throws {
        guard date.utf8.count == 10, CivilDate.iso8601(date) != nil else {
            throw FileEdit.Failure("\"\(date)\" is not a date like 2026-10-01")
        }
        try FileEdit.edit(path) { data in
            do { return try marked(data, name, on: date, done: done) } catch let error as JSONParseError {
                throw FileEdit.Failure("\((path as NSString).lastPathComponent), line \(error.line): \(error.message)")
            }
        }
    }

    /// The file with that day marked or cleared; nil when it already is.
    static func marked(_ data: Data, _ name: String, on date: String, done: Bool) throws -> Data? {
        var parser = JSONTextParser<AnyJSON>([UInt8](data))
        parser.offsets = [:]
        let habits = try parser.parseDocument().objectValue?["habits"]?.arrayValue ?? []
        let named = habits.indices.filter { habits[$0].objectValue?["name"] == .string(name) }
        guard let index = named.first, named.count == 1 else {
            throw FileEdit.Failure("\(named.isEmpty ? "no habit is" : "\(named.count) habits are") named \"\(name)\"")
        }
        func start(_ pointer: String) -> Int { parser.offsets?["/habits/\(index)/\(pointer)"] ?? 0 }
        func end(_ start: Int) throws -> Int {
            var value = parser
            value.pos = start
            _ = try value.parseValue(at: nil)
            return value.pos
        }
        /// Where the value of the member `key` starts.
        func member(_ key: String) throws -> Int {
            var value = parser
            value.pos = start(key)
            _ = try value.parseString()
            value.skipWhitespace()
            value.pos += 1  // the colon
            value.skipWhitespace()
            return value.pos
        }

        let bytes = parser.bytes, quoted = AnyJSON.string(date).canonicalText()
        func replacing(_ range: Range<Int>, with text: String) -> Data { Data(bytes[..<range.lowerBound] + Array(text.utf8) + bytes[range.upperBound...]) }
        guard let written = habits[index].objectValue?["days"] else {
            let place = try end(member("name"))
            return done ? replacing(place..<place, with: ", \"days\": [\(quoted)]") : nil
        }
        guard let days = written.arrayValue else { throw FileEdit.Failure("the days of \"\(name)\" are not a list") }
        let starts = days.indices.map { start("days/\($0)") }

        if done {
            if days.contains(.string(date)) { return nil }
            guard let last = starts.last else {
                let place = try member("days") + 1
                return replacing(place..<place, with: quoted)
            }
            // Set apart as the last one is.
            let space = bytes[..<last].reversed().prefix { [0x20, 0x09, 0x0A, 0x0D].contains($0) }.reversed()
            let place = try end(last)
            return replacing(place..<place, with: "," + (space.isEmpty && days.count == 1 ? " " : String(decoding: space, as: UTF8.self)) + quoted)
        }
        guard let day = days.lastIndex(of: .string(date)) else { return nil }
        let cut = try day > 0 ? end(starts[day - 1])..<end(starts[day]) : starts[0]..<(days.count > 1 ? starts[1] : end(starts[0]))
        let cleared = replacing(cut, with: "")
        // It may be there twice.
        return try marked(cleared, name, on: date, done: false) ?? cleared
    }
}
