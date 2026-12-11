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

/// The application state as the session manager reads it at one moment.
///
/// `unknown` is reported off the main thread, where `UIApplication` must not be read, and before
/// the application object exists. Unlike ``AppState``, which records the lifecycle transitions that
/// the agent observes and reports them later, this is a single read of
/// `UIApplication.applicationState`.
enum ApplicationActivity {
    case active
    case inactive
    case background
    case unknown
}
