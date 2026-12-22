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

internal import CiscoSessionReplay
import Combine
import Foundation

/// The class implementing Session Replay public API.
final class SessionReplay: SessionReplayModule {

    // MARK: - Internal

    unowned let module: CiscoSessionReplay.SessionReplay

    /// Storage for Combine subscriptions owned by the proxy (e.g. the
    /// `$isRecording` observation that drives `UserActivityCollector`).
    var cancellables: Set<AnyCancellable> = []


    // MARK: - Private

    /// The effective sampling rate for session replay.
    let effectiveSamplingRate: Double

    /// Observers of the agent's session notifications, removed when the proxy is released.
    private var sessionObservers: [NSObjectProtocol] = []

    let recording: SessionReplayRecording


    // MARK: - Initialization

    init(
        for module: CiscoSessionReplay.SessionReplay,
        samplingRate: Double = 0.2,
        hasCurrentSession: @escaping @Sendable () -> Bool,
        recordingControl: (any SessionReplayRecordingControl)? = nil
    ) {
        self.module = module
        effectiveSamplingRate = samplingRate
        recording = SessionReplayRecording(
            control: recordingControl ?? SessionReplayModuleRecordingControl(module: module),
            hasCurrentSession: hasCurrentSession
        )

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
        let didResetObserver = NotificationCenter.default.addObserver(
            forName: DefaultSession.sessionDidResetNotification,
            object: nil,
            queue: nil
        ) { [weak recording] notification in
            // Log and count rotations that link to their previous session.
            guard
                notification.object is String,
                notification.userInfo?[DefaultSession.previousSessionIdUserInfoKey] is String
            else {
                return
            }

            recording?.countLinkedRotation()
        }

        let transitionObserver = NotificationCenter.default.addObserver(
            forName: DefaultSession.sessionTransitionNotification,
            object: nil,
            queue: nil
        ) { [weak recording] notification in
            guard let transition = notification.object as? SessionTransition else {
                return
            }

            recording?.handle(transition)
        }

        sessionObservers = [didResetObserver, transitionObserver]
    }
}
