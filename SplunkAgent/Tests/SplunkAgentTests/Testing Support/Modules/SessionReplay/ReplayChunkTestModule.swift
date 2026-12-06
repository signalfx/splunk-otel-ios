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

import CiscoSessionReplay
import Foundation
import SplunkCommon
import SplunkSessionReplayProxy

@testable import SplunkAgent

/// A Session Replay stand-in that publishes the module's own chunk types and records the deletes the agent asks for.
///
/// The agent routes its `CiscoSessionReplay.Metadata` and `Data` to `DefaultEventManager.publishSessionReplay`,
/// as it does for the real module, and answers with `deleteData(for:)` when the module may delete a chunk.
final class ReplayChunkTestModule {

    // MARK: - Private

    /// Guards the stored properties, as the agent may call back on another thread.
    private let lock = NSLock()

    private var publishBlock: ((CiscoSessionReplay.Metadata, Data) -> Void)?
    private var storedDeletedMetadata: [CiscoSessionReplay.Metadata] = []
    private var storedOnDelete: ((CiscoSessionReplay.Metadata) -> Void)?


    // MARK: - Public

    /// The metadata of the chunks the agent asked to delete, in order.
    var deletedMetadata: [CiscoSessionReplay.Metadata] {
        lock.lock()
        defer { lock.unlock() }

        return storedDeletedMetadata
    }

    /// Called after each delete request, on the thread of the request.
    var onDelete: ((CiscoSessionReplay.Metadata) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }

            return storedOnDelete
        }
        set {
            lock.lock()
            defer { lock.unlock() }

            storedOnDelete = newValue
        }
    }


    // MARK: - Initialization

    init() {}


    // MARK: - Publishing

    /// Hands a finished chunk to the agent, as the module does when it closes a recording chunk.
    func publish(metadata: CiscoSessionReplay.Metadata, data: Data) {
        lock.lock()
        let block = publishBlock
        lock.unlock()

        block?(metadata, data)
    }
}


// MARK: - Module conformance

extension ReplayChunkTestModule: Module {

    // MARK: - Module types

    typealias Configuration = SessionReplayTestConfiguration
    typealias RemoteConfiguration = SessionReplayTestRemoteConfiguration

    typealias EventMetadata = CiscoSessionReplay.Metadata
    typealias EventData = Data


    // MARK: - Protocol compliance

    func install(
        with _: (any ModuleConfiguration)?,
        remoteConfiguration _: (any RemoteModuleConfiguration)?
    ) {}

    func onPublish(data block: @escaping (CiscoSessionReplay.Metadata, Data) -> Void) {
        lock.lock()
        defer { lock.unlock() }

        publishBlock = block
    }

    func deleteData(for metadata: any ModuleEventMetadata) {
        guard let metadata = metadata as? CiscoSessionReplay.Metadata else {
            return
        }

        lock.lock()
        storedDeletedMetadata.append(metadata)
        let onDelete = storedOnDelete
        lock.unlock()

        onDelete?(metadata)
    }
}
