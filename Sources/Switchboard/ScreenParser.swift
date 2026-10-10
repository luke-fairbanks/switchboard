import Foundation

/// Reads an agent's terminal screen to tell whether it's working, waiting on a choice, or idle.
enum ScreenParser {
    struct Result: Equatable {
        var state: AgentState
        var question: AgentQuestion?
    }

    /// Shown in the status line of Claude Code and Codex while a turn is running.
    static let workingMarkers = ["esc to interrupt", "to interrupt)", "ctrl+c to interrupt"]

    private static let optionPattern = try! NSRegularExpression(
        pattern: #"^\s*([❯›>▶→●])?\s*(\d{1,2})[.)]\s+(\S.*?)\s*$"#)

    static func parse(_ screen: String) -> Result {
        var lines = screen.components(separatedBy: "\n").map(stripFrame)
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
        let tail = Array(lines.suffix(40))

        if let question = findMenu(tail) { return Result(state: .needsYou, question: question) }

        let status = tail.suffix(15).joined(separator: "\n").lowercased()
        if workingMarkers.contains(where: status.contains) { return Result(state: .working, question: nil) }
        return Result(state: .idle, question: nil)
    }

    /// Removes box-drawing borders that TUIs draw around dialogs.
    static func stripFrame(_ line: String) -> String {
        let frame = CharacterSet(charactersIn: "│┃║|")
        return line.trimmingCharacters(in: .whitespaces)
            .trimmingCharacters(in: frame)
            .replacingOccurrences(of: "\u{00a0}", with: " ")
    }

    private struct OptionLine {
        let index: Int
        let number: Int
        let label: String
        let selected: Bool
    }

    /// A selection menu is a run of options numbered 1, 2, 3… near the bottom of the screen,
    /// with one marked by a cursor such as ❯ or ›.
    private static func findMenu(_ lines: [String]) -> AgentQuestion? {
        var groups: [[OptionLine]] = []
        var current: [OptionLine] = []

        for (i, line) in lines.enumerated() {
            let range = NSRange(line.startIndex..., in: line)
            if let m = optionPattern.firstMatch(in: line, range: range),
               let numRange = Range(m.range(at: 2), in: line),
               let labelRange = Range(m.range(at: 3), in: line),
               let number = Int(line[numRange]) {
                let option = OptionLine(index: i, number: number, label: String(line[labelRange]),
                                        selected: m.range(at: 1).location != NSNotFound)
                if let prev = current.last, number == prev.number + 1, i - prev.index <= 4 {
                    current.append(option)
                } else {
                    if current.count >= 2 { groups.append(current) }
                    current = number == 1 ? [option] : []
                }
            }
        }
        if current.count >= 2 { groups.append(current) }

        guard let menu = groups.last(where: { $0.contains(where: \.selected) }),
              let lastIndex = menu.last?.index, lastIndex >= lines.count - 8 else { return nil }
        // A live menu is the last thing on screen. A prompt or status line below it means
        // the menu was already answered and is just scrollback.
        for line in lines[(lastIndex + 1)...] {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t == ">" || t == "❯" || t == "›" { return nil }
            if workingMarkers.contains(where: t.lowercased().contains) { return nil }
        }

        // Description lines sit between options; attach them as detail text.
        var options: [AnswerOption] = []
        for (n, option) in menu.enumerated() {
            let nextIndex = n + 1 < menu.count ? menu[n + 1].index : min(lines.count, option.index + 2)
            let detail = lines[(option.index + 1)..<max(option.index + 1, nextIndex)]
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && !isChrome($0) }
                .joined(separator: " ")
            options.append(AnswerOption(number: option.number, label: clean(option.label),
                                        detail: detail.isEmpty ? nil : String(detail.prefix(160))))
        }
        return AgentQuestion(text: questionText(above: menu[0].index, in: lines), options: options)
    }

    private static func questionText(above index: Int, in lines: [String]) -> String {
        let start = max(0, index - 8)
        let candidates = lines[start..<index]
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !isChrome($0) }
        if let asked = candidates.last(where: { $0.hasSuffix("?") }) { return clean(asked) }
        return candidates.last.map(clean) ?? "Choose an option"
    }

    /// Lines made only of borders, rules or key hints.
    private static func isChrome(_ line: String) -> Bool {
        let rule = CharacterSet(charactersIn: "─━═╭╮╰╯┌┐└┘├┤┬┴┼-_=·• ")
        if line.unicodeScalars.allSatisfy(rule.contains) { return true }
        let lower = line.lowercased()
        return lower.hasPrefix("esc to") || lower.contains("enter to select") || lower.contains("↑/↓")
    }

    private static func clean(_ s: String) -> String {
        String(s.trimmingCharacters(in: .whitespaces).prefix(200))
    }
}
