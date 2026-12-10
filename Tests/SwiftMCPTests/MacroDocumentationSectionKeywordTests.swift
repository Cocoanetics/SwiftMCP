import Testing

#if canImport(SwiftCompilerPlugin) && !os(iOS)

// Note: on iOS the Documentation class from SwiftMCPMacros isn't available

@testable import SwiftMCPMacros

@Test("A parameter named like a section keyword stays a parameter")
func testParameterNamedLikeSectionKeyword() {
    let docText = """
    /// Echo a value.
    /// - Parameters:
    ///   - before: Earlier parameter.
    ///   - instructions: Optional instructions for the operation.
    ///   - after: Later parameter.
    """
    let doc = Documentation(from: docText)
    #expect(doc.description == "Echo a value.")
    #expect(doc.parameters["before"] == "Earlier parameter.")
    #expect(doc.parameters["instructions"] == "Optional instructions for the operation.")
    #expect(doc.parameters["after"] == "Later parameter.")
    #expect(doc.instructions == nil)

    // Other section keywords used as parameter names, in a /** */ block.
    let blockText = """
    /**
     Describes things.
     - Parameters:
       - returns: Whether to return early.
       - parameters: Extra parameters.
       - last: The last one.
     - Returns: A value
     */
    """
    let blockDoc = Documentation(from: blockText)
    #expect(blockDoc.parameters["returns"] == "Whether to return early.")
    #expect(blockDoc.parameters["parameters"] == "Extra parameters.")
    #expect(blockDoc.parameters["last"] == "The last one.")
    #expect(blockDoc.returns == "A value")

    // Asterisk-prefixed block lines keep the same distinction.
    let asteriskText = """
    /**
     * Desc.
     * - Parameters:
     *   - instructions: Param text.
     *   - after: Later.
     */
    """
    let asteriskDoc = Documentation(from: asteriskText)
    #expect(asteriskDoc.parameters["instructions"] == "Param text.")
    #expect(asteriskDoc.parameters["after"] == "Later.")
    #expect(asteriskDoc.instructions == nil)
}

@Test("An instructions parameter and a real Instructions section coexist")
func testInstructionsParameterWithInstructionsSection() {
    let docText = """
    /// Echo a value.
    /// - Parameters:
    ///   - instructions: Optional instructions for the operation.
    ///   - after: Later parameter.
    /// - Instructions: Always echo politely.
    ///   - Never shout.
    /// - Returns: The echoed value
    """
    let doc = Documentation(from: docText)
    #expect(doc.parameters["instructions"] == "Optional instructions for the operation.")
    #expect(doc.parameters["after"] == "Later parameter.")
    #expect(doc.instructions == "Always echo politely. - Never shout.")
    #expect(doc.returns == "The echoed value")
}

#endif
