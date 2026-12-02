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

import CiscoSessionReplay
import Foundation

@testable import SplunkAgent

enum SessionReplayTestBuilderError: Error {
    case invalidFileURL
}

final class SessionReplayTestBuilder {

    // MARK: - Basic builds

    /// Builds the proxy with the actual Session Replay module.
    ///
    /// With `recordingControl`, the proxy makes its start, stop and cut calls there instead. The
    /// caller keeps it alive, as the proxy does not.
    static func buildDefault(
        recordingControl: (any SessionReplayRecordingControl)? = nil,
        hasCurrentSession: @escaping () -> Bool = { true }
    ) -> SplunkAgent.SessionReplay {
        let module = CiscoSessionReplay.SessionReplay.instance
        return SessionReplay(for: module, hasCurrentSession: hasCurrentSession, recordingControl: recordingControl)
    }


    // MARK: - Non-operational builds

    static func buildNonOperational() -> SessionReplayNonOperational {
        SessionReplayNonOperational()
    }


    // MARK: - Session replay data event

    static func buildDataEvent(userActivity: [Int] = []) throws -> SessionReplayDataEvent {
        let sampleVideoData = try Self.sampleVideoData()

        let sessionId = UUID().uuidString
        let scriptInstanceId = String(sessionId.prefix(upTo: sessionId.index(sessionId.startIndex, offsetBy: 16)))
        let timestamp = Date()
        let endTimestamp = Date()

        let chunkMetadata = Metadata(
            startUnixMs: Int(timestamp.timeIntervalSince1970 * 1_000.0),
            endUnixMs: Int(endTimestamp.timeIntervalSince1970 * 1_000.0)
        )

        return SessionReplayDataEvent(
            metadata: chunkMetadata,
            data: sampleVideoData,
            index: 1,
            sessionId: sessionId,
            scriptInstanceId: scriptInstanceId,
            userActivity: userActivity
        )
    }

    static func sampleVideoData() throws -> Data {
        #if SPM_TESTS
            let fileUrl = Bundle.module.url(forResource: "v", withExtension: "mp4")

        #else
            let bundle = Bundle(for: EventsTests.self)
            let fileUrl = bundle.url(forResource: "v", withExtension: "mp4")
        #endif

        guard let fileUrl else {
            throw SessionReplayTestBuilderError.invalidFileURL
        }

        return try Data(contentsOf: fileUrl)
    }
}
