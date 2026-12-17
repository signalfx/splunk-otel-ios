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

@testable import SplunkAgent

/// Stands in for the API client of a test that must not make URL requests.
///
/// Every request fails at once, so a configuration handler built with it never changes its
/// configuration on its own.
struct FailingAPIClient: AgentAPIClient {

    // MARK: - Sending

    // The protocol requires `async`; this mock never suspends.
    // swiftlint:disable:next async_without_await
    func sendRequest(endpoint _: some Endpoint) async throws -> Data {
        throw APIClientError.sessionDataFailed
    }
}
