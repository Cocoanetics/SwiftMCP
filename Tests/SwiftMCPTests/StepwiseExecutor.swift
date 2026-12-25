#if Client && Server && !os(Windows)
import Dispatch
import Foundation

/// Runs a task only when told to, so that a test can act while it waits to go on.
@available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, visionOS 2.0, *)
final class StepwiseExecutor: TaskExecutor, @unchecked Sendable {
    private let lock = NSLock()
    private var jobs: [UnownedJob] = []
    private var isReleased = false

    /// Whether what the task waited for has happened.
    var canContinue: Bool { lock.withLock { !jobs.isEmpty } }

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        let runsAtOnce: Bool = lock.withLock {
            jobs.append(job)
            return isReleased
        }
        if runsAtOnce { DispatchQueue.global().async { self.runJobs() } }
    }

    /// Runs the task until it waits for something outside, or ends.
    func runUntilSuspended() async {
        await withCheckedContinuation { finished in
            DispatchQueue.global().async {
                self.runJobs()
                finished.resume()
            }
        }
    }

    /// Lets the task run by itself from here on.
    func release() {
        lock.withLock { isReleased = true }
        DispatchQueue.global().async { self.runJobs() }
    }

    private func runJobs() {
        while let job = lock.withLock({ jobs.isEmpty ? nil : jobs.removeFirst() }) {
            job.runSynchronously(on: asUnownedTaskExecutor())
        }
    }
}
#endif
