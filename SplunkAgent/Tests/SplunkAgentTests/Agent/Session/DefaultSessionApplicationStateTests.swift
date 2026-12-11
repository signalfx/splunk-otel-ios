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

import Foundation
import Testing
import UIKit

@testable import SplunkAgent

/// How `DefaultSession` reads the state of the shared application.
@Suite
struct DefaultSessionApplicationStateTests {

    /// On the main thread with an application object, the state of that object is the activity.
    @Test
    func mainThreadReadsTheStateOfTheApplication() {
        #expect(DefaultSession.applicationActivity(onMainThread: true) { .background } == .background)
    }

    /// `NSObject` has no `shared` getter, so it stands for a class that has no application object.
    @Test
    @MainActor
    func classWithoutSharedApplicationReadsNoApplication() {
        #expect(DefaultSession.createdSharedApplication(of: NSObject.self) == nil)
    }
}
