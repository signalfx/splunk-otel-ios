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

import Combine

/// Defines a public API for the Session Replay module.
public protocol SessionReplayModule: ObservableObject {

    // MARK: - Sensitivity

    /// An object that holds and manages view elements sensitivity, a ``SessionReplayModuleSensitivity`` instance.
    var sensitivity: SessionReplayModuleSensitivity { get }


    // MARK: - Custom ID

    /// An object that holds and manages view elements custom identifiers, a ``SessionReplayModuleCustomId`` instance.
    var customIdentifiers: SessionReplayModuleCustomId { get }


    // MARK: - State

    /// An object that reflects the current state and settings used for the recording, a ``SessionReplayModuleState`` instance.
    var state: SessionReplayModuleState { get }


    // MARK: - Module preferences

    /// An object that holds preferred settings for the recording, a ``SessionReplayModulePreferences`` instance.
    var preferences: SessionReplayModulePreferences { get set }

    /// Sets preferred settings for the recording.
    ///
    /// - Parameter preferences: The preferred ``SessionReplayModulePreferences`` for the recording.
    ///
    /// - Returns: The ``SessionReplayModule`` instance for chaining further configurations.
    @discardableResult
    func preferences(_ preferences: SessionReplayModulePreferences) -> any SessionReplayModule


    // MARK: - Recording management

    /// Starts recording.
    ///
    /// If the recording is already running, then it does nothing.
    ///
    /// If there is no session, the agent holds the start request until the next session.
    /// Each recording chunk is attributed to the session that covers its start.
    ///
    /// If no recording change is in progress, the method asks the module to start on the
    /// calling thread before returning. A held request starts when the next session starts.
    ///
    /// During a recording change, the request is queued and this method can return before
    /// the module acts on it. Queued requests run in order after the current module call.
    /// Calls made on the main thread also take effect there.
    /// If the session ends while a start is queued, it is held until the next session
    /// unless a later stop cancels it.
    ///
    /// - Returns: The ``SessionReplayModule`` instance for chaining further configurations.
    @discardableResult
    func start() -> any SessionReplayModule

    /// Stops the currently running recording.
    ///
    /// If the recording is not running, then it does nothing.
    ///
    /// This method is primarily used to pause the recording and does not need to call
    /// when the application exits. If the application is closed by the user,
    /// the module itself will call it.
    ///
    /// If no recording change is in progress, the method asks the module to stop on the
    /// calling thread before returning. This also cancels any held start request.
    ///
    /// During a recording change, the request is queued and this method can return before
    /// the module acts on it. Queued requests run in order after the current module call.
    /// Calls made on the main thread also take effect there.
    ///
    /// - Returns: The ``SessionReplayModule`` instance for chaining further configurations.
    @discardableResult
    func stop() -> any SessionReplayModule


    // MARK: - Recording masks

    /// The ``RecordingMask``, covers possibly sensitive areas.
    var recordingMask: RecordingMask? { get set }

    /// Sets a recording mask that covers possibly sensitive areas.
    ///
    /// - Parameter recordingMask: The predefined ``RecordingMask`` for recording.
    ///
    /// - Returns: The ``SessionReplayModule`` instance for chaining further configurations.
    @discardableResult
    func recordingMask(_ recordingMask: RecordingMask?) -> any SessionReplayModule
}
