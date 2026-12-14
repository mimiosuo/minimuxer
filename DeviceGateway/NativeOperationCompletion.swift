//
// NativeOperationCompletion.swift
//

import Foundation

/// Exactly one result reaches the caller. A deadline cannot cancel an opaque
/// synchronous C call. If it fires after begin(), the owner must retain the
/// native resources until finish() and quarantine the gateway in the interim.
package final class NativeOperationCompletion<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?
    private var running = false
    private var expiredWhileRunning = false

    package init(_ continuation: CheckedContinuation<Value, Error>) {
        self.continuation = continuation
    }

    package func begin() -> Bool {
        lock.withLock {
            guard continuation != nil, !running else { return false }
            running = true
            return true
        }
    }

    package func expire(beforeStart: Error, whileRunning: Error, quarantine: () -> Void) {
        let response: (CheckedContinuation<Value, Error>, Error)? = lock.withLock {
            guard let continuation else { return nil }
            self.continuation = nil
            if running {
                expiredWhileRunning = true
                quarantine()
            }
            return (continuation, running ? whileRunning : beforeStart)
        }
        if let (continuation, error) = response {
            continuation.resume(throwing: error)
        }
    }

    package func finish(_ result: Result<Value, Error>, release: (Bool) -> Void) {
        let response = lock.withLock {
            release(expiredWhileRunning)
            let continuation = self.continuation
            self.continuation = nil
            return continuation
        }
        response?.resume(with: result)
    }
}
