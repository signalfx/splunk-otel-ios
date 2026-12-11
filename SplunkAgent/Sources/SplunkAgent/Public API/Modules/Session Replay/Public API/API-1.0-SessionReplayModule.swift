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
    /// The agent sends recording data only for times when it has a session. Called while there is no
    /// session, this method holds the request, and recording starts when the next session starts; until then
    /// ``SessionReplayModuleState/isRecording`` is `false`.
    ///
    /// This method runs on the calling thread. With a session, it asks the module to start
    /// recording before it returns. A request held while there is no session starts recording on the
    /// main thread, or, if a ``start()`` or ``stop()`` call on another thread is calling the module at
    /// that moment, on that thread before the call returns.
    ///
    /// Called from a Session Replay status observer while the module is still starting or stopping,
    /// or on the main thread while another thread is calling the module, this method returns first,
    /// and its request reaches the module after the module's current call and any calls already
    /// queued before it.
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
    /// This method runs on the calling thread and asks the module to stop recording before it
    /// returns. It also cancels a request that ``start()`` held while there was no session.
    ///
    /// Called from a Session Replay status observer while the module is still starting or stopping,
    /// or on the main thread while another thread is calling the module, this method returns first,
    /// and its request reaches the module after the module's current call and any calls already
    /// queued before it.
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
