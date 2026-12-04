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

internal import CiscoLogger
internal import CiscoSessionReplay
import Foundation
internal import SplunkCommon
internal import SplunkCustomTracking
internal import SplunkOpenTelemetry

#if canImport(SplunkCrashReports)
    internal import SplunkCrashReports
#endif

/// Default Event Manager instantiates LogEventProcessor for sending logs, instantiates TraceProcessor for sending traces.
///
/// Default event manager also takes care of sending Session Pulse events, and makes sure Session Start events are not duplicated.
class DefaultEventManager: AgentEventManager {

    // MARK: - Types

    /// Container for event processors.
    struct Processors {
        let logEventProcessor: LogEventProcessor
        let sessionReplayProcessor: OTLPSessionReplayEventProcessor
        let traceProcessor: OTLPTraceProcessor
    }

    // MARK: - Constants

    /// Interval for sending pulse events (5 minutes).
    let pulseEventInterval: TimeInterval = 300

    /// Time limit for writing an event's span to disk when it is sent with `persistImmediately`.
    static let immediatePersistenceTimeout: TimeInterval = 2

    // MARK: - Private properties (concrete types for endpoint updates)

    /// Event processor (internal for endpoint updates).
    private let storedLogEventProcessor: LogEventProcessor

    /// Session Replay processor (stored as concrete type for endpoint updates).
    ///
    /// Always created at init — operates in pending mode when no endpoint is configured.
    private var storedSessionReplayProcessor: OTLPSessionReplayEventProcessor

    /// Trace processor (stored as concrete type for endpoint updates).
    private let storedTraceProcessor: OTLPTraceProcessor

    // MARK: - Protocol conformance properties

    /// Event processor to process Logs and Events.
    var logEventProcessor: LogEventProcessor {
        storedLogEventProcessor
    }

    /// Trace processor to process Traces.
    var traceProcessor: TraceProcessor {
        storedTraceProcessor
    }

    // MARK: - Internal properties

    /// Session Replay processor accessor for endpoint updates.
    var sessionReplayProcessor: OTLPSessionReplayEventProcessor {
        storedSessionReplayProcessor
    }

    var sessionReplayIndexer: EventIndexer
    var sessionReplayMemorizer: EventMemorizer
    let userActivityCollector = UserActivityCollector()

    /// Agent reference.
    unowned let agent: SplunkRum

    /// Stored configuration for updating endpoint later.
    var configuration: any AgentConfigurationProtocol

    /// Logger.
    var logger: LogAgent {
        agent.logger
    }

    /// Internal access to concrete trace processor for endpoint updates.
    var concreteTraceProcessor: OTLPTraceProcessor {
        storedTraceProcessor
    }

    // MARK: - Initialization

    required init(with configuration: any AgentConfigurationProtocol, agent: SplunkRum) throws {
        self.agent = agent
        self.configuration = configuration
        sessionReplayIndexer = SessionReplayEventIndexer(named: "replay")
        sessionReplayMemorizer = SessionReplayEventMemorizer(named: "replay")

        // Extract endpoint info if available
        let traceUrl = configuration.endpoint?.traceEndpoint
        let sessionReplayUrl = configuration.endpoint?.sessionReplayEndpoint
        let accessToken = configuration.endpoint?.rumAccessToken

        // Initialize processors (they will cache data if endpoint is nil)
        let processors = Self.createProcessors(
            traceUrl: traceUrl,
            sessionReplayUrl: sessionReplayUrl,
            accessToken: accessToken,
            configuration: configuration,
            agent: agent
        )

        storedLogEventProcessor = processors.logEventProcessor
        storedSessionReplayProcessor = processors.sessionReplayProcessor
        storedTraceProcessor = processors.traceProcessor

        // Log the endpoint status
        if let traceUrl {
            logger.log(level: .info, isPrivate: false) {
                "Using trace url: \(traceUrl)"
            }
        }
        else {
            logger.log(level: .info, isPrivate: false) {
                "No endpoint configured. Spans will be cached and sent when endpoint is configured."
            }
        }
    }

    // MARK: - Module Events

