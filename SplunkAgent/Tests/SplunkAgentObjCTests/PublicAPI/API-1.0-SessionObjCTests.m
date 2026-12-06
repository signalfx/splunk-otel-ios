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

#import <XCTest/XCTest.h>
#import "Builders/AgentTestBuilderObjC.h"

@import SplunkAgentObjC;

@interface API10SessionObjCTests : XCTestCase

@end


@implementation API10SessionObjCTests

// MARK: - API Tests

- (void)testSession {
    NSString *testName = @"sessionTest";
    
    // Touch `.session` property
    SPLKAgent *agent = [AgentTestBuilderObjC buildDefaultForTestNamed:testName];
    SPLKSession *session = agent.session;
    XCTAssertNotNil(session);

    // Properties (READ)
    SPLKSessionState *state = session.state;
    XCTAssertNotNil(state);

    // State properties (READ)
    NSString *currentSessionID = session.state.sessionID;
    XCTAssertNotNil(currentSessionID);
    XCTAssertEqual(currentSessionID.length, 32);
    XCTAssertGreaterThan(session.state.start, 0);
    XCTAssertGreaterThanOrEqual(session.state.lastActivity, session.state.start);

    double currentSamplingRate = session.state.samplingRate;
    XCTAssertEqual(currentSamplingRate, 1.0);
}

- (void)testSessionStateWithoutSessionBridgesToNilAndZero {
    __block SPLKAgent *agent;
    __block NSString *sessionID = @"not read";
    __block long long start = -1;
    __block long long lastActivity = -1;

    // Built off the main thread, the agent creates its session when the main queue next runs.
    // The main thread waits here, so these reads happen while there is no session.
    dispatch_semaphore_t read = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        agent = [AgentTestBuilderObjC buildDefaultForTestNamed:@"sessionWithoutSessionTest"];

        SPLKSessionState *state = agent.session.state;
        sessionID = state.sessionID;
        start = state.start;
        lastActivity = state.lastActivity;

        dispatch_semaphore_signal(read);
    });

    intptr_t waitResult = dispatch_semaphore_wait(read, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC));
    XCTAssertEqual(waitResult, 0);

    XCTAssertNil(sessionID);
    XCTAssertEqual(start, 0);
    XCTAssertEqual(lastActivity, 0);
}

@end
