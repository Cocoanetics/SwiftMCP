//
//  LineFramerTests.swift
//  SwiftMCP
//
//  The synchronous line assembler the TCP server transport and the client
//  connections run inside their serialized read callbacks (#171 §4c). Ordering is what it exists for: a
//  JSON-RPC line routinely spans receive callbacks, and assembling across
//  racing tasks reordered bytes and dropped the final unterminated line.
//

import Testing
import Foundation
@testable import SwiftMCP

@Suite("LineFramer")
struct LineFramerTests {

    @Test("A line split across appends is reassembled in order")
    func splitLine() {
        let framer = LineFramer()
        framer.append(Data("{\"a\":".utf8))
        #expect(framer.extractLines().isEmpty)
        framer.append(Data("1}\n".utf8))
        #expect(framer.extractLines() == ["{\"a\":1}"])
    }

    @Test("Multiple lines in one chunk come out separately")
    func multipleLines() {
        let framer = LineFramer()
        framer.append(Data("one\ntwo\nthr".utf8))
        #expect(framer.extractLines() == ["one", "two"])
        framer.append(Data("ee\n".utf8))
        #expect(framer.extractLines() == ["three"])
    }

    @Test("The final unterminated line is returned by remainder()")
    func remainder() {
        let framer = LineFramer()
        framer.append(Data("last line without newline".utf8))
        #expect(framer.extractLines().isEmpty)
        #expect(framer.remainder() == "last line without newline")
        #expect(framer.remainder() == nil)
    }

    @Test("An empty framer has no lines and no remainder")
    func empty() {
        let framer = LineFramer()
        #expect(framer.extractLines().isEmpty)
        #expect(framer.remainder() == nil)
    }

    @Test("A newline right after an already searched prefix ends the line")
    func newlineAfterSearchedPrefix() {
        let framer = LineFramer()
        framer.append(Data("abc".utf8))
        #expect(framer.extractLines().isEmpty)
        framer.append(Data("\nxyz".utf8))
        #expect(framer.extractLines() == ["abc"])
        #expect(framer.remainder() == "xyz")
    }

    @Test("Consecutive newlines produce empty lines")
    func emptyLines() {
        let framer = LineFramer()
        framer.append(Data("a\n\nb\n".utf8))
        #expect(framer.extractLines() == ["a", "", "b"])
    }

    @Test("A line that is not valid UTF-8 is dropped")
    func invalidUTF8() {
        let framer = LineFramer()
        framer.append(Data([0xFF, 0xFE, 0x0A]) + Data("ok\n".utf8))
        #expect(framer.extractLines() == ["ok"])
    }

    /// A raw email returned as base64 is one line of tens of megabytes. Searching the whole
    /// buffer again for each chunk made this quadratic: 32 MB in 64 KB chunks meant scanning
    /// about 8 GB, minutes instead of milliseconds.
    @Test("A 32 MB line arriving in 64 KB chunks is assembled in linear time")
    func largeLine() {
        let framer = LineFramer()
        let chunk = Data(repeating: UInt8(ascii: "a"), count: 64 * 1024)
        let chunkCount = 512
        var linesBeforeNewline = 0
        var lines: [String] = []

        let elapsed = ContinuousClock().measure {
            for _ in 0..<chunkCount {
                framer.append(chunk)
                linesBeforeNewline += framer.extractLines().count
            }
            framer.append(Data("\n".utf8))
            lines = framer.extractLines()
        }

        #expect(linesBeforeNewline == 0)
        #expect(lines.count == 1)
        #expect(lines.first?.utf8.count == chunkCount * chunk.count)
        #expect(elapsed < .seconds(10))
    }
}
