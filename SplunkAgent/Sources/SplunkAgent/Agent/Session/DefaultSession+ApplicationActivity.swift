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

#if os(iOS) || os(tvOS) || os(visionOS)
    import UIKit
#endif

extension DefaultSession {

    /// Reads the application state.
    ///
    /// `.unknown` off the main thread, where UIKit must not be read, and before the application object
    /// exists, as in a SwiftUI `App.init`.
    static func currentApplicationActivity() -> ApplicationActivity {
        #if os(iOS) || os(tvOS) || os(visionOS)
            applicationActivity(
                onMainThread: Thread.isMainThread,
                sharedApplication: createdSharedApplication
            )
        #else
            .active
        #endif
    }

    #if os(iOS) || os(tvOS) || os(visionOS)

        /// Maps the state of `sharedApplication()`, which is called only when `onMainThread` is `true`.
        static func applicationActivity(
            onMainThread: Bool,
            sharedApplication: () -> UIApplication?
        ) -> ApplicationActivity {
            guard onMainThread else {
                return .unknown
            }

            return applicationActivity(of: sharedApplication())
        }

        /// Maps the state of `application`; no application object yet is `.unknown`.
        ///
        /// Call it on the main thread.
        static func applicationActivity(of application: UIApplication?) -> ApplicationActivity {
            guard let application else {
                return .unknown
            }

            return applicationActivity(of: application.applicationState)
        }

        /// Maps an application state; a state that UIKit adds later is `.unknown`.
        static func applicationActivity(of state: UIApplication.State) -> ApplicationActivity {
            switch state {
            case .active:
                return .active

            case .inactive:
                return .inactive

            case .background:
                return .background

            @unknown default:
                return .unknown
            }
        }

        /// The shared application, or `nil` before `UIApplicationMain` creates it.
        ///
        /// A SwiftUI `App.init` runs before then. `UIApplication.shared` is imported as non-optional,
        /// and its state read through `nil` is `0`, which is `.active`. Sending the selector through
        /// the Objective-C runtime keeps `nil` as `nil`.
        private static func createdSharedApplication() -> UIApplication? {
            let applicationClass: AnyObject = UIApplication.self
            let selector = #selector(getter: UIApplication.shared)

            // Sending a selector that the class does not answer would raise, so report no application.
            guard applicationClass.responds(to: selector) else {
                return nil
            }

            return applicationClass.perform(selector)?
                .takeUnretainedValue() as? UIApplication
        }

    #endif
}
