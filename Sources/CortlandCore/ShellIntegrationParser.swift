import Foundation

/// Extracts shell-integration escape sequences from the raw output stream:
/// OSC 133 command marks and OSC 666 agent-status reports.
public struct ShellIntegrationParser: Sendable {
    public static let agentStatusTermprop = "vte.ext.cortland.agent"

    public struct CommandMark: Equatable, Sendable {
        public let kind: String
        public let parameter: String?

        public init(kind: String, parameter: String?) {
            self.kind = kind
            self.parameter = parameter
        }
    }

    public enum Event: Equatable, Sendable {
        case commandMark(CommandMark)
        case agentStatus(String)
    }

    private var commandMarkBuffer = ""
    private var agentStatusBuffer = ""
    private var combinedBuffer = ""

    public init() {}

    private static let commandMarkRegex: NSRegularExpression? =
        try? NSRegularExpression(pattern: "\u{001B}\\]133;([A-Za-z])(?:;([^\u{001B}\u{0007}]*))?(?:\u{001B}\\\\|\u{0007})")

    private static let agentStatusRegex: NSRegularExpression? = {
        let escapedTermprop = NSRegularExpression.escapedPattern(for: agentStatusTermprop)
        let pattern = "\u{001B}\\]666;\(escapedTermprop)=([A-Za-z_-]+)(?:\u{001B}\\\\|\u{0007})"
        return try? NSRegularExpression(pattern: pattern)
    }()

    private static let combinedEventRegex: NSRegularExpression? = {
        let escapedTermprop = NSRegularExpression.escapedPattern(for: agentStatusTermprop)
        let pattern = "\u{001B}\\](?:133;([A-Za-z])(?:;([^\u{001B}\u{0007}]*))?|666;\(escapedTermprop)=([A-Za-z_-]+))(?:\u{001B}\\\\|\u{0007})"
        return try? NSRegularExpression(pattern: pattern)
    }()

    /// Consumes both OSC 133 command marks and OSC 666 agent statuses in exact
    /// stream order so `133;D` followed by `666=busy` (or vice versa) never
    /// reorders state transitions.
    public mutating func consumeEvents(from output: String) -> [Event] {
        var events: [Event] = []
        Self.consumeBufferedSequences(from: output, into: &combinedBuffer, regex: Self.combinedEventRegex) { match, buffer in
            if match.range(at: 1).location != NSNotFound,
               let kindRange = Range(match.range(at: 1), in: buffer) {
                var parameter: String?
                if match.range(at: 2).location != NSNotFound,
                   let parameterRange = Range(match.range(at: 2), in: buffer) {
                    parameter = String(buffer[parameterRange])
                }
                events.append(.commandMark(CommandMark(kind: String(buffer[kindRange]), parameter: parameter)))
            } else if match.range(at: 3).location != NSNotFound,
                      let statusRange = Range(match.range(at: 3), in: buffer) {
                events.append(.agentStatus(String(buffer[statusRange])))
            }
        }
        return events
    }

    public mutating func consumeCommandMarks(from output: String) -> [CommandMark] {
        var marks: [CommandMark] = []
        Self.consumeBufferedSequences(from: output, into: &commandMarkBuffer, regex: Self.commandMarkRegex) { match, buffer in
            guard let kindRange = Range(match.range(at: 1), in: buffer) else { return }
            var parameter: String?
            if match.range(at: 2).location != NSNotFound,
               let parameterRange = Range(match.range(at: 2), in: buffer) {
                parameter = String(buffer[parameterRange])
            }
            marks.append(CommandMark(kind: String(buffer[kindRange]), parameter: parameter))
        }
        return marks
    }

    public mutating func consumeAgentStatuses(from output: String) -> [String] {
        var statuses: [String] = []
        Self.consumeBufferedSequences(from: output, into: &agentStatusBuffer, regex: Self.agentStatusRegex) { match, buffer in
            guard let statusRange = Range(match.range(at: 1), in: buffer) else { return }
            statuses.append(String(buffer[statusRange]))
        }
        return statuses
    }

    public static func decodeCommandParameter(_ parameter: String?) -> String {
        guard let parameter, !parameter.isEmpty,
              let data = Data(base64Encoded: parameter),
              let text = String(data: data, encoding: .utf8) else { return "" }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let escByte: Character = "\u{001B}"
    private static let oscIntroducer = "\u{001B}]"
    private static let belTerminator = "\u{0007}"
    private static let stTerminator = "\u{001B}\\"
    private static let maxMarkBufferChars = 64_000

    private static func trimMarkBuffer(_ buffer: inout String) {
        if let introducer = buffer.range(of: oscIntroducer, options: .backwards) {
            let tail = buffer[introducer.lowerBound...]
            if tail.range(of: belTerminator) == nil, tail.range(of: stTerminator) == nil {
                if introducer.lowerBound != buffer.startIndex {
                    buffer = String(tail)
                }
                capMarkBuffer(&buffer)
                return
            }
        }
        buffer = buffer.last == escByte ? String(escByte) : ""
    }

    private static func capMarkBuffer(_ buffer: inout String) {
        if buffer.utf8.count > maxMarkBufferChars {
            buffer = String(buffer.suffix(maxMarkBufferChars))
        }
    }

    private static func consumeBufferedSequences(
        from output: String,
        into buffer: inout String,
        regex: NSRegularExpression?,
        handle: (_ match: NSTextCheckingResult, _ buffer: String) -> Void
    ) {
        if buffer.isEmpty,
           output.range(of: oscIntroducer) == nil,
           output.last != escByte {
            return
        }
        buffer += output

        guard let regex, buffer.range(of: oscIntroducer) != nil else {
            trimMarkBuffer(&buffer)
            return
        }

        let searchRange = NSRange(buffer.startIndex..<buffer.endIndex, in: buffer)
        let matches = regex.matches(in: buffer, range: searchRange)
        guard !matches.isEmpty else {
            trimMarkBuffer(&buffer)
            return
        }

        var consumedUpperBound = buffer.startIndex
        for match in matches {
            if let matchRange = Range(match.range, in: buffer) {
                consumedUpperBound = matchRange.upperBound
            }
            handle(match, buffer)
        }
        buffer = String(buffer[consumedUpperBound...])
        trimMarkBuffer(&buffer)
    }
}
