//
//  Documentation+LineCleaning.swift
//  SwiftMCP
//

import Foundation

// MARK: - Line cleaning

extension Documentation {
    /// Removes comment markers and extra whitespace from each line, leaving
    /// only the textual content of the documentation.
    static func cleanDocumentationLines(from text: String) -> [CleanedLine] {
        let lines = text.components(separatedBy: .newlines)
        var cleanedLines = [CleanedLine]()
        var previousLineWasEmpty = false
        var inDocumentationBlock = false

        for var line in lines {
            let indent = contentIndent(of: line)
            line = line.trimmingCharacters(in: .whitespaces)

            if line.isEmpty && !inDocumentationBlock {
                continue
            }

            let cleanResult = cleanLine(line, inDocumentationBlock: &inDocumentationBlock)
            guard cleanResult.shouldProcess else { continue }
            line = cleanResult.line

            if inDocumentationBlock && line.hasPrefix("*") {
                line = line.dropFirst().trimmingCharacters(in: .whitespaces)
            }

            line = line.removingUnprintableCharacters

            // For single-line documentation blocks with parameters, split into multiple lines
            if cleanResult.isDocumentationLine && line.contains(" - Parameter ") {
                if appendSplitParameters(line: line, into: &cleanedLines) {
                    continue
                }
            }

            if line.isEmpty {
                if !previousLineWasEmpty {
                    cleanedLines.append(CleanedLine(text: line, indent: indent))
                }
            } else {
                cleanedLines.append(CleanedLine(text: line, indent: indent))
            }
            previousLineWasEmpty = line.isEmpty

            if line.hasSuffix("*/") {
                inDocumentationBlock = false
            }
        }

        return cleanedLines
    }

    /// Measures the indentation of a line's documentation content, i.e. the
    /// whitespace after the `///` or `*` comment marker (or the raw leading
    /// whitespace inside a `/** */` block without markers). Cleaning trims
    /// this away, but it is what tells a nested `- Parameters:` row apart
    /// from a top-level section header.
    private static func contentIndent(of raw: String) -> Int {
        let trimmed = raw.drop { $0 == " " || $0 == "\t" }
        let content: Substring
        if trimmed.hasPrefix("///") || trimmed.hasPrefix("/**") {
            content = trimmed.dropFirst(3)
        } else if trimmed.hasPrefix("*") && !trimmed.hasPrefix("*/") {
            content = trimmed.dropFirst()
        } else {
            content = raw[...]
        }
        return content.prefix { $0 == " " || $0 == "\t" }.count
    }

    /// Strips comment markers (`///`, `/**`, `*/`) from a single line, updating
    /// the multi-line block flag as appropriate.
    private static func cleanLine(_ raw: String, inDocumentationBlock: inout Bool) -> CleanLineResult {
        var line = raw
        if line.hasPrefix("/**") {
            inDocumentationBlock = true
            line = line.replacingOccurrences(of: "/**", with: "")
            if line.hasSuffix("*/") {
                line = String(line.dropLast(2)).trimmingCharacters(in: .whitespaces)
            }
            return CleanLineResult(line: line, shouldProcess: true, isDocumentationLine: true)
        }
        if line.hasSuffix("*/") {
            line = String(line.dropLast(2)).trimmingCharacters(in: .whitespaces)
            let wasInBlock = inDocumentationBlock
            inDocumentationBlock = false
            return CleanLineResult(line: line, shouldProcess: wasInBlock, isDocumentationLine: wasInBlock)
        }
        if line.hasPrefix("///") {
            line = line.dropFirst(3).trimmingCharacters(in: .whitespaces)
            return CleanLineResult(line: line, shouldProcess: true, isDocumentationLine: true)
        }
        return CleanLineResult(
            line: line,
            shouldProcess: inDocumentationBlock,
            isDocumentationLine: inDocumentationBlock
        )
    }

    /// Splits a single-line block that contains multiple inline `- Parameter`
    /// entries into separate lines. Returns true if a split occurred and the
    /// caller should skip default appending.
    private static func appendSplitParameters(line: String, into cleanedLines: inout [CleanedLine]) -> Bool {
        let parts = line.components(separatedBy: " - Parameter ")
        guard parts.count > 1 else { return false }
        cleanedLines.append(CleanedLine(text: parts[0].trimmingCharacters(in: .whitespaces), indent: 0))
        for paramPart in parts.dropFirst() {
            let paramLine = "- Parameter " + paramPart.trimmingCharacters(in: .whitespaces)
            cleanedLines.append(CleanedLine(text: paramLine, indent: 0))
        }
        return true
    }
}

struct CleanedLine {
    var text: String
    /// Indentation of the content after the comment marker, before cleaning.
    var indent: Int
}

private struct CleanLineResult {
    var line: String
    var shouldProcess: Bool
    var isDocumentationLine: Bool
}
