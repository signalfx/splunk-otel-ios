//
/*
Copyright 2026 Splunk Inc.

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
*/

import Foundation

@testable import SplunkAgent

/// Records session deadline calls so a test can run them at a time it chooses.
///
/// The lock guards the recorded calls, and each call protects cancellation with its
/// own lock. Swift Mutex could replace the locks and allow checked conformances
/// when the minimum OS supports it.
final class ManualDeadlineScheduler: @unchecked Sendable {

    // MARK: - Recorded call

    final class Call: SessionDeadlineCall, @unchecked Sendable {
        let deadline: Date
        let run: @Sendable () -> Void

        private let lock = NSLock()
        private var cancelled = false

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }

        init(deadline: Date, run: @escaping @Sendable () -> Void) {
            self.deadline = deadline
            self.run = run
        }

        func cancel() {
            lock.lock()
            defer { lock.unlock() }
            cancelled = true
        }
    }


    // MARK: - Private

    private let lock = NSLock()
    private var calls: [Call] = []


    // MARK: - Inspection

    /// Deadlines of the calls that are neither cancelled nor run yet, in scheduling order.
    var pendingDeadlines: [Date] {
        pendingCalls().map(\.deadline)
    }


    // MARK: - Scheduling

    func schedule(at deadline: Date, run: @escaping @Sendable () -> Void) -> SessionDeadlineCall? {
        let call = Call(deadline: deadline, run: run)

        lock.lock()
        calls.append(call)
        lock.unlock()

        return call
    }

    /// Runs every pending call whose deadline is at or before `date`, as the main queue would.
    func runDue(at date: Date) {
        let due = lock.withLock {
            let due = calls.filter { !$0.isCancelled && $0.deadline <= date }
            calls.removeAll { call in due.contains { $0 === call } }

            return due
        }

        for call in due {
            call.run()
        }
    }


    // MARK: - Private methods

    private func pendingCalls() -> [Call] {
        lock.lock()
        defer { lock.unlock() }

        return calls.filter { !$0.isCancelled }
    }
}
