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

import XCTest

@testable import SplunkAgent

extension SessionReplayProxyReentrancyTests {

    func testOffMainObserverStopReturnsBeforeStartFinishes() {
        let module = RecordingControlSpy()
        defer { withExtendedLifetime(module) {} }
        // The workers only use start() and stop(), which serialize their state in the proxy.
        let proxy = LockedValue(SessionReplayTestBuilder.buildDefault(recordingControl: module) { true })

        let observerQueue = DispatchQueue(label: "Replay status observer")
        let observerReturned = DispatchSemaphore(value: 0)
        let observerFinished = expectation(description: "The status observer returned")
        let returnedDuringStart = LockedValue(false)
        let callsWhenObserverReturned = LockedValue(-1)
        module.onNextCall(.start) {
            observerQueue.async {
                _ = proxy.value.stop()
                callsWhenObserverReturned.value = module.calls.count
                observerReturned.signal()
                observerFinished.fulfill()
            }
            returnedDuringStart.value = observerReturned.wait(timeout: .now() + 2) == .success
        }

        let startReturned = expectation(description: "The calling thread returned")
        DispatchQueue(label: "Replay app call")
            .async {
                _ = proxy.value.start()
                startReturned.fulfill()
            }
        wait(for: [observerFinished, startReturned], timeout: 5)

        XCTAssertTrue(returnedDuringStart.value)
        XCTAssertEqual(callsWhenObserverReturned.value, 1)
        XCTAssertEqual(module.kinds, [.start, .stop])
        XCTAssertEqual(module.overlaps, 0)
        XCTAssertFalse(module.isRecording)
    }
}
