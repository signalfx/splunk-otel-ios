//
/*
Copyright 2025 Splunk Inc.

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
internal import CiscoSessionReplay
import Combine
import Foundation
internal import SplunkCommon

/// The class implementing Session Replay public API.
final class SessionReplay: SessionReplayModule {

    // MARK: - Internal

    unowned let module: CiscoSessionReplay.SessionReplay

    /// Storage for Combine subscriptions owned by the proxy (e.g. the
    /// `$isRecording` observation that drives `UserActivityCollector`).
    var cancellables: Set<AnyCancellable> = []


    // MARK: - Private

    private let logger: DefaultLogAgent

    /// The effective sampling rate for session replay.
    let effectiveSamplingRate: Double

    /// Observers of the agent's session notifications, removed when the proxy is released.
    private var sessionObservers: [NSObjectProtocol] = []


    // MARK: - Recording state

    /// Guards the recording state and the test counters, and is held for each module call the
    /// proxy makes to start, stop or cut a recording.
    ///
    /// The module has no lock of its own for these calls, and the proxy makes them on the caller's
    /// thread and on the main thread. Holding the lock makes a session check and the module call
    /// that depends on it one step. Lock order: this lock, then the session (through
    /// `hasCurrentSession`) or the module. Neither calls back into the proxy, and the session posts
    /// its notifications outside its own queue.
    let recordingLock = NSLock()

    /// Whether the app asked to record.
    ///
    /// Guarded by `recordingLock`.
    var recordingRequested = false

    /// Whether a start waits for the next session creation.
    ///
    /// It is set by a `start()` call made while there is no session, and by a session end while
    /// recording is requested. The side that clears it starts the module: a `start()` call that
    /// finds a session, or the handler of the next session creation. Guarded by `recordingLock`.
    var isStartHeld = false

    /// Reads whether the agent has a session now.
    let hasCurrentSession: () -> Bool

    /// The module calls that start, stop and cut a recording.
    unowned let recordingControl: any SessionReplayRecordingControl

    /// Whether the proxy stopped the module because the session ended.
    ///
    /// It is cleared at the next session creation, or by a `start()` call that finds that session
    /// first. Guarded by `recordingLock`.
    var stoppedForSessionEnd = false


    // MARK: - Test support

    // Guarded by `recordingLock`. Tests read them after the calls they count have returned.
    var newSessionsCount = 0
    var startOperationsCount = 0
    var stopOperationsCount = 0
    var cutOperationsCount = 0


    // MARK: - Initialization

    init(
        for module: CiscoSessionReplay.SessionReplay,
        samplingRate: Double = 0.2,
        hasCurrentSession: @escaping () -> Bool,
        recordingControl: (any SessionReplayRecordingControl)? = nil
    ) {
        self.module = module
        effectiveSamplingRate = samplingRate
        self.hasCurrentSession = hasCurrentSession
        self.recordingControl = recordingControl ?? module
        logger = DefaultLogAgent(poolName: PackageIdentifier.instance(), category: "SessionReplay")

        // Monitor session changes in the agent
        hookToAgentLifecycle()
    }

    deinit {
        for observer in sessionObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }


    // MARK: - Module preferences

    lazy var preferences: any SessionReplayModulePreferences = SessionReplayPreferences(for: module) {
        didSet {
            // Convert detached preferences before linking them with the module
            module.preferences = SplunkSessionReplayPreferences(preferences: preferences)

            // Link preferences with the newly configured module instance
            (preferences as? SessionReplayPreferences)?.module = module
        }
    }

    @discardableResult
    func preferences(_ preferences: SessionReplayModulePreferences) -> any SessionReplayModule {
        self.preferences = preferences

        return self
    }


    // MARK: - Sensitivity

    private(set) lazy var sensitivity: any SessionReplayModuleSensitivity = SessionReplaySensitivity(for: module)


    // MARK: - Custom id

    private(set) lazy var customIdentifiers: any SessionReplayModuleCustomId = SessionReplayCustomId()


    // MARK: - State

    private(set) lazy var state: any SessionReplayModuleState = SessionReplayState(for: module, samplingRate: effectiveSamplingRate)
}


extension SessionReplay {

    // MARK: - Agent session lifecycle

    private func hookToAgentLifecycle() {
        // The current session has changed
        let didResetObserver = NotificationCenter.default.addObserver(
            forName: DefaultSession.sessionDidResetNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in

            // Code that must react to every session change goes before this guard. Past it, this
            // block only logs and counts a linked rotation: a post that names both the new and the
            // previous session. The first session of a process and a rotation after the background
            // timeout name no previous session, so they stop here.
            // The transition observer below cuts the chunk at every rotation.
            guard
                notification.object is String,
                notification.userInfo?[DefaultSession.previousSessionIdUserInfoKey] is String
            else {
                return
            }

            // If the session has been changed during the agent run, we need to pass this change
            // to the module. Opening a new session in the module closes the old one and ends the current record
            //
            // This ensures the current record will end before a new session exists in the agent
            // self?.module.openNewSession()
            //
            // Placed here, after the guard, the call would see only linked rotations, not the
            // rotation after the background timeout. Move it before the guard if it is enabled.

            // Log the change for easier debugging
            self?.logger
                .log(level: .info) {
                    "The current record from the Session Replay module will be split due to a session change."
                }

            // Record this operation for unit test purposes
            self?.countSessionRotation()
        }

        let transitionObserver = NotificationCenter.default.addObserver(
            forName: DefaultSession.sessionTransitionNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            guard
                let self,
                let transition = notification.object as? SessionTransition
            else {
                return
            }

            switch transition {
            case .created:
                recordNewSession()

            case .ended:
                stopRecordingAtSessionEnd()

            case .rotated:
                // Cut the recording at the session boundary so one data chunk cannot hold frames
                // from two sessions. Attribution uses a chunk's start timestamp, so without this a
                // rotation mid-recording files the new session's frames under the old session, and
                // the new session has no replay for that period.
                //
                // Rotation happens at the maximum session length, and in compatibility mode also
                // after a background timeout. The closed chunk starts in the old session and the new
                // chunk in the new one.
                //
                // `startNewDataChunk()` does not change the module's recording status, so the user
                // activity collector is not reset.
                cutRecordingAtSessionRotation()
            }
        }

        sessionObservers = [didResetObserver, transitionObserver]
    }

    /// Stops the module at a session end, and holds a requested recording for the next session.
    func stopRecordingAtSessionEnd() {
        recordingLock.withLock {
            stopModuleLocked()
            stoppedForSessionEnd = true
            isStartHeld = recordingRequested
        }
    }

    /// Ends the current data chunk at a session rotation.
    func cutRecordingAtSessionRotation() {
        recordingLock.withLock {
            cutRecordingAtSessionBoundaryLocked()
        }
    }

    /// Counts a logged rotation for unit tests.
    func countSessionRotation() {
        recordingLock.withLock {
            newSessionsCount += 1
        }
    }

    /// Starts a held recording for a session that was just created.
    ///
    /// The session posts its creation on the main thread, so a held start runs there. A start
    /// that is not held needs no call: the app did not ask to record, or a `start()` call that
    /// found this session has already started the module.
    func recordNewSession() {
        recordingLock.withLock {
            guard isStartHeld else {
                stoppedForSessionEnd = false

                return
            }

            // A creation handled after its session ended leaves the start held for the next one.
            guard hasCurrentSession() else {
                return
            }

            startModuleForCurrentSessionLocked()
        }
    }

    /// Starts the module for the current session and ends a held start.
    ///
    /// The recording module pauses itself when the app enters the background and resumes when the
    /// app returns to the foreground, and the stop at a session end does not cancel that. After a
    /// session ends in the background, the module can therefore record before the next session
    /// exists. No session covers the start of that data chunk, so the agent does not send it, and the
    /// module keeps it and offers it again at the next launch (see `DefaultEventManager`). Cutting it
    /// here starts the next chunk in the new session.
    /// `startNewDataChunk()` does nothing when the module is not recording.
    ///
    /// Callers hold `recordingLock`.
    func startModuleForCurrentSessionLocked() {
        isStartHeld = false

        if stoppedForSessionEnd {
            stoppedForSessionEnd = false
            cutRecordingAtSessionBoundaryLocked()
        }

        startModuleLocked()
    }

    /// Callers hold `recordingLock`.
    func startModuleLocked() {
        startOperationsCount += 1
        recordingControl.startRecording()
    }

    /// Callers hold `recordingLock`.
    func stopModuleLocked() {
        stopOperationsCount += 1
        recordingControl.stopRecording()
    }

    /// Ends the current data chunk and begins a new one, so a chunk belongs to exactly one session.
    ///
    /// `startNewDataChunk()` is the only cut point the recording module exposes. The recording
    /// module has no API to split a finished chunk.
    ///
    /// Callers hold `recordingLock`.
    func cutRecordingAtSessionBoundaryLocked() {
        cutOperationsCount += 1
        recordingControl.startNextDataChunk()
    }
}
