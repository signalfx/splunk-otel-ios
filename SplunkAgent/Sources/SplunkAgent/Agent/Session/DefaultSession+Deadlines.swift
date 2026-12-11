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

/// A scheduled call for a session deadline that can be cancelled before it runs.
protocol SessionDeadlineCall: AnyObject {
    func cancel()
}

/// A deadline call that a wall-clock timer runs on the main queue, with a small leeway.
///
/// `DispatchQueue.asyncAfter` lets the system run a call up to a tenth of its delay late, at most
/// 60 seconds, which for a deadline minutes or hours away is far more than
/// ``DefaultSession/deadlineTolerance``. Cancelling or releasing the call stops the timer.
final class MainQueueDeadlineCall: SessionDeadlineCall {

    // MARK: - Constants

    /// The leeway that lets the system run the call together with other timers.
    static let defaultLeeway: DispatchTimeInterval = .milliseconds(100)


    // MARK: - Private

    private let timer: DispatchSourceTimer


    // MARK: - Public

    /// The leeway that this call requested.
    let leeway: DispatchTimeInterval


    // MARK: - Initialization

    init(at deadline: DispatchWallTime, leeway: DispatchTimeInterval = defaultLeeway, call: @escaping () -> Void) {
        self.leeway = leeway

        timer = DispatchSource.makeTimerSource(queue: .main)
        timer.setEventHandler(handler: call)
        timer.schedule(wallDeadline: deadline, repeating: .never, leeway: leeway)
        timer.activate()
    }

    deinit {
        timer.cancel()
    }


    // MARK: - Cancellation

    func cancel() {
        timer.cancel()
    }
}


extension DefaultSession {

    // MARK: - Deadlines

    /// How late a deadline call can run after its deadline.
    ///
    /// The call runs on the main queue from a timer whose leeway is
    /// ``MainQueueDeadlineCall/defaultLeeway``, so it can start slightly after the deadline, and
    /// later when the main thread is busy. Attribution allows for that delay at the maximum-length
    /// boundary.
    ///
    /// A rotation that runs later than this, because the main thread was blocked or the process was
    /// suspended across the deadline, leaves a gap. A timestamp after the maximum length plus this
    /// tolerance and before the rotation can be outside the historical lookup window.
    static let deadlineTolerance: TimeInterval = 1.1

    /// The shortest time from one deadline call's run to the next call.
    ///
    /// A deadline call can leave a deadline that has passed, for example with a limit close to zero,
    /// or when another caller already claimed the reset. Without this interval the next call would
    /// run on the next main-queue turn, again and again. With it the session rotates at most once a
    /// second, as the earlier 1-second refresh timer did.
    static let minimumDeadlineCallInterval: TimeInterval = 1

    /// Replaces the pending deadline call with one for the current session's next deadline.
    ///
    /// The next deadline is the maximum session length, or the background timeout if it comes first.
    /// The call is scheduled at the deadline, even one that has passed, but never sooner than
    /// ``minimumDeadlineCallInterval`` after the last deadline call ran. A last run later than now, after
    /// the device clock was set back, counts as now, so it cannot hold the call back. There is no
    /// deadline before ``startRefreshing()``, after termination. Callers must hold the
    /// access queue.
    func scheduleDeadlineLocked() {
        deadlineCall?.cancel()
        deadlineCall = nil

        guard let deadline = nextDeadlineLocked() else {
            return
        }

        let earliestCall = lastDeadlineCallRun.map { min($0, Date()).addingTimeInterval(Self.minimumDeadlineCallInterval) } ?? deadline

        deadlineCall = scheduleDeadline(max(deadline, earliestCall)) { [weak self] in
            self?.deadlineDidPass()
        }
    }

    /// Callers must hold the access queue.
    func nextDeadlineLocked() -> Date? {
        // No deadline call before refreshes start, or after termination
        if isTerminating || !isRefreshing || automaticRefreshStopped {
            return nil
        }

        let limits = sessionLimits
        let maximumEnd = currentSession.start + limits.maxLength

        guard let enterBackground else {
            return maximumEnd
        }

        return min(maximumEnd, enterBackground + limits.timeout)
    }

    /// Ends or rotates the session whose deadline passed, then schedules the next deadline.
    ///
    /// Rescheduling also covers a call that ran before the deadline counted as passed. The run is
    /// recorded first, so the schedule made by a rotation here also waits for the next interval.
    func deadlineDidPass() {
        let timestamp = Date()

        accessQueue.sync {
            lastDeadlineCallRun = timestamp
        }

        refreshSession()

        accessQueue.sync {
            scheduleDeadlineLocked()
        }
    }

    /// Schedules `call` on the main queue for `deadline`.
    ///
    /// The timer fires on the main queue, whichever thread installed the agent, which keeps session
    /// notifications on the main thread. A wall-clock deadline is used because the default dispatch clock stops while the
    /// device sleeps. The timer's leeway is explicit (see ``MainQueueDeadlineCall``), because
    /// `DispatchQueue.asyncAfter` would let a 4-hour or 15-minute call run up to 60 seconds late.
    static func scheduleOnMainQueue(at deadline: Date, call: @escaping () -> Void) -> SessionDeadlineCall? {
        let delay = max(0, deadline.timeIntervalSinceNow)

        return MainQueueDeadlineCall(at: .now() + delay, call: call)
    }


    /// Cancels the pending call without changing the session.
    func cancelDeadline() {
        accessQueue.sync {
            deadlineCall?.cancel()
            deadlineCall = nil
        }
    }


    /// Stops automatic session refreshes for a retained test agent.
    func stopAutomaticRefresh() {
        accessQueue.sync {
            automaticRefreshStopped = true
            scheduleDeadlineLocked()
        }
    }


    // MARK: - Limit changes

    /// Observes changes of the session limits from the remote configuration.
    ///
    /// The observer is kept and removed with the lifecycle observers.
    func observeSessionLimitChanges() {
        let observer = notificationCenter.addObserver(
            forName: ConfigurationHandler.sessionLimitsDidChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.sessionLimitsDidChange()
        }

        lifecycleObservers.append(observer)
    }

    /// Ends or rotates a session that the new limits have expired, then reschedules the deadline.
    ///
    /// Attribution and the expiry checks read the limits at once, so the pending deadline must follow
    /// them. A call from another thread is scheduled on the main queue, where session notifications
    /// are posted.
    func sessionLimitsDidChange() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.sessionLimitsDidChange()
            }
            return
        }

        // Install releases the first did-reset before starting session refreshes.
        guard accessQueue.sync(execute: { isRefreshing }) else {
            return
        }

        refreshSession()

        accessQueue.sync {
            scheduleDeadlineLocked()
        }
    }
}
