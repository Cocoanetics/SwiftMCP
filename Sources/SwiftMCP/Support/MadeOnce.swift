//
//  MadeOnce.swift
//  SwiftMCP
//
//  A value that is made when it is first needed, by whichever thread needs it first.
//

#if Server
import Foundation

/// Holds a value that is made on its first use. All threads get the same one, also those that
/// ask for it at the same moment. A `lazy var` does not promise that: each thread can make a
/// value of its own, and storing them at once can crash.
final class MadeOnce<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value?

    /// The value, made by `make` for the first caller. `make` must not ask for it itself.
    func value(orMake make: () -> Value) -> Value {
        lock.withLock {
            if let value { return value }
            let made = make()
            value = made
            return made
        }
    }
}
#endif
