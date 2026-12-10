//
//  Documentation.swift
//  SwiftMCP
//
//  Created by Oliver Drobnik on 10.03.25.
//

import Foundation

struct Documentation {
    /// The function's initial (multi‑line) description.
    let description: String
    /// A dictionary mapping parameter names to their descriptions.
    let parameters: [String: String]
    /// The returns section of the documentation, if present.
    let returns: String?
    /// The instructions section of the documentation (`- Instructions:`), if present.
    let instructions: String?

    init(from text: String) {
        let cleanedLines = Self.cleanDocumentationLines(from: text)
        let parsed = Self.parseSections(from: cleanedLines)

        self.description = Self.combineLines(parsed.descriptionLines)
        self.parameters = parsed.parameters
        let returnsDescription = Self.combineLines(parsed.returnsLines)
        self.returns = returnsDescription.isEmpty ? nil : returnsDescription
        let instructionsDescription = Self.combineLines(parsed.instructionsLines)
        self.instructions = instructionsDescription.isEmpty ? nil : instructionsDescription
    }

    // MARK: - Section parsing

    /// Walks the cleaned lines and populates the description, parameters, and
    /// returns sections.
    private static func parseSections(from cleanedLines: [CleanedLine]) -> ParsedDocumentation {
        var result = ParsedDocumentation()
        let state = ParsingState()

        for cleanedLine in cleanedLines {
            let line = cleanedLine.text
            if line.hasPrefix("-") {
                handleDashLine(line, indent: cleanedLine.indent, state: state, result: &result)
            } else if state.inParametersSection && line.hasPrefix("  ") {
                handleIndentedParameterLine(line, state: state, result: &result)
            } else {
                handleContinuationLine(line, state: state, result: &result)
            }
        }

        flushCurrentParameter(state: state, result: &result)
        return result
    }

    private static func handleDashLine(
        _ line: String,
        indent: Int,
        state: ParsingState,
        result: inout ParsedDocumentation
    ) {
        // A row indented below "- Parameters:" is always a parameter, even
        // when its name collides with a section keyword such as
        // "instructions" or "returns".
        if state.inParametersSection,
           let headerIndent = state.parametersHeaderIndent,
           indent > headerIndent,
           let param = parseSimpleParameterLine(from: line) {
            flushCurrentParameter(state: state, result: &result)
            state.currentParameterName = param.name
            state.currentParameterLines = [param.description]
            return
        }

        if handleSectionHeaderLine(line, indent: indent, state: state, result: &result) {
            return
        }

        if let param = parseParameterLine(from: line) {
            flushCurrentParameter(state: state, result: &result)
            state.inReturnsSection = false
            state.inInstructionsSection = false
            state.inParametersSection = false
            state.inOtherSection = false
            state.currentParameterName = param.name
            state.currentParameterLines = [param.description]
            return
        }

        if state.inParametersSection, let param = parseSimpleParameterLine(from: line) {
            flushCurrentParameter(state: state, result: &result)
            state.currentParameterName = param.name
            state.currentParameterLines = [param.description]
            return
        }

        // An unrecognized dash-prefixed line while Instructions is active is a
        // nested step (e.g. "- Instructions:" followed by "  - Ask before
        // deleting") rather than the start of a new section — cleaning strips
        // its indentation, so by this point it looks like any other dash
        // line. Keep collecting it as instructions content instead of
        // truncating the section.
        if state.inInstructionsSection {
            result.instructionsLines.append(line)
            return
        }

        // Any other dash-prefixed line is a section we don't handle.
        flushCurrentParameter(state: state, result: &result)
        state.inReturnsSection = false
        state.inInstructionsSection = false
        state.inParametersSection = false
        state.inOtherSection = true
    }

    /// Recognizes the "- Parameters:", "- Returns:", and "- Instructions:"
    /// section headers, updating `state` and seeding the section's first
    /// line. Returns `true` when `line` was one of these headers.
    private static func handleSectionHeaderLine(
        _ line: String,
        indent: Int,
        state: ParsingState,
        result: inout ParsedDocumentation
    ) -> Bool {
        let lowered = line.lowercased()

        if lowered.hasPrefix("- parameters:") {
            flushCurrentParameter(state: state, result: &result)
            state.inReturnsSection = false
            state.inInstructionsSection = false
            state.inParametersSection = true
            state.parametersHeaderIndent = indent
            state.inOtherSection = false
            return true
        }

        if lowered.hasPrefix("- returns:") {
            flushCurrentParameter(state: state, result: &result)
            state.inParametersSection = false
            state.inInstructionsSection = false
            state.inOtherSection = false
            let returnsDescription = line.dropFirst("- Returns:".count).trimmingCharacters(in: .whitespaces)
            result.returnsLines = [returnsDescription]
            state.inReturnsSection = true
            return true
        }

        if lowered.hasPrefix("- instructions:") {
            flushCurrentParameter(state: state, result: &result)
            state.inParametersSection = false
            state.inReturnsSection = false
            state.inOtherSection = false
            let instructionsDescription = line.dropFirst("- Instructions:".count).trimmingCharacters(in: .whitespaces)
            result.instructionsLines = [instructionsDescription]
            state.inInstructionsSection = true
            return true
        }

        return false
    }

