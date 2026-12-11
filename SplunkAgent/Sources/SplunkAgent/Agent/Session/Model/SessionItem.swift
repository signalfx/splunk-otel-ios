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

import Foundation

/// Represents information about the life of one unique session.
struct SessionItem: Codable, Equatable, Sendable {

    // MARK: - Public

    /// Identification of recorded session.
    let id: String

    /// The moment when the session started.
    let start: Date

    /// Marks this session as explicitly closed.
    var closed: Bool?

    /// The moment when this session was explicitly closed.
    ///
    /// This is optional so records created by older agent versions continue to decode. It is also `nil`
    /// when the session was closed at a time before its start, see ``close(at:)``.
    var end: Date?


    // MARK: - Initialization

    init(id: String, start: Date, closed: Bool? = nil, end: Date? = nil) {
        self.id = id
        self.start = start
        self.closed = closed
        self.end = end
    }


    // MARK: - Closing

    /// Marks the session closed and stores `timestamp` as its end.
    ///
    /// An end before the start, which a device clock set back gives, is not stored. The session would
    /// otherwise cover no time, and Session Replay data recorded in it would lose its session. The end
    /// stays unknown, and the session is bounded as a record of an earlier agent version is.
    mutating func close(at timestamp: Date) {
        closed = true
        end = timestamp >= start ? timestamp : nil
    }
}
