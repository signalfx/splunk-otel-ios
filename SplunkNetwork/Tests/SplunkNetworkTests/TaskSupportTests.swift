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
import XCTest

@testable import SplunkNetwork

final class TaskSupportTests: XCTestCase {

    func testProxyProbeStillDiscoversBaseTaskLifecycleMethods() {
        // A wrapper can forward to a URLSessionTask without belonging to its class hierarchy.
        let discovered = swizzledUrlSessionClasses(probeTaskClass: NSObject.self)

        XCTAssertEqual(discovered.filter { $0 === URLSessionTask.self }.count, 1)
    }

    func testLifecycleHooksCallEachOriginalWhenTaskOverridesCallSuper() {
        let task = ChildLifecycleTask()
        let setStateSelector = #selector(ParentLifecycleTask.recordState(_:))
        let resumeSelector = #selector(URLSessionTask.resume)

        for taskClass in [ChildLifecycleTask.self, ParentLifecycleTask.self] {
            URLSessionTask.installTaskHooks(on: taskClass, setStateSelector: setStateSelector, resumeSelector: resumeSelector)
        }

        task.resume()
        task.recordState(URLSessionTask.State.completed.rawValue)

        XCTAssertEqual(task.resumeCalls, ["child", "parent"])
        XCTAssertEqual(task.stateCalls, ["child", "parent"])
        XCTAssertEqual(task.recordedState, URLSessionTask.State.completed.rawValue)
    }

    func testIsSupportedTask_DataTask() throws {
        let session = URLSession.shared
        let url = try XCTUnwrap(URL(string: "https://example.com"))
        let task = session.dataTask(with: url)

        XCTAssertTrue(isSupportedTask(task: task))

        task.cancel()
    }

    func testIsSupportedTask_DownloadTask() throws {
        let session = URLSession.shared
        let url = try XCTUnwrap(URL(string: "https://example.com"))
        let task = session.downloadTask(with: url)

        XCTAssertTrue(isSupportedTask(task: task))

        task.cancel()
    }

    func testIsSupportedTask_UploadTask() throws {
        let session = URLSession.shared
        let url = try XCTUnwrap(URL(string: "https://example.com"))
        let data = Data()
        let task = session.uploadTask(with: URLRequest(url: url), from: data)

        XCTAssertTrue(isSupportedTask(task: task))

        task.cancel()
    }

    func testIsSupportedTask_StreamTask() {
        let session = URLSession.shared
        let task = session.streamTask(withHostName: "example.com", port: 443)

        // Stream tasks are not supported
        XCTAssertFalse(isSupportedTask(task: task))

        task.cancel()
    }
}

/// Test task with synchronous lifecycle methods and no session.
///
/// These fixtures restate URLSessionTask's Sendable conformance. All mutations occur
/// on the test thread, and the fixtures never cross a concurrency boundary.
private class ParentLifecycleTask: URLSessionTask, @unchecked Sendable {
    var resumeCalls: [String] = []
    var stateCalls: [String] = []
    private(set) var recordedState: Int?

    override dynamic func resume() {
        resumeCalls.append("parent")
    }

    @objc(setState:)
    dynamic func recordState(_ rawState: Int) {
        stateCalls.append("parent")
        recordedState = rawState
    }
}

private final class ChildLifecycleTask: ParentLifecycleTask, @unchecked Sendable {
    override func resume() {
        // Bound the recursion so a regression fails with a mismatched call sequence.
        guard resumeCalls.isEmpty else {
            return
        }

        resumeCalls.append("child")
        super.resume()
    }

    override func recordState(_ rawState: Int) {
        guard stateCalls.isEmpty else {
            return
        }

        stateCalls.append("child")
        super.recordState(rawState)
    }
}
