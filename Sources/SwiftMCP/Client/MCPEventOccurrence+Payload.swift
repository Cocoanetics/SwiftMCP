#if Client
extension MCPEventOccurrence {
    /// Decodes the payload directly, falling back to the sole member of a one-key object.
    ///
    /// The raw ``data`` remains unchanged. If both decoding attempts fail, the
    /// original decoding error is thrown.
    /// Scalars sent under `value` and arrays sent under `items` recover their
    /// declared Swift types. Objects, including one-property `value` or `items`
    /// objects, decode directly. Legacy unwrapped data is also accepted.
    public func payload<T: Decodable>(as type: T.Type) throws -> T {
        try MCPClientResultDecoder.decode(type, from: data)
    }

    /// Ignores the payload for an event with no return value.
    public func payload(as type: Void.Type) throws {
        ()
    }
}
#endif
