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

internal import CiscoLogger
import Foundation
internal import SplunkCommon

/// Owns Replay recording requests and session transitions independently of the public proxy.
///
/// Unchecked Sendable covers decisions, pending calls, drain ownership and test counts under
/// `lock`. The immutable session reader and SDK adapter have their own Sendable contracts.
/// A future Mutex-backed state can let the compiler check this when the minimum OS supports it.
final class SessionReplayRecording: @unchecked Sendable {

    /// A module call decided under the lock and executed after releasing it.
    enum ModuleCall {
        case start
        case stop
        case stopIfRecording
    }

    private struct PendingCall {
        let call: ModuleCall
        let requiresMainThread: Bool
    }

    struct Snapshot {
        let recordingRequested: Bool
        let isStartHeld: Bool
        let isIdle: Bool
        let linkedRotations: Int
        let starts: Int
        let stops: Int
    }

    private let lock = NSLock()
    private let control: any SessionReplayRecordingControl
    private let hasCurrentSession: @Sendable () -> Bool
    private let logger = DefaultLogAgent(poolName: PackageIdentifier.instance(), category: "SessionReplay")

    private var pendingCalls: [PendingCall] = []
    private var isDraining = false
    private var recordingRequested = false
    private var isStartHeld = false
    private var stoppedForSessionEnd = false
    private var linkedRotations = 0
    private var starts = 0
    private var stops = 0

    init(control: any SessionReplayRecordingControl, hasCurrentSession: @escaping @Sendable () -> Bool) {
        self.control = control
        self.hasCurrentSession = hasCurrentSession
    }

    var hasSession: Bool { hasCurrentSession() }

    var snapshot: Snapshot {
        lock.withLock {
            Snapshot(
                recordingRequested: recordingRequested,
                isStartHeld: isStartHeld,
                isIdle: !isDraining && pendingCalls.isEmpty,
                linkedRotations: linkedRotations,
                starts: starts,
                stops: stops
            )
        }
    }

    func start() {
        changeRecording {
            recordingRequested = true

            guard hasSession else {
                isStartHeld = true
                return
            }

            startModuleForCurrentSessionLocked()
        }
    }

    func stop() {
        changeRecording {
            recordingRequested = false
            isStartHeld = false
            enqueueLocked(.stop)
        }
    }

    func handle(_ transition: SessionTransition) {
        switch transition {
        case .created:
            recordNewSession()

        case .ended:
            changeRecording {
                // Replace queued starts with the held request so the end stop precedes the next start.
                pendingCalls.removeAll { $0.call == .start }
                enqueueLocked(.stopIfRecording)
                stoppedForSessionEnd = true
                isStartHeld = recordingRequested
            }

        case .rotated:
            // Keep the SDK's natural chunk boundaries while recording continues.
            break
        }
    }

    func countLinkedRotation() {
        logger.log(level: .info) {
            "The RUM session rotated with a previous session ID."
        }
        lock.withLock {
            linkedRotations += 1
        }
    }

    private func recordNewSession() {
        changeRecording {
            guard isStartHeld else {
                if stoppedForSessionEnd {
                    stoppedForSessionEnd = false
                    enqueueLocked(.stopIfRecording)
                }

                return
            }

            // A creation handled after its session ended leaves the start held for the next one.
            guard hasSession else {
                return
            }

            startModuleForCurrentSessionLocked()
        }
    }

    /// Queues a start in the current session.
    ///
    /// The module can resume by itself on foreground. Stop that recording before starting
    /// in the new session, where start takes the first frame even on an unchanged screen.
    private func startModuleForCurrentSessionLocked() {
        isStartHeld = false

        if stoppedForSessionEnd {
            stoppedForSessionEnd = false
            enqueueLocked(.stopIfRecording)
        }

        enqueueLocked(.start)
    }

    /// Takes the recording lock before reading session state.
    ///
    /// Session notifications are posted outside the session queue. Module status observers may reenter synchronously, so module
    /// calls run outside the lock and any contending caller only queues work.
    private func changeRecording(_ decide: () -> Void) {
        lock.lock()
        defer { lock.unlock() }

        decide()
        guard !isDraining, !pendingCalls.isEmpty else {
            return
        }

        isDraining = true
        drainLocked()
    }

    private func enqueueLocked(_ call: ModuleCall) {
        pendingCalls.append(PendingCall(call: call, requiresMainThread: Thread.isMainThread))
    }

    private func resumeDrain() {
        lock.lock()
        defer { lock.unlock() }

        drainLocked()
    }

    private func drainLocked() {
        while let next = pendingCalls.first {
            if next.requiresMainThread, !Thread.isMainThread {
                // An SDK call can publish recording status synchronously. Preserve main-thread
                // delivery for this request, keeping FIFO ownership across the asynchronous hop.
                DispatchQueue.main.async { self.resumeDrain() }
                return
            }

            let call = pendingCalls.removeFirst().call

            // An earlier SDK call can outlast the session that was present when start was queued.
            if call == .start, !hasSession {
                isStartHeld = recordingRequested
                continue
            }

            lock.unlock()
            let madeCall = control.perform(call)
            lock.lock()

            if madeCall {
                countLocked(call)
            }
        }
        isDraining = false
    }

    private func countLocked(_ call: ModuleCall) {
        switch call {
        case .start:
            starts += 1

        case .stop,
            .stopIfRecording:
            stops += 1
        }
    }
}
