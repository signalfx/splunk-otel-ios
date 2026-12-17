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

import XCTest

@testable import SplunkAgent

final class SessionReplayAPI10ModuleProxyTests: XCTestCase {

    // MARK: - Static constants

    private static let previousSessionId = "0123456789abcdef0123456789abcdef"
    private static let newSessionId = "fedcba9876543210fedcba9876543210"


    // MARK: - Private

    private let moduleProxy = SessionReplayTestBuilder.buildDefault()


    // MARK: - Recording

    func testStart() {
        XCTAssertNotNil(moduleProxy.start())
    }

    func testStop() {
        XCTAssertNotNil(moduleProxy.stop())
    }


    // MARK: - Preferences

    func testPreferences() throws {
        _ = moduleProxy.preferences

        let preferences = SessionReplayPreferences()
            .renderingMode(.wireframeOnly)

        moduleProxy.preferences = preferences
        moduleProxy.preferences(preferences)

        let readPreferences = moduleProxy.preferences
        let encodedPreferences = try? JSONEncoder().encode(readPreferences as? SessionReplayPreferences)
        XCTAssertNotNil(encodedPreferences)

        if let encodedPreferences {
            XCTAssertNoThrow(try JSONDecoder().decode(SessionReplayPreferences.self, from: encodedPreferences))
        }
    }

    func testPreferences_givenAllRenderingModes() {
        _ = SessionReplayPreferences()
            .renderingMode(.wireframeOnly)
            .renderingMode(.native)

        _ = SessionReplayPreferences(renderingMode: .wireframeOnly)
        _ = SessionReplayPreferences(renderingMode: .native)
    }

    func testDetachedPreferencesHaveNoRenderingMode() {
        XCTAssertNil(SessionReplayPreferences().renderingMode)
    }


    // MARK: - Interaction capture

    func testAssignedPreferencesPreserveInteractionCapture() {
        let preferences = SessionReplayPreferences()
        preferences.interactionCapture.isKeyboardEnabled = false
        preferences.interactionCapture.isTouchEnabled = true
        preferences.interactionCapture.isGestureEnabled = false
        preferences.interactionCapture.isFocusEnabled = true
        preferences.interactionCapture.isRageTapEnabled = false

        moduleProxy.preferences = preferences

        let moduleCapture = moduleProxy.module.preferences.interactionCapture
        XCTAssertFalse(moduleCapture.isKeyboardEnabled)
        XCTAssertTrue(moduleCapture.isTouchEnabled)
        XCTAssertFalse(moduleCapture.isGestureEnabled)
        XCTAssertTrue(moduleCapture.isFocusEnabled)
        XCTAssertFalse(moduleCapture.isRageTapEnabled)

        preferences.interactionCapture.enableAll()

        XCTAssertTrue(moduleCapture.isKeyboardEnabled)
        XCTAssertTrue(moduleCapture.isTouchEnabled)
        XCTAssertTrue(moduleCapture.isGestureEnabled)
        XCTAssertTrue(moduleCapture.isFocusEnabled)
        XCTAssertTrue(moduleCapture.isRageTapEnabled)
    }

    func testInteractionCaptureReferenceUsesCurrentModulePreferences() {
        let capture = moduleProxy.preferences.interactionCapture
        moduleProxy.preferences = SessionReplayPreferences(renderingMode: .native)

        capture.disableAll()

        let moduleCapture = moduleProxy.module.preferences.interactionCapture
        XCTAssertFalse(moduleCapture.isKeyboardEnabled)
        XCTAssertFalse(moduleCapture.isTouchEnabled)
        XCTAssertFalse(moduleCapture.isGestureEnabled)
        XCTAssertFalse(moduleCapture.isFocusEnabled)
        XCTAssertFalse(moduleCapture.isRageTapEnabled)

        moduleCapture.enableAll()
    }

    func testRelinkingPreservesCaptureState() {
        let preferences = SessionReplayPreferences()
        let capture = preferences.interactionCapture

        capture.disableAll()
        preferences.module = moduleProxy.module
        capture.isKeyboardEnabled = true
        preferences.module = nil

        XCTAssertTrue(capture.isKeyboardEnabled)
        XCTAssertFalse(capture.isTouchEnabled)
        XCTAssertFalse(capture.isGestureEnabled)
        XCTAssertFalse(capture.isFocusEnabled)
        XCTAssertFalse(capture.isRageTapEnabled)

        preferences.module = moduleProxy.module

        let moduleCapture = moduleProxy.module.preferences.interactionCapture
        XCTAssertTrue(moduleCapture.isKeyboardEnabled)
        XCTAssertFalse(moduleCapture.isTouchEnabled)
        XCTAssertFalse(moduleCapture.isGestureEnabled)
        XCTAssertFalse(moduleCapture.isFocusEnabled)
        XCTAssertFalse(moduleCapture.isRageTapEnabled)

        moduleCapture.enableAll()
    }

    func testCaptureUseDuringRelinking() {
        let preferences = SessionReplayPreferences()
        let capture = preferences.interactionCapture
        let module = moduleProxy.module
        let queue = DispatchQueue(label: "sessionReplayInteractionCapture", attributes: .concurrent)
        let group = DispatchGroup()

        group.enter()
        queue.async {
            for _ in 0 ..< 1_000 {
                preferences.module = module
                preferences.module = nil
            }

            group.leave()
        }

        for index in 0 ..< 4 {
            group.enter()
            queue.async {
                for iteration in 0 ..< 1_000 {
                    capture.isGestureEnabled = (index + iteration).isMultiple(of: 2)
                    _ = capture.isGestureEnabled
                }

                group.leave()
            }
        }

        XCTAssertEqual(group.wait(timeout: .now() + 10), .success)

        preferences.module = module
        capture.disableAll()

        let moduleCapture = module.preferences.interactionCapture
        XCTAssertFalse(moduleCapture.isKeyboardEnabled)
        XCTAssertFalse(moduleCapture.isTouchEnabled)
        XCTAssertFalse(moduleCapture.isGestureEnabled)
        XCTAssertFalse(moduleCapture.isFocusEnabled)
        XCTAssertFalse(moduleCapture.isRageTapEnabled)

        moduleCapture.enableAll()
    }


