import Foundation

struct DiffPatchLine: Equatable {
    enum Kind: Equatable {
        /// `@@ -1,3 +1,4 @@` hunk 起始行;原文(含尾部函数上下文)整体在 `text` 里展示。
        case hunkHeader
        case added
        case removed
        case context
        /// `\ No newline at end of file` 之类的说明行。
        case note
    }

    let kind: Kind
    /// 原始行文本(含 `+`/`-`/空格前缀)。
    let text: String
    let oldLineNumber: Int?
    let newLineNumber: Int?
}

/// 跳过首个 hunk 之前的 `diff --git` / `index` / 模式与重命名声明等元数据行,
/// 根据 `@@` hunk 头维护两侧行号计数。
enum DiffPatchLineParser {
    /// 只可能出现在首个 `@@` 之前的 diff 头行前缀(git 的元数据区)。
    /// 漏掉一类(如 `new file mode`、`similarity index`)会让这行落入上下文分支,带着 0/0 行号被渲染成一行内容。
    static let headerMetadataPrefixes: [String] = [
        "diff --git ",
        "index ",
        "--- ",
        "+++ ",
        "old mode ",
        "new mode ",
        "new file mode ",
        "deleted file mode ",
        "similarity index ",
        "rename from ",
        "rename to ",
    ]

    private static let hunkPattern: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@(.*)$"#
    )

    static func parse(_ patch: String) -> [DiffPatchLine] {
        // `"".components(separatedBy: .newlines)` 会得到一个空串元素,先排除空 patch。
        guard patch.isEmpty == false else { return [] }
        var rawLines = patch.components(separatedBy: .newlines)
        // patch 以换行结尾时切分会多出末尾空元素;它不是内容行(git 的空上下文行至少带空格前缀),
        // 若不跳过会被当作一行空上下文,渲染出幽灵空行并污染「展示所有行」的行号推进。
        if rawLines.last?.isEmpty == true {
            rawLines.removeLast()
        }
        var lines: [DiffPatchLine] = []
        var oldLineNumber = 0
        var newLineNumber = 0
        // 是否已进入首个 hunk:元数据行只可能出现在首个 `@@` 之前。进入后,删除行内容以 `- ` 开头时
        // patch 行恰为 `--- xxx`(新增同理为 `+++ xxx`)——仍按前缀过滤会把内容行整行丢弃并使后续行号漂移。
        var hasEnteredHunk = false

        for raw in rawLines {
            if hasEnteredHunk == false {
                // 元数据行先于 +/- 前缀判断,避免 `--- a/...` 被当作删除行。
                if Self.headerMetadataPrefixes.contains(where: { raw.hasPrefix($0) }) {
                    continue
                }
            }
            if raw.hasPrefix("@@") {
                hasEnteredHunk = true
                let hunk = parseHunkHeader(raw)
                oldLineNumber = hunk.oldStart
                newLineNumber = hunk.newStart
                lines.append(DiffPatchLine(
                    kind: .hunkHeader,
                    text: raw,
                    oldLineNumber: nil,
                    newLineNumber: nil
                ))
                continue
            }
            if raw.hasPrefix("\\") {
                lines.append(DiffPatchLine(kind: .note, text: raw, oldLineNumber: nil, newLineNumber: nil))
                continue
            }
            if raw.hasPrefix("+") {
                lines.append(DiffPatchLine(
                    kind: .added,
                    text: raw,
                    oldLineNumber: nil,
                    newLineNumber: newLineNumber
                ))
                newLineNumber += 1
            } else if raw.hasPrefix("-") {
                lines.append(DiffPatchLine(
                    kind: .removed,
                    text: raw,
                    oldLineNumber: oldLineNumber,
                    newLineNumber: nil
                ))
                oldLineNumber += 1
            } else {
                // 上下文行(git 用单个空格前缀,空行为空字符串)。
                lines.append(DiffPatchLine(
                    kind: .context,
                    text: raw,
                    oldLineNumber: oldLineNumber,
                    newLineNumber: newLineNumber
                ))
                oldLineNumber += 1
                newLineNumber += 1
            }
        }
        return lines
    }

    private static func parseHunkHeader(_ line: String) -> (oldStart: Int, newStart: Int) {
        guard let pattern = hunkPattern,
              let match = pattern.firstMatch(in: line, range: NSRange(line.startIndex..., in: line))
        else {
            return (0, 0)
        }
        func group(_ index: Int) -> String? {
            guard let range = Range(match.range(at: index), in: line) else { return nil }
            return String(line[range])
        }
        return (
            Int(group(1) ?? "") ?? 0,
            Int(group(2) ?? "") ?? 0
        )
    }

    static func hunkStarts(_ line: String) -> (old: Int, new: Int)? {
        guard let pattern = hunkPattern,
              let match = pattern.firstMatch(in: line, range: NSRange(line.startIndex..., in: line))
        else { return nil }
        func group(_ index: Int) -> Int? {
            guard let range = Range(match.range(at: index), in: line) else { return nil }
            return Int(line[range])
        }
        guard let old = group(1), let new = group(2) else { return nil }
        return (old, new)
    }
}

