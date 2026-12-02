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
/// `@unchecked Sendable`: `lock` guards `storedCalls`, `callsInProgress` and `storedOverlaps`. Under
/// Swift 6, a `Mutex` (once the minimum OS allows it) would remove the escape hatch.
final class RecordingControlSpy: SessionReplayRecordingControl, @unchecked Sendable {

    // MARK: - Calls

    enum Kind: Equatable {
        case start
        case stop
        case newDataChunk
    }

    struct Call {
        let kind: Kind
        let thread: Thread
        let isMainThread: Bool
    }


    // MARK: - Static constants

    /// How long each call stays in progress, in microseconds.
    private static let workDuration: useconds_t = 100


    // MARK: - Private

    private let lock = NSLock()
    private var storedCalls: [Call] = []
    private var callsInProgress = 0
    private var storedOverlaps = 0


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

    /// Whether the last start or stop call was a start.
    var isRecording: Bool {
        calls.last { $0.kind != .newDataChunk }?.kind == .start
    }


    // MARK: - SessionReplayRecordingControl

    func startRecording() {
        record(.start)
    }

    func stopRecording() {
        record(.stop)
    }

    func startNextDataChunk() {
        record(.newDataChunk)
    }


    // MARK: - Recording

    /// Keeps the call in progress while it does some work.
    ///
    /// The real module does work too, so a second call that enters meanwhile is counted as an overlap.
    /// The work runs outside `lock`.
    private func record(_ kind: Kind) {
        lock.withLock {
            callsInProgress += 1
            if callsInProgress > 1 {
                storedOverlaps += 1
            }

            storedCalls.append(Call(kind: kind, thread: .current, isMainThread: Thread.isMainThread))
        }

        usleep(Self.workDuration)

        lock.withLock {
            callsInProgress -= 1
        }
    }
}
