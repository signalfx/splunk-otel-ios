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

    /// The module calls that start, stop and cut a recording.
    unowned let recordingControl: any SessionReplayRecordingControl


    // MARK: - Test support

    var newSessionsCount = 0


    // MARK: - Initialization

    init(
        for module: CiscoSessionReplay.SessionReplay,
        samplingRate: Double = 0.2,
        recordingControl: (any SessionReplayRecordingControl)? = nil
    ) {
        self.module = module
        effectiveSamplingRate = samplingRate
        self.recordingControl = recordingControl ?? module
        logger = DefaultLogAgent(poolName: PackageIdentifier.instance(), category: "SessionReplay")

        // Monitor session changes in the agent
        hookToAgentLifecycle()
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
        _ = NotificationCenter.default.addObserver(
            forName: DefaultSession.sessionDidResetNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in

            // Code that must react to every session change goes before this guard. Past it, this
            // block only logs and counts a linked rotation: a post that names both the new and the
            // previous session. The first session of a process and a rotation after the background
            // timeout name no previous session, so they stop here.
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
            self?.newSessionsCount += 1
        }
    }
}