    // MARK: - State

    func testState() {
        let state = moduleProxy.state

        XCTAssertNotNil(state.status)
        XCTAssertNotNil(state.isRecording)
    }


    // MARK: - Status

    func testStatus() {
        switch moduleProxy.state.status {
        case .recording:
            break

        case .notRecording(.notStarted):
            break

        case .notRecording(.stopped):
            break

        case .notRecording(.internalError):
            break

        case .notRecording(.swiftUIPreviewContext):
            break

        case .notRecording(.unsupportedPlatform):
            break

        case .notRecording(.storageLimitReached):
            break

        case .notRecording(.disabledBySampling):
            break
        }
    }


    // MARK: - Sensitivity

    func testSensitivity() {

        moduleProxy.sensitivity[UIView()] = true
        moduleProxy.sensitivity[UIView()] = false
        moduleProxy.sensitivity[UIView()] = nil

        moduleProxy.sensitivity[UIView.self] = true
        moduleProxy.sensitivity[UIView.self] = false
        moduleProxy.sensitivity[UIView.self] = nil

        moduleProxy.sensitivity
            .set(UIView(), true)
            .set(UIView(), false)
            .set(UIView(), nil)
            .set(UIView.self, true)
            .set(UIView.self, false)
            .set(UIView.self, nil)

        _ = moduleProxy.sensitivity[UIView()]
        _ = moduleProxy.sensitivity[UIView.self]
    }

    func testUIViewTypeSensitivityExtension() {
        let viewType = UIView.self

        moduleProxy.sensitivity[viewType] = true

        let isSensitive = moduleProxy.sensitivity[viewType]
        XCTAssertNotNil(isSensitive)
    }

    // MARK: - Custom Ids

    func testCustomIds() {
        moduleProxy.customIdentifiers
            .set(UIView(), "customId")
            .set(UIView(), nil)

        moduleProxy.customIdentifiers[UIView()] = "textCustomId"

        _ = moduleProxy.customIdentifiers[UIView()]
    }


    // MARK: - Rendering Mode

    func testRenderingModes() {
        let renderingMode = RenderingMode.default
        switch renderingMode {
        case .native:
            break

        case .wireframeOnly:
            break
        }
    }

    func testDefaultRenderingMode() {
        let defaultRenderingMode = RenderingMode.default

        XCTAssertEqual(defaultRenderingMode, .native)
    }


    // MARK: - Recording Masks

    func testRecordingMask() {
        var maskElements: [MaskElement] = []

        maskElements.append(MaskElement(rect: CGRect(x: 0, y: 0, width: 100, height: 100), type: .covering))
        maskElements.append(MaskElement(rect: CGRect(x: 50, y: 120, width: 100, height: 100), type: .erasing))

        let recordingMask = RecordingMask(elements: maskElements)
        moduleProxy.recordingMask = recordingMask
        _ = moduleProxy.recordingMask(recordingMask)

        XCTAssertNotNil(moduleProxy.recordingMask)
        XCTAssertEqual(moduleProxy.recordingMask, recordingMask)
    }

    func testEmptyRecordingMask() {
        let emptyRecordingMask = RecordingMask(elements: [])
        let filledRecordingMask = RecordingMask(
            elements: [
                MaskElement(rect: CGRect(x: 0, y: 0, width: 100, height: 100), type: .covering)
            ]
        )

        moduleProxy.recordingMask = emptyRecordingMask
        XCTAssertNil(moduleProxy.recordingMask)

        moduleProxy.recordingMask = filledRecordingMask
        XCTAssertNotNil(moduleProxy.recordingMask)

        moduleProxy.recordingMask?.elements.removeAll()
        XCTAssertNil(moduleProxy.recordingMask)
    }


    // MARK: - Agent session lifecycle

    func testSessionRotation() {
        let initialCount = moduleProxy.recording.snapshot.linkedRotations

        // The proxy observes with `queue: nil`, so its handler runs on this thread before
        // `post` returns. No wait is needed, and none should be added: during a wait,
        // agents left running by other tests can post their own session changes.
        postDidReset(newSessionId: Self.newSessionId, previousSessionId: Self.previousSessionId)

        // There should be processed one request to rotate session in module
        XCTAssertEqual(moduleProxy.recording.snapshot.linkedRotations, initialCount + 1)
    }

    func testSessionCreationAndEndAreNotRotations() {
        let initialCount = moduleProxy.recording.snapshot.linkedRotations

        // A new session, or a rotation after the background timeout, names no previous session
        postDidReset(newSessionId: Self.newSessionId, previousSessionId: nil)

        // A session that ended without a replacement names no new session
        postDidReset(newSessionId: nil, previousSessionId: Self.previousSessionId)

        XCTAssertEqual(moduleProxy.recording.snapshot.linkedRotations, initialCount)
    }


    // MARK: - Private methods

    private func postDidReset(newSessionId: String?, previousSessionId: String?) {
        NotificationCenter.default.post(
            name: DefaultSession.sessionDidResetNotification,
            object: newSessionId,
            userInfo: previousSessionId.map { [DefaultSession.previousSessionIdUserInfoKey: $0] }
        )
    }
}
