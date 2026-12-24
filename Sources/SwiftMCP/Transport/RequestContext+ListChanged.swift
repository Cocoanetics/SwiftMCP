//
//  RequestContext+ListChanged.swift
//  SwiftMCP
//
//  List-changed notifications to the client whose message is being handled.
//

extension RequestContext {
    /// Notify the client that the list of available tools changed.
    public func sendToolListChanged() async throws {
        try await Session.current?.sendToolListChanged()
    }

    /// Notify the client that the list of available resources changed.
    public func sendResourceListChanged() async throws {
        try await Session.current?.sendResourceListChanged()
    }

    /// Notify the client that the list of available prompts changed.
    public func sendPromptListChanged() async throws {
        try await Session.current?.sendPromptListChanged()
    }
}