    private static func handleIndentedParameterLine(
        _ line: String,
        state: ParsingState,
        result: inout ParsedDocumentation
    ) {
        let trimmedLine = line.trimmingCharacters(in: .whitespaces)
        if trimmedLine.hasPrefix("-") {
            if let param = parseSimpleParameterLine(from: trimmedLine) {
                flushCurrentParameter(state: state, result: &result)
                state.currentParameterName = param.name
                state.currentParameterLines = [param.description]
            }
        } else if state.currentParameterName != nil {
            state.currentParameterLines.append(trimmedLine)
        }
    }

    private static func handleContinuationLine(
        _ line: String,
        state: ParsingState,
        result: inout ParsedDocumentation
    ) {
        if state.currentParameterName != nil {
            let trimmedLine = line.trimmingCharacters(in: .whitespaces)
            if !trimmedLine.isEmpty {
                state.currentParameterLines.append(trimmedLine)
            }
        } else if state.inReturnsSection && !state.inOtherSection {
            result.returnsLines.append(line)
        } else if state.inInstructionsSection && !state.inOtherSection {
            result.instructionsLines.append(line)
        } else if !state.inParametersSection && !state.inOtherSection {
            result.descriptionLines.append(line)
        }
    }

    private static func flushCurrentParameter(
        state: ParsingState,
        result: inout ParsedDocumentation
    ) {
        if let paramName = state.currentParameterName {
            let fullDescription = state.currentParameterLines
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            result.parameters[paramName] = fullDescription
        }
        state.currentParameterName = nil
        state.currentParameterLines = []
    }

    private static func parseSimpleParameterLine(from line: String) -> (name: String, description: String)? {
        guard line.hasPrefix("-") else { return nil }
        let trimmedLine = line.trimmingCharacters(in: .whitespaces)
        guard let colonIndex = trimmedLine.firstIndex(of: ":") else { return nil }
        let nameStart = trimmedLine.index(trimmedLine.startIndex, offsetBy: 1)
        let name = trimmedLine[nameStart..<colonIndex].trimmingCharacters(in: .whitespaces)
        let afterColon = trimmedLine[trimmedLine.index(after: colonIndex)...]
        let description = afterColon.trimmingCharacters(in: .whitespaces)
        return (name: name, description: description)
    }

    // MARK: - Combining

    /// Joins a list of lines into a single string, collapsing consecutive
    /// empty lines into paragraph breaks.
    private static func combineLines(_ lines: [String]) -> String {
        var combined = ""
        var previousLineWasEmpty = false
        for line in lines {
            if line.isEmpty {
                if !previousLineWasEmpty {
                    combined += "\n\n"
                }
            } else {
                if !combined.isEmpty && !previousLineWasEmpty {
                    combined += " "
                }
                combined += line
            }
            previousLineWasEmpty = line.isEmpty
        }
        return combined.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private struct ParsedDocumentation {
    var descriptionLines: [String] = []
    var parameters: [String: String] = [:]
    var returnsLines: [String] = []
    var instructionsLines: [String] = []
}

private final class ParsingState {
    var currentParameterName: String?
    var currentParameterLines: [String] = []
    var inReturnsSection = false
    var inInstructionsSection = false
    var inParametersSection = false
    /// Content indentation of the active "- Parameters:" header.
    var parametersHeaderIndent: Int?
    var inOtherSection = false
}

/// Helper that checks if a line defines a parameter and, if so, extracts its name and description.
/// Expected format: "- Parameter <name>: <description>"
private func parseParameterLine(from line: String) -> (name: String, description: String)? {
    // Check case-insensitively if the line starts with "- Parameter"
    if line.lowercased().hasPrefix("- parameter") {
        // Remove the prefix.
        let startIndex = line.index(line.startIndex, offsetBy: "- Parameter".count)
        let remainder = line[startIndex...].trimmingCharacters(in: .whitespaces)

        // Expect a colon separating the parameter name from its description.
        if let colonIndex = remainder.firstIndex(of: ":") {
            let name = remainder[..<colonIndex].trimmingCharacters(in: .whitespaces)
            let description = remainder[remainder.index(after: colonIndex)...].trimmingCharacters(in: .whitespaces)
            return (name: name, description: description)
        }
    }
    return nil
}