    func publish(data: any ModuleEventData, metadata: any ModuleEventMetadata, completion: @escaping (Bool) -> Void) {
        // swiftformat:disable consistentSwitchCaseSpacing, blankLineAfterSwitchCase

        // Create and send an Event based on modules' metadata and data types
        switch (metadata, data) {

        // Session Replay module data
        case let (metadata as Metadata, data as Data):
            publishSessionReplay(data: data, metadata: metadata, completion: completion)

        // Crash Reports module data
        #if canImport(SplunkCrashReports)

            case let (metadata as CrashReportsMetadata, data as String):
                publishCrashReports(data: data, metadata: metadata, completion: completion)
        #endif

        // Custom Tracking module data
        case let (metadata as CustomTrackingMetadata, data as CustomTrackingData):
            publishCustomTracking(data: data, metadata: metadata, completion: completion)

        // Unknown module data
        default:
            logger.log(level: .error, isPrivate: false) {
                "Missing Event for module published metadata: \(metadata), data: \(data)"
            }

            completion(false)
        }
    }

    /// Sends a Session Replay data chunk under the session that covers its start.
    ///
    /// The start is looked up at the chunk's millisecond precision, see ``sessionId(forReplayChunkStartingAt:)``.
    /// The completion tells the module what to do with the chunk. `true` lets it delete the chunk: the processor
    /// accepted the chunk, or no session covers it (see ``skipUncoveredSessionReplay(metadata:completion:)``).
    /// `false` keeps it, and the module publishes it again at the next run. For a chunk that no session covers,
    /// the completion is called synchronously, inside the module's publish call.
    private func publishSessionReplay(data: Data, metadata: Metadata, completion: @escaping (Bool) -> Void) {
        guard let sessionId = sessionId(forReplayChunkStartingAt: metadata.startUnixMs)
        else {
            skipUncoveredSessionReplay(metadata: metadata, completion: completion)

            return
        }

        // Prepare and send `isRecording` event (if was not yet send)
        Task {
            if await sessionReplayMemorizer.isReady {
                await emitSessionReplayRecordingEvent(at: metadata.timestamp, sessionId: sessionId)
            }
        }

        // Prepare and send the event as a separate transaction
        Task {
            guard
                await sessionReplayIndexer.isReady,
                let eventIndex = await prepareSessionReplayIndex(sessionId: sessionId, timestamp: metadata.timestamp)
            else {
                completion(false)

                return
            }

            // Use scriptInstanceId as a 16 character substring of a sessionId
            let scriptInstanceId = String(sessionId.prefix(upTo: sessionId.index(sessionId.startIndex, offsetBy: 16)))

            let flush = userActivityCollector.flush(startMs: metadata.startUnixMs, endMs: metadata.endUnixMs)

            let event = SessionReplayDataEvent(
                metadata: metadata,
                data: data,
                index: eventIndex,
                sessionId: sessionId,
                scriptInstanceId: scriptInstanceId,
                userActivity: flush.timestamps
            )

            // Indexed replay data handed to its processor is telemetry of this session
            agent.currentSession.trackAcceptedTelemetry(forSessionId: sessionId)

            sessionReplayProcessor.sendEvent(event: event, immediateProcessing: false) { [weak self] processed in
                if processed {
                    self?.removeSessionReplayIndex(sessionId: sessionId, timestamp: metadata.timestamp)
                }
                else {
                    // Return timestamps to the collector so they are included on retry.
                    // The generation guards against a stop/reset that happened while the
                    // send was in flight — restore is a no-op in that case.
                    self?.userActivityCollector.restore(flush.timestamps, generation: flush.generation)
                }
                completion(processed)
            }
        }
    }

    /// Skips sending a Session Replay data chunk whose start no session covers.
    ///
    /// A new session starts at the time it is created, and a stored session's start never changes, so no
    /// later session can cover the chunk: the module may delete it. Two conditions: the device clock is not
    /// set back to before the chunk, and the maximum session length, which sets each session's window and is
    /// not stored with the sessions (4 hours today), does not grow at a later run.
    ///
    /// This holds only when the stored sessions were read at start. Otherwise an earlier session may still
    /// cover the chunk, so the module keeps it in this run. A later run decides with the sessions it reads
    /// then. This run does not write over the earlier sessions it could not read (see ``SessionsModel``), so
    /// that later run still finds them.
    private func skipUncoveredSessionReplay(metadata: Metadata, completion: @escaping (Bool) -> Void) {
        // The user activity inside the chunk's bounds can be sent only with this chunk. A kept chunk is offered
        // again only in a later run, whose collector does not hold this activity. Activity on a bound stays for
        // the neighboring chunk, which shares that millisecond.
        userActivityCollector.discardTimestamps(after: metadata.startUnixMs, before: metadata.endUnixMs)

        let canDelete = agent.currentSession.didReadStoredSessions

        let message =
            canDelete
            ? "No session covers this Session Replay chunk, so the agent asks the module to delete it."
            : "No session covers this Session Replay chunk, but the stored sessions were not read at launch, so the module keeps it."

        logger.log(level: .debug, isPrivate: false) {
            message
        }

        completion(canDelete)
    }

