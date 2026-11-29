#if Client
extension MCPEventOccurrence {
    /// Decodes the payload directly, falling back to the sole member of a one-key object.
    ///
    /// The raw ``data`` remains unchanged. If both decoding attempts fail, the
    /// original decoding error is thrown.
    public func payload<T: Decodable>(as type: T.Type) throws -> T {
        try MCPClientResultDecoder.decode(type, from: data)
    }

    /// Ignores the payload for an event with no return value.
    public func payload(as type: Void.Type) throws {
        ()
    }
}
#endif
