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

#if compiler(>=6.0)
    typealias ProtectedDataStateReader = @MainActor @Sendable () -> ProtectedDataState
#else
    typealias ProtectedDataStateReader = @Sendable () -> ProtectedDataState
#endif

/// Whether the app's protected data can be read, which decides what an empty read of the stored sessions means.
///
/// Before the first unlock after a restart, and while the system prewarms an app, `UserDefaults` reads nothing,
/// even when values are stored.
enum ProtectedDataState: Sendable {

    /// Protected data can be read, so an empty read means that nothing is stored.
    case available

    /// Protected data cannot be read yet, as before the first unlock after a restart.
    case unavailable

    /// The application object does not exist yet, as in a SwiftUI `App.init`.
    case notYetKnown


    // MARK: - Reading the state

    /// Reads the state from the shared application.
    ///
    /// Call it on the main thread. Outside a UIKit app, as in an app extension, a test runner or on macOS,
    /// there is no protected data to wait for, so the state is ``available``.
    #if compiler(>=6.0)
        @MainActor
    #endif
    static func current() -> Self {
        #if os(iOS) || os(tvOS) || os(visionOS)
            current(
                isAppBundle: Bundle.main.bundleURL.pathExtension == "app",
                isProtectedDataAvailable: { isSharedApplicationProtectedDataAvailable() }
            )
        #else
            .available
        #endif
    }

    /// Decides the state from what the shared application reports.
    ///
    /// - Parameters:
    ///   - isAppBundle: Whether the main bundle is an app, as opposed to an app extension or a test runner.
    ///   - isProtectedDataAvailable: Reads the application's `isProtectedDataAvailable`, or `nil` when there
    ///     is no application object yet. It is called only for an app bundle.
    ///
    /// - Returns: ``available`` outside an app, ``notYetKnown`` before the application object exists,
    ///   and otherwise what the application reports.
    static func current(isAppBundle: Bool, isProtectedDataAvailable: () -> Bool?) -> Self {
        guard isAppBundle else {
            return .available
        }

        guard let isAvailable = isProtectedDataAvailable() else {
            return .notYetKnown
        }

        return isAvailable ? .available : .unavailable
    }

    #if os(iOS) || os(tvOS) || os(visionOS)

        /// The shared application's `isProtectedDataAvailable`, or `nil` before `UIApplicationMain` creates it.
        #if compiler(>=6.0)
            @MainActor
        #endif
        static func isSharedApplicationProtectedDataAvailable() -> Bool? {
            sharedApplication()?.isProtectedDataAvailable
        }

        /// The shared application, or `nil` before `UIApplicationMain` creates it.
        ///
        /// `UIApplication.shared` is imported as non-optional, so it is read through the Objective-C runtime,
        /// which keeps `nil` as `nil`.
        #if compiler(>=6.0)
            @MainActor
        #endif
        private static func sharedApplication() -> UIApplication? {
            let applicationClass: AnyObject = UIApplication.self
            let selector = #selector(getter: UIApplication.shared)

            guard applicationClass.responds(to: selector) else {
                return nil
            }

            return applicationClass.perform(selector)?
                .takeUnretainedValue() as? UIApplication
        }

    #endif
}