    #if canImport(SplunkCrashReports)
        private func publishCrashReports(data: String, metadata: CrashReportsMetadata, completion: @escaping (Bool) -> Void) {
            let sessionId = agent.session.sessionId(for: metadata.timestamp)
            let event = CrashReportsDataEvent(metadata: metadata, data: data, sessionID: sessionId)

            logEventProcessor.sendEvent(
                event: event,
                immediateProcessing: true,
                completion: completion
            )
        }
    #endif

    private func publishCustomTracking(data: CustomTrackingData, metadata: CustomTrackingMetadata, completion: @escaping (Bool) -> Void) {
        // A custom event or error takes the session that is current when it is published, not the one found
        // for its timestamp. A device clock set back into an ended session would otherwise leave the event in
        // that session or with none. Session Replay chunks and crash reports keep the timestamp lookup.
        let sessionId = agent.currentSession.currentSessionId
        let event = CustomTrackingDataEvent(metadata: metadata, data: data, sessionId: sessionId)

        logEventProcessor.sendEvent(
            event: event,
            immediateProcessing: false,
            completion: completion
        )
    }

    private func emitSessionReplayRecordingEvent(at timestamp: Date, sessionId: String) async {
        do {
            // Send event if it has not yet been sent for this session
            if try await sessionReplayMemorizer.checkAndMarkIfNeeded(eventKey: sessionId) {
                let event = SessionReplayRefreshEvent(
                    timestamp: timestamp,
                    sessionId: sessionId
                )

                agent.eventManager?.sendEvent(event, persistImmediately: false)
            }
        }
        catch {
            logger.log(level: .debug, isPrivate: false) {
                "Failed to check `isRecording` event status for Session Replay (sessionId: \(sessionId)): \(error)"
            }
        }
    }


    // MARK: - Internal events

    func sendEvent(_ event: AgentEvent, persistImmediately: Bool) {
        logEventProcessor.sendEvent(
            event: event,
            immediateProcessing: false
        ) { [weak self] _ in
            // The event's span is in the batch now. This callback runs on the main queue,
            // so the write does not run once the app is terminating.
            guard persistImmediately, let self else {
                return
            }

            concreteTraceProcessor.persistBufferedSpans(timeout: Self.immediatePersistenceTimeout) { _ in }
        }
    }
}


// MARK: - Session Replay Utils

extension DefaultEventManager {

    /// The session that covers a Session Replay chunk's start, at the chunk's millisecond precision.
    ///
    /// The module gives a chunk's start in whole milliseconds, cut down from the real start, so the real start
    /// can be anywhere in that millisecond. A session covers the chunk when it covers part of that millisecond:
    /// the newest session that started by the end of the millisecond and is still open then, or else the
    /// session that is open at its beginning and whose window ends inside it. Other callers of the lookup keep
    /// full precision. Nothing here converts to an integer, so no start value can trap.
    ///
    /// - Parameter startUnixMs: The chunk's start, in whole milliseconds since 1970.
    ///
    /// - Returns: The covering session's identifier, or `nil` when no session covers the millisecond.
    private func sessionId(forReplayChunkStartingAt startUnixMs: Int) -> String? {
        let millisecondStart = Date(timeIntervalSince1970: Double(startUnixMs) / 1_000)
        // The lookup counts a session's start and end as covered, so the millisecond ends at its last instant.
        let millisecondEnd = Date(timeIntervalSince1970: ((Double(startUnixMs) + 1) / 1_000).nextDown)

        return agent.session.sessionId(for: millisecondEnd) ?? agent.session.sessionId(for: millisecondStart)
    }

    func prepareSessionReplayIndex(sessionId: String, timestamp: Date) async -> Int? {
        do {
            return try await sessionReplayIndexer.prepareIndex(
                sessionId: sessionId,
                eventTimestamp: timestamp
            )
        }
        catch {
            logger.log(level: .debug, isPrivate: false) {
                "Preparing the index for the Session Replay event ended with an error: \(error)"
            }
        }

        return nil
    }

    func removeSessionReplayIndex(sessionId: String, timestamp: Date) {
        Task {
            do {
                try await sessionReplayIndexer.removeIndex(
                    sessionId: sessionId,
                    eventTimestamp: timestamp
                )
            }
            catch {
                logger.log(level: .debug, isPrivate: false) {
                    "Removing the index for the Session Replay event ended with an error: \(error)"
                }
            }
        }
    }
}
