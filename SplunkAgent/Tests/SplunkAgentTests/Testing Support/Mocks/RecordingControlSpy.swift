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

/// A stand-in for the Session Replay module that records each call the proxy makes, and its thread.
///
/// It also tracks whether the module records, and can run an action inside a call, as an observer
/// of the module's status does.
///
/// `@unchecked Sendable`: `lock` guards every stored property. Under Swift 6, a `Mutex` (once the
/// minimum OS allows it) would remove the escape hatch.
final class RecordingControlSpy: SessionReplayRecordingControl, @unchecked Sendable {

    // MARK: - Calls

    enum Kind: Equatable {
        case start
        case stop
    }

    struct Call {
        let kind: Kind
        let threadID: UInt32
        let isMainThread: Bool
    }


    // MARK: - Static constants

    /// How long each call stays in progress, in microseconds.
    private static let workDuration: useconds_t = 100

    static var currentThreadID: UInt32 {
        pthread_mach_thread_np(pthread_self())
    }


    // MARK: - Private

    private let lock = NSLock()
    private var storedCalls: [Call] = []
    private var callsInProgress = 0
    private var storedOverlaps = 0
    private var storedIsRecording = false
    private var actions: [Kind: @Sendable () -> Void] = [:]


    // MARK: - Recorded state

    var calls: [Call] {
        lock.withLock { storedCalls }
    }

    var kinds: [Kind] {
        calls.map(\.kind)
    }

    /// How many calls began while another call was still in progress.
    var overlaps: Int {
        lock.withLock { storedOverlaps }
    }

    /// Whether the module records: a start call sets it, a stop call clears it.
    var isRecording: Bool {
        lock.withLock { storedIsRecording }
    }


    // MARK: - Setup

    /// Makes the module record without a call from the proxy, as the module does when it resumes
    /// at the app's return to the foreground.
    func resumeRecordingByItself() {
        lock.withLock {
            storedIsRecording = true
        }
    }

    /// Runs `action` once, inside the next call of this kind, after the call changes the
    /// recording state.
    func onNextCall(_ kind: Kind, run action: @escaping @Sendable () -> Void) {
        lock.withLock {
            actions[kind] = action
        }
    }


    // MARK: - SessionReplayRecordingControl

    func perform(_ call: SessionReplayRecording.ModuleCall) -> Bool {
        switch call {
        case .start:
            record(.start)

        case .stop:
            record(.stop)

        case .stopIfRecording:
            guard isRecording else {
                return false
            }

            record(.stop)
        }

        return true
    }


    // MARK: - Recording

    /// Keeps the call in progress while it does some work.
    ///
    /// The real module does work too, so a second call that enters meanwhile is counted as an overlap.
    /// The work and the action run outside `lock`. The real module posts its status change inside
    /// `start()` and `stop()`, so the action runs inside the call.
    private func record(_ kind: Kind) {
        let action = lock.withLock {
            callsInProgress += 1
            if callsInProgress > 1 {
                storedOverlaps += 1
            }

            storedCalls.append(Call(kind: kind, threadID: Self.currentThreadID, isMainThread: Thread.isMainThread))

            switch kind {
            case .start:
                storedIsRecording = true

            case .stop:
                storedIsRecording = false
            }

            return actions.removeValue(forKey: kind)
        }

        usleep(Self.workDuration)

        // The call is still in progress while its action runs.
        action?()

        lock.withLock {
            callsInProgress -= 1
        }
    }
}
