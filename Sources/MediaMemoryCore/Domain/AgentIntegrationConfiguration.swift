import Foundation

/// 对 Codex 配置作保留原文的局部修改。只解释表名与字符串/数组边界，
/// 不重写其他配置；不能安全局部编辑的 inline/dotted 服务器声明明确拒绝。
public enum AgentIntegrationConfiguration {
    public static func containsCodexServer(in text: String, name: String) throws -> Bool {
        try sections(in: text, name: name).contains { $0.managed }
    }

    public static func updatingCodexServer(
        in text: String,
        name: String,
        command: String?
    ) throws -> String {
        let sections = try sections(in: text, name: name)
        let lines = text.components(separatedBy: "\n")
        var output = ""
        for section in sections where !section.managed && !section.lines.isEmpty {
            output += lines[section.lines].joined(separator: "\n")
            if section.lines.upperBound < lines.count { output += "\n" }
        }
        if let command {
            if !output.isEmpty && !output.hasSuffix("\n") { output += "\n" }
            output += "[mcp_servers.\(try quotedString(name))]\n"
            output += "command = \(try quotedString(command))\n"
        }
        return output
    }

    private static func quotedString(_ value: String) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    private struct Section {
        let lines: Range<Int>
        let managed: Bool
    }

    private static func sections(in text: String, name: String) throws -> [Section] {
        let target = ["mcp_servers", name]
        let lines = text.components(separatedBy: "\n")
        var scanner = ValueScanner()
        var path: [String] = []
        var start = 0
        var output: [Section] = []
        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if scanner.isComplete, trimmed.hasPrefix("[") {
                let header = try tablePath(trimmed)
                if header.isArray && header.path == ["mcp_servers"] {
                    throw ConfigurationError.unsupportedServerDeclaration
                }
                output.append(Section(lines: start..<index, managed: path.starts(with: target)))
                start = index
                path = header.path
                continue
            }
            if scanner.isComplete, !trimmed.isEmpty, !trimmed.hasPrefix("#") {
                let keys = try assignmentPath(trimmed)
                let fullPath = path + keys
                // Inline tables are closed by TOML: appending a section could
                // redeclare them. Refuse without changing any bytes.
                if !path.starts(with: target),
                   fullPath == ["mcp_servers"] || fullPath.starts(with: target) {
                    throw ConfigurationError.unsupportedServerDeclaration
                }
            }
            try scanner.consume(line)
        }
        guard scanner.isComplete else { throw ConfigurationError.unrecognizedTOML }
        output.append(Section(lines: start..<lines.count, managed: path.starts(with: target)))
        return output
    }

    private static func tablePath(_ line: String) throws -> (path: [String], isArray: Bool) {
        let chars = Array(line)
        let isArray = line.hasPrefix("[[")
        let begin = isArray ? 2 : 1
        var quote: Character?
        var escaped = false
        var end: Int?
        for index in begin..<chars.count {
            let c = chars[index]
            if escaped { escaped = false; continue }
            if let current = quote {
                if current == "\"", c == "\\" { escaped = true }
                else if c == current { quote = nil }
            } else if c == "\"" || c == "'" {
                quote = c
            } else if c == "]" {
                end = index
                break
            }
        }
        guard let end else { throw ConfigurationError.unrecognizedTOML }
        let suffixStart = end + (isArray ? 2 : 1)
        guard suffixStart <= chars.count,
              !isArray || chars[end + 1] == "]" else {
            throw ConfigurationError.unrecognizedTOML
        }
        let suffix = String(chars[suffixStart...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard suffix.isEmpty || suffix.hasPrefix("#") else { throw ConfigurationError.unrecognizedTOML }
        return (try keyPath(String(chars[begin..<end])), isArray)
    }

    private static func assignmentPath(_ line: String) throws -> [String] {
        let chars = Array(line)
        var quote: Character?
        var escaped = false
        for (index, c) in chars.enumerated() {
            if escaped { escaped = false; continue }
            if let current = quote {
                if current == "\"", c == "\\" { escaped = true }
                else if c == current { quote = nil }
            } else if c == "\"" || c == "'" {
                quote = c
            } else if c == "=" {
                return try keyPath(String(chars[..<index]))
            } else if c == "#" {
                break
            }
        }
        throw ConfigurationError.unrecognizedTOML
    }

    private static func keyPath(_ text: String) throws -> [String] {
        let chars = Array(text)
        var index = 0
        var keys: [String] = []
        func skipSpace() {
            while index < chars.count && (chars[index] == " " || chars[index] == "\t") { index += 1 }
        }
        while true {
            skipSpace()
            guard index < chars.count else { throw ConfigurationError.unrecognizedTOML }
            var key = ""
            if chars[index] == "\"" || chars[index] == "'" {
                let quote = chars[index]
                index += 1
                var closed = false
                while index < chars.count {
                    let c = chars[index]
                    index += 1
                    if c == quote { closed = true; break }
                    if c == "\\" && quote == "\"" {
                        guard index < chars.count else { throw ConfigurationError.unrecognizedTOML }
                        let escape = chars[index]
                        index += 1
                        let replacements: [Character: String] = [
                            "b": "\u{8}", "t": "\t", "n": "\n", "f": "\u{c}", "r": "\r", "\"": "\"", "\\": "\\"
                        ]
                        if let replacement = replacements[escape] {
                            key += replacement
                        } else if escape == "u" || escape == "U" {
                            let length = escape == "u" ? 4 : 8
                            guard index + length <= chars.count,
                                  let raw = UInt32(String(chars[index..<(index + length)]), radix: 16),
                                  let scalar = UnicodeScalar(raw) else { throw ConfigurationError.unrecognizedTOML }
                            key.unicodeScalars.append(scalar)
                            index += length
                        } else { throw ConfigurationError.unrecognizedTOML }
                    } else {
                        key.append(c)
                    }
                }
                guard closed else { throw ConfigurationError.unrecognizedTOML }
            } else {
                while index < chars.count,
                      chars[index].isASCII,
                      chars[index].isLetter || chars[index].isNumber || chars[index] == "_" || chars[index] == "-" {
                    key.append(chars[index])
                    index += 1
                }
                guard !key.isEmpty else { throw ConfigurationError.unrecognizedTOML }
            }
            keys.append(key)
            skipSpace()
            if index == chars.count { return keys }
            guard chars[index] == "." else { throw ConfigurationError.unrecognizedTOML }
            index += 1
        }
    }

    /// Lexical state prevents fake headers inside multiline strings/arrays from
    /// becoming edit boundaries. This deliberately is not a general TOML parser.
    private struct ValueScanner {
        var quote: Character?
        var multiline = false
        var brackets: [Character] = []
        var isComplete: Bool { quote == nil && brackets.isEmpty }

        mutating func consume(_ line: String) throws {
            let chars = Array(line)
            var index = 0
            while index < chars.count {
                let c = chars[index]
                if let current = quote {
                    if current == "\"" && c == "\\" {
                        index += 2
                        continue
                    }
                    if c == current {
                        if !multiline {
                            quote = nil
                        } else {
                            var end = index
                            while end < chars.count && chars[end] == current { end += 1 }
                            if end - index >= 3 {
                                guard end - index <= 5 else { throw ConfigurationError.unrecognizedTOML }
                                quote = nil
                                multiline = false
                            }
                            index = end
                            continue
                        }
                    }
                } else if c == "#" {
                    break
                } else if c == "\"" || c == "'" {
                    quote = c
                    multiline = index + 2 < chars.count && chars[index + 1] == c && chars[index + 2] == c
                    if multiline { index += 2 }
                } else if c == "[" || c == "{" {
                    brackets.append(c)
                } else if c == "]" || c == "}" {
                    guard brackets.popLast() == (c == "]" ? "[" : "{") else {
                        throw ConfigurationError.unrecognizedTOML
                    }
                }
                index += 1
            }
            if quote != nil && !multiline { throw ConfigurationError.unrecognizedTOML }
        }
    }

    public enum ConfigurationError: LocalizedError {
        case unrecognizedTOML
        case unsupportedServerDeclaration

        public var errorDescription: String? {
            switch self {
            case .unrecognizedTOML:
                "无法安全识别 TOML 配置边界，未写入配置。请检查原文件或手动接入。"
            case .unsupportedServerDeclaration:
                "MCP 服务器使用了 inline table 或 dotted key 声明，未写入配置。请先改为独立的 [mcp_servers.服务器名] 表，或手动接入。"
            }
        }
    }
}
