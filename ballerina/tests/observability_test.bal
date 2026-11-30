// Copyright (c) 2026, WSO2 LLC. (http://www.wso2.com).
//
// WSO2 LLC. licenses this file to you under the Apache License,
// Version 2.0 (the "License"); you may not use this file except
// in compliance with the License.
// You may obtain a copy of the License at
//
// http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing,
// software distributed under the License is distributed on an
// "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY
// KIND, either express or implied.  See the License for the
// specific language governing permissions and limitations
// under the License.

import ballerina/crypto;
import ballerina/http;
import ballerina/io;
import ballerina/lang.runtime;
import ballerina/observe;
import ballerina/test;
import ballerina/url;

const OBS_TEST_PORT = 9192;
const OBS_TEST_BASE_PATH = "obs";

// Only `SmsStatusService` is attached, so call status callbacks reach a dispatcher with no service for them
listener Listener obsTestListener = check new ({
    webhookSecret: TRIGGER_TEST_SECRET,
    webhookBaseUrl: TRIGGER_TEST_WEBHOOK_BASE_URL
}, OBS_TEST_PORT);

final http:Client obsClient = check new (string `http://localhost:${OBS_TEST_PORT}`);

service SmsStatusService /obs on obsTestListener {
    isolated remote function onAccepted(SmsStatusChangeEventWrapper payload) returns error? {}
    isolated remote function onQueued(SmsStatusChangeEventWrapper payload) returns error? {}
    isolated remote function onSending(SmsStatusChangeEventWrapper payload) returns error? {}
    isolated remote function onSent(SmsStatusChangeEventWrapper payload) returns error? {}
    isolated remote function onFailed(SmsStatusChangeEventWrapper payload) returns error? {}
    isolated remote function onDelivered(SmsStatusChangeEventWrapper payload) returns error? {}
    isolated remote function onUndelivered(SmsStatusChangeEventWrapper payload) returns error? {}
    isolated remote function onReceiving(SmsStatusChangeEventWrapper payload) returns error? {}
    isolated remote function onReceived(SmsStatusChangeEventWrapper payload) returns error? {}
    isolated remote function onScheduled(SmsStatusChangeEventWrapper payload) returns error? {}
    isolated remote function onRead(SmsStatusChangeEventWrapper payload) returns error? {}
    isolated remote function onCanceled(SmsStatusChangeEventWrapper payload) returns error? {}
    isolated remote function onPartiallyDelivered(SmsStatusChangeEventWrapper payload) returns error? {}
}

final readonly & ListenerEndpoint TEST_ENDPOINT = {serverAddress: "0.0.0.0", serverPort: TRIGGER_TEST_PORT.toString()};
final readonly & EventContext SMS_EVENT = eventContext(TEST_ENDPOINT, "", CHANNEL_SMS_STATUS);
final readonly & EventContext CALL_EVENT = eventContext(TEST_ENDPOINT, "", CHANNEL_CALL_STATUS);
final readonly & EventContext OBS_CALL_EVENT = eventContext({serverAddress: "0.0.0.0",
    serverPort: OBS_TEST_PORT.toString()}, OBS_TEST_BASE_PATH, CHANNEL_CALL_STATUS);

function fixtureParams(string fixtureName) returns map<string>|error {
    json fixture = check io:fileReadJson(string `${TRIGGER_PAYLOAD_DIR}/${fixtureName}.json`);
    map<json> fields = check fixture.ensureType();
    map<string> params = {};
    foreach var [name, value] in fields.entries() {
        params[name] = value.toString();
    }
    return params;
}

function formBody(map<string> params) returns byte[]|error {
    string[] encodedPairs = [];
    foreach var [name, value] in params.entries() {
        encodedPairs.push(check url:encode(name, "UTF-8") + "=" + check url:encode(value, "UTF-8"));
    }
    return string:'join("&", ...encodedPairs).toBytes();
}

function twilioSignature(string path, map<string> params) returns string|error {
    string sorted = "";
    foreach string name in params.keys().sort() {
        sorted += name + params.get(name);
    }
    byte[] digest = check crypto:hmacSha1(string `${TRIGGER_TEST_WEBHOOK_BASE_URL}${path}${sorted}`.toBytes(),
            TRIGGER_TEST_SECRET.toBytes());
    return digest.toBase64();
}

function postCallback(http:Client httpClient, string path, map<string> params, string? signature = ())
        returns [http:Response, int]|error {
    byte[] body = check formBody(params);
    string signatureValue = signature ?: check twilioSignature(path, params);
    http:Response response = check httpClient->post(path, body, {"X-Twilio-Signature": signatureValue},
            "application/x-www-form-urlencoded");
    return [response, body.length()];
}

function counterValue(string name, map<string> tags) returns int {
    observe:Counter|observe:Gauge? metric = observe:lookupMetric(name, tags);
    return metric is observe:Counter ? metric.getValue() : 0;
}

function eventCount(EventContext context, string stage, string outcome, string reason, string handlerName)
        returns int => counterValue(METRIC_EVENTS, eventTotalTags(context, stage, outcome, reason, handlerName));

function bytesCount(EventContext context) returns int =>
    counterValue(METRIC_EVENT_BYTES_TRANSFERRED, bytesTransferredTags(context));

// The dispatcher answers before it hands the callback to the handler, so the `received` count can lag the response
function waitForEventCount(EventContext context, string stage, string outcome, string reason, string handlerName,
        int expected) returns int {
    int count = eventCount(context, stage, outcome, reason, handlerName);
    foreach int i in 0 ..< 40 {
        if count >= expected {
            break;
        }
        runtime:sleep(0.05);
        count = eventCount(context, stage, outcome, reason, handlerName);
    }
    // Let the handler finish, so that it does not fire during the next test
    runtime:sleep(0.1);
    return count;
}

function confirmedTotal(EventContext context, string handlerName) returns int {
    int total = 0;
    foreach string outcome in [OUTCOME_DELIVERED, OUTCOME_READ, OUTCOME_UNDELIVERED, OUTCOME_FAILED] {
        total += eventCount(context, STAGE_CONFIRMED, outcome, NONE, handlerName);
    }
    return total;
}

@test:Config {groups: ["observability"]}
function testMetricsAreEnabledForTests() {
    test:assertTrue(observe:isMetricsEnabled(), "tests/Config.toml should enable metrics");
}

@test:Config {groups: ["observability"]}
function testSettledOutcome() {
    test:assertEquals(settledOutcome(200), "accepted");
    test:assertEquals(settledOutcome(204), "accepted");
    test:assertEquals(settledOutcome(400), "rejected");
    test:assertEquals(settledOutcome(401), "rejected");
    test:assertEquals(settledOutcome(404), "rejected");
    test:assertEquals(settledOutcome(302), "rejected");
    test:assertEquals(settledOutcome(500), "released");
    test:assertEquals(settledOutcome(503), "released");
}

@test:Config {groups: ["observability"]}
function testConfirmedOutcomeOfMessageStatuses() {
    test:assertEquals(confirmedOutcome(CHANNEL_SMS_STATUS, "delivered"), "delivered");
    test:assertEquals(confirmedOutcome(CHANNEL_SMS_STATUS, "read"), "read");
    test:assertEquals(confirmedOutcome(CHANNEL_SMS_STATUS, "undelivered"), "undelivered");
    test:assertEquals(confirmedOutcome(CHANNEL_SMS_STATUS, "failed"), "failed");
    foreach string status in ["accepted", "scheduled", "queued", "sending", "sent", "canceled", "receiving",
            "received", "partially_delivered", "unknown"] {
        test:assertEquals(confirmedOutcome(CHANNEL_SMS_STATUS, status), (), status);
    }
}

@test:Config {groups: ["observability"]}
function testConfirmedOutcomeOfCallStatuses() {
    test:assertEquals(confirmedOutcome(CHANNEL_CALL_STATUS, "completed"), "delivered");
    test:assertEquals(confirmedOutcome(CHANNEL_CALL_STATUS, "busy"), "undelivered");
    test:assertEquals(confirmedOutcome(CHANNEL_CALL_STATUS, "no-answer"), "undelivered");
    test:assertEquals(confirmedOutcome(CHANNEL_CALL_STATUS, "failed"), "failed");
    foreach string status in ["initiated", "queued", "ringing", "in-progress", "canceled", "delivered"] {
        test:assertEquals(confirmedOutcome(CHANNEL_CALL_STATUS, status), (), status);
    }
}

@test:Config {groups: ["observability"]}
function testHandlerFunctionMatchesTheDispatcher() returns error? {
    foreach [string, string, string] [channel, fixture, expected] in [
        [CHANNEL_CALL_STATUS, "callStatus/in-progress", "onInProgress"],
        [CHANNEL_CALL_STATUS, "callStatus/no-answer", "onNoAnswer"],
        [CHANNEL_SMS_STATUS, "smsStatus/partially_delivered", "onPartiallyDelivered"],
        [CHANNEL_SMS_STATUS, "smsStatus/delivered", "onDelivered"]
    ] {
        map<string> params = check fixtureParams(fixture);
        string status = params.get(channel == CHANNEL_CALL_STATUS ? "CallStatus" : "MessageStatus");
        test:assertEquals(handlerFunction(channel, status), expected, fixture);
    }
    test:assertEquals(CALL_STATUS_HANDLERS.length(), 9);
    test:assertEquals(SMS_STATUS_HANDLERS.length(), 13);
    test:assertEquals(handlerFunction(CHANNEL_CALL_STATUS, "delivered"), ());
    test:assertEquals(handlerFunction(CHANNEL_SMS_STATUS, "in-progress"), ());
}

@test:Config {groups: ["observability"]}
function testEventContextTemplates() {
    test:assertEquals(SMS_EVENT.template, "/smsStatus");
    test:assertEquals(CALL_EVENT.template, "/callStatus");
    test:assertEquals(OBS_CALL_EVENT.template, "/obs/callStatus");
    test:assertEquals(eventContext(TEST_ENDPOINT, "a/b", CHANNEL_SMS_STATUS).template, "/a/b/smsStatus");
    test:assertEquals(channelOf("CallStatusService"), CHANNEL_CALL_STATUS);
    test:assertEquals(channelOf("SmsStatusService"), CHANNEL_SMS_STATUS);
}

@test:Config {groups: ["observability"]}
function testResolveListenerEndpoint() returns error? {
    http:Listener httpListener = check new (9193);
    test:assertEquals(resolveListenerEndpoint(httpListener), {serverAddress: "0.0.0.0", serverPort: "9193"});
    http:Listener localListener = check new (9194, host = "LocalHost");
    test:assertEquals(resolveListenerEndpoint(localListener), {serverAddress: "localhost", serverPort: "9194"});
}

@test:Config {groups: ["observability"]}
function testEventTotalTags() {
    map<string> tags = eventTotalTags(SMS_EVENT, STAGE_RECEIVED, OUTCOME_SUCCESS, NONE, "onDelivered");
    test:assertEquals(tags, {
        "module": "twilio.trigger",
        "protocol": "http_webhook",
        "type": "listener",
        "server.address": "0.0.0.0",
        "server.port": "9091",
        "destination.template": "/smsStatus",
        "destination.kind": "endpoint",
        "consumer.group": "none",
        "destination.partition": "none",
        "event.stage": "received",
        "event.outcome": "success",
        "event.outcome_reason": "none",
        "handler.name": "onDelivered",
        "event.type": "notification",
        "event.backfill": "none"
    });
    // Every stage carries the same keys
    test:assertEquals(eventTotalTags(CALL_EVENT, STAGE_SETTLED, OUTCOME_REJECTED, NONE, NONE).keys().sort(),
            tags.keys().sort());
    test:assertEquals(eventTotalTags(CALL_EVENT, STAGE_CONFIRMED, OUTCOME_FAILED, NONE, NONE).keys().sort(),
            tags.keys().sort());
}

@test:Config {groups: ["observability"]}
function testBytesTransferredAndDatabindingTags() {
    test:assertEquals(bytesTransferredTags(CALL_EVENT), {
        "module": "twilio.trigger",
        "protocol": "http_webhook",
        "type": "listener",
        "server.address": "0.0.0.0",
        "server.port": "9091",
        "destination.template": "/callStatus",
        "destination.kind": "endpoint",
        "direction": "inbound"
    });
    map<string> databinding = databindingTags(CALL_EVENT, "onBusy", NONE);
    test:assertEquals(databinding["handler.name"], "onBusy");
    test:assertEquals(databinding["error.type"], "none");
    test:assertEquals(runtimeContextTags(OBS_CALL_EVENT), {
        "module": "twilio.trigger",
        "protocol": "http_webhook",
        "type": "listener",
        "destination.template": "/obs/callStatus"
    });
}

type TestBindingError distinct error;

@test:Config {groups: ["observability"]}
function testRejectionReasonAndErrorType() {
    test:assertEquals(rejectionReason(error("Unauthorized: Signature Mismatch")), "signature_invalid");
    test:assertEquals(rejectionReason(error("Unauthorized: Missing Signature Header")), "signature_invalid");
    test:assertEquals(rejectionReason(error("Malformed form body")), "validation_failed");
    test:assertEquals(errorTypeName(error("plain")), "error");
    test:assertEquals(errorTypeName(error TestBindingError("named")), "TestBindingError");
}

@test:Config {groups: ["observability"]}
function testCallbackSpanTags() returns error? {
    test:assertEquals(callbackSpanTags(CALL_EVENT, check fixtureParams("callStatus/completed")), {
        "event.id": "CAxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx",
        "vendor.event_type": "completed",
        "event.created": "1793009730000"
    });
    // The carrier's done date of a message has no time zone, so it is not used
    test:assertEquals(callbackSpanTags(SMS_EVENT, check fixtureParams("smsStatus/delivered")), {
        "event.id": "SM1342fe1b2c904d1ab04f0fc7a58abca9",
        "vendor.event_type": "delivered"
    });
    test:assertEquals(callbackSpanTags(CALL_EVENT, {"CallStatus": "ringing", "Timestamp": "not a date"}),
            {"vendor.event_type": "ringing"});
    test:assertEquals(epochMillis("Mon, 26 Oct 2026 10:15:30 +0000"), 1793009730000);
    test:assertEquals(epochMillis(""), ());
}

@test:Config {groups: ["observability"]}
function testNoTagCarriesPhoneNumbersOrAccount() returns error? {
    foreach string fixture in ["callStatus/completed", "smsStatus/delivered", "smsStatus/failed"] {
        map<string> params = check fixtureParams(fixture);
        EventContext context = fixture.startsWith("call") ? CALL_EVENT : SMS_EVENT;
        map<string>[] tagSets = [
            callbackSpanTags(context, params),
            eventTotalTags(context, STAGE_RECEIVED, OUTCOME_SUCCESS, NONE, NONE),
            bytesTransferredTags(context),
            runtimeContextTags(context)
        ];
        foreach map<string> tags in tagSets {
            foreach string value in tags {
                foreach string sensitive in ["AccountSid", "From", "To", "Called", "Caller"] {
                    string? sensitiveValue = params[sensitive];
                    if sensitiveValue is string {
                        test:assertFalse(value.includes(sensitiveValue), string `${fixture}: ${value}`);
                    }
                }
                test:assertFalse(value.includes(TRIGGER_TEST_SECRET), value);
            }
        }
    }
}

@test:Config {groups: ["observability"]}
function testDeliveredMessageIsReceivedSettledAndConfirmed() returns error? {
    int received = eventCount(SMS_EVENT, STAGE_RECEIVED, OUTCOME_SUCCESS, NONE, "onDelivered");
    int settled = eventCount(SMS_EVENT, STAGE_SETTLED, OUTCOME_ACCEPTED, NONE, "onDelivered");
    int confirmed = eventCount(SMS_EVENT, STAGE_CONFIRMED, OUTCOME_DELIVERED, NONE, "onDelivered");
    int bytes = bytesCount(SMS_EVENT);

    [http:Response, int] [response, size] = check postCallback(triggerClient, "/smsStatus",
            check fixtureParams("smsStatus/delivered"));
    test:assertEquals(response.statusCode, http:STATUS_OK);

    test:assertEquals(waitForEventCount(SMS_EVENT, STAGE_RECEIVED, OUTCOME_SUCCESS, NONE, "onDelivered",
            received + 1), received + 1);
    test:assertEquals(eventCount(SMS_EVENT, STAGE_SETTLED, OUTCOME_ACCEPTED, NONE, "onDelivered"), settled + 1);
    test:assertEquals(eventCount(SMS_EVENT, STAGE_CONFIRMED, OUTCOME_DELIVERED, NONE, "onDelivered"), confirmed + 1);
    test:assertEquals(bytesCount(SMS_EVENT), bytes + size);
}

@test:Config {groups: ["observability"]}
function testNonTerminalStatusIsNotConfirmed() returns error? {
    int received = eventCount(SMS_EVENT, STAGE_RECEIVED, OUTCOME_SUCCESS, NONE, "onSent");
    int confirmed = confirmedTotal(SMS_EVENT, "onSent");
    [http:Response, int] [response, _] = check postCallback(triggerClient, "/smsStatus",
            check fixtureParams("smsStatus/sent"));
    test:assertEquals(response.statusCode, http:STATUS_OK);
    test:assertEquals(waitForEventCount(SMS_EVENT, STAGE_RECEIVED, OUTCOME_SUCCESS, NONE, "onSent", received + 1),
            received + 1);
    test:assertEquals(confirmedTotal(SMS_EVENT, "onSent"), confirmed);
}

@test:Config {groups: ["observability"]}
function testCallStatusConfirmations() returns error? {
    foreach [string, string, string] [status, handler, outcome] in [
        ["completed", "onCompleted", OUTCOME_DELIVERED],
        ["busy", "onBusy", OUTCOME_UNDELIVERED],
        ["no-answer", "onNoAnswer", OUTCOME_UNDELIVERED],
        ["failed", "onFailed", OUTCOME_FAILED]
    ] {
        int confirmed = eventCount(CALL_EVENT, STAGE_CONFIRMED, outcome, NONE, handler);
        int received = eventCount(CALL_EVENT, STAGE_RECEIVED, OUTCOME_SUCCESS, NONE, handler);
        [http:Response, int] [response, _] = check postCallback(triggerClient, "/callStatus",
                check fixtureParams(string `callStatus/${status}`));
        test:assertEquals(response.statusCode, http:STATUS_OK, status);
        test:assertEquals(waitForEventCount(CALL_EVENT, STAGE_RECEIVED, OUTCOME_SUCCESS, NONE, handler, received + 1),
                received + 1, status);
        test:assertEquals(eventCount(CALL_EVENT, STAGE_CONFIRMED, outcome, NONE, handler), confirmed + 1, status);
    }
    foreach [string, string] [status, handler] in [["ringing", "onRinging"], ["canceled", "onCanceled"]] {
        int confirmed = confirmedTotal(CALL_EVENT, handler);
        int received = eventCount(CALL_EVENT, STAGE_RECEIVED, OUTCOME_SUCCESS, NONE, handler);
        _ = check postCallback(triggerClient, "/callStatus", check fixtureParams(string `callStatus/${status}`));
        test:assertEquals(waitForEventCount(CALL_EVENT, STAGE_RECEIVED, OUTCOME_SUCCESS, NONE, handler, received + 1),
                received + 1, status);
        test:assertEquals(confirmedTotal(CALL_EVENT, handler), confirmed, status);
    }
}

@test:Config {groups: ["observability"]}
function testBadSignatureIsSkippedAndRejected() returns error? {
    int received = eventCount(SMS_EVENT, STAGE_RECEIVED, OUTCOME_SKIPPED, REASON_SIGNATURE_INVALID, NONE);
    int settled = eventCount(SMS_EVENT, STAGE_SETTLED, OUTCOME_REJECTED, NONE, NONE);
    int success = eventCount(SMS_EVENT, STAGE_RECEIVED, OUTCOME_SUCCESS, NONE, "onDelivered");
    int confirmed = confirmedTotal(SMS_EVENT, NONE) + confirmedTotal(SMS_EVENT, "onDelivered");

    [http:Response, int] [response, _] = check postCallback(triggerClient, "/smsStatus",
            check fixtureParams("smsStatus/delivered"), "d3Jvbmctc2lnbmF0dXJl");
    test:assertEquals(response.statusCode, http:STATUS_UNAUTHORIZED);
    test:assertEquals(waitForEventCount(SMS_EVENT, STAGE_RECEIVED, OUTCOME_SKIPPED, REASON_SIGNATURE_INVALID, NONE,
            received + 1), received + 1);
    test:assertEquals(eventCount(SMS_EVENT, STAGE_SETTLED, OUTCOME_REJECTED, NONE, NONE), settled + 1);
    runtime:sleep(0.2);
    test:assertEquals(eventCount(SMS_EVENT, STAGE_RECEIVED, OUTCOME_SUCCESS, NONE, "onDelivered"), success);
    test:assertEquals(confirmedTotal(SMS_EVENT, NONE) + confirmedTotal(SMS_EVENT, "onDelivered"), confirmed);
}

@test:Config {groups: ["observability"]}
function testUnknownStatusHasNoHandler() returns error? {
    int received = eventCount(SMS_EVENT, STAGE_RECEIVED, OUTCOME_SKIPPED, REASON_NO_HANDLER_MATCHED, NONE);
    int settled = eventCount(SMS_EVENT, STAGE_SETTLED, OUTCOME_ACCEPTED, NONE, NONE);
    map<string> params = check fixtureParams("smsStatus/sent");
    params["MessageStatus"] = "some_future_status";
    [http:Response, int] [response, _] = check postCallback(triggerClient, "/smsStatus", params);
    test:assertEquals(response.statusCode, http:STATUS_OK);
    test:assertEquals(waitForEventCount(SMS_EVENT, STAGE_RECEIVED, OUTCOME_SKIPPED, REASON_NO_HANDLER_MATCHED, NONE,
            received + 1), received + 1);
    test:assertEquals(eventCount(SMS_EVENT, STAGE_SETTLED, OUTCOME_ACCEPTED, NONE, NONE), settled + 1);
}

@test:Config {groups: ["observability"]}
function testServiceTypeNotAttachedHasNoHandler() returns error? {
    int received = eventCount(OBS_CALL_EVENT, STAGE_RECEIVED, OUTCOME_SKIPPED, REASON_NO_HANDLER_MATCHED, NONE);
    int settled = eventCount(OBS_CALL_EVENT, STAGE_SETTLED, OUTCOME_ACCEPTED, NONE, NONE);
    // The receipt still came back from the far end, even though nothing handles it
    int confirmed = eventCount(OBS_CALL_EVENT, STAGE_CONFIRMED, OUTCOME_DELIVERED, NONE, NONE);
    [http:Response, int] [response, _] = check postCallback(obsClient, "/obs/callStatus",
            check fixtureParams("callStatus/completed"));
    test:assertEquals(response.statusCode, http:STATUS_OK);
    test:assertEquals(waitForEventCount(OBS_CALL_EVENT, STAGE_RECEIVED, OUTCOME_SKIPPED, REASON_NO_HANDLER_MATCHED,
            NONE, received + 1), received + 1);
    test:assertEquals(eventCount(OBS_CALL_EVENT, STAGE_SETTLED, OUTCOME_ACCEPTED, NONE, NONE), settled + 1);
    test:assertEquals(eventCount(OBS_CALL_EVENT, STAGE_CONFIRMED, OUTCOME_DELIVERED, NONE, NONE), confirmed + 1);
}

@test:Config {groups: ["observability"]}
function testMissingStatusIsInvalidAndReleased() returns error? {
    int received = eventCount(CALL_EVENT, STAGE_RECEIVED, OUTCOME_SKIPPED, REASON_VALIDATION_FAILED, NONE);
    int settled = eventCount(CALL_EVENT, STAGE_SETTLED, OUTCOME_RELEASED, NONE, NONE);
    map<string> params = check fixtureParams("callStatus/completed");
    _ = params.remove("CallStatus");
    [http:Response, int] [response, _] = check postCallback(triggerClient, "/callStatus", params);
    test:assertEquals(response.statusCode, http:STATUS_INTERNAL_SERVER_ERROR);
    test:assertEquals(eventCount(CALL_EVENT, STAGE_RECEIVED, OUTCOME_SKIPPED, REASON_VALIDATION_FAILED, NONE),
            received + 1);
    test:assertEquals(eventCount(CALL_EVENT, STAGE_SETTLED, OUTCOME_RELEASED, NONE, NONE), settled + 1);
}

@test:Config {groups: ["observability"]}
function testDatabindingDurationIsRecorded() returns error? {
    _ = check postCallback(triggerClient, "/callStatus", check fixtureParams("callStatus/queued"));
    map<string> tags = databindingTags(CALL_EVENT, "onQueued", NONE);
    observe:Metric? recorded = ();
    foreach int i in 0 ..< 40 {
        // `lookupMetric` cannot return a gauge that keeps statistics, so the registry is searched instead
        observe:Metric[] matches = observe:getAllMetrics().filter(metric =>
                metric.name == METRIC_DATABINDING_DURATION && metric.tags == tags);
        if matches.length() > 0 {
            recorded = matches[0];
            break;
        }
        runtime:sleep(0.05);
    }
    test:assertTrue(recorded is observe:Metric, "event_databinding_duration_seconds should be recorded");
    if recorded is observe:Metric {
        int|float value = recorded.value;
        test:assertTrue(value is float ? value >= 0.0 : value >= 0);
    }
}

@test:Config {groups: ["observability"]}
function testBodySentWithoutContentLengthIsMeasuredAndStillDispatched() returns error? {
    // A chunked body has no Content-Length, so the dispatcher measures the body itself before reading its form
    http:Client chunkingClient = check new (string `http://localhost:${TRIGGER_TEST_PORT}`,
        http1Settings = {chunking: http:CHUNKING_ALWAYS}
    );
    int bytes = bytesCount(SMS_EVENT);
    int received = eventCount(SMS_EVENT, STAGE_RECEIVED, OUTCOME_SUCCESS, NONE, "onRead");
    foreach int i in 0 ..< 2 {
        [http:Response, int] [response, size] = check postCallback(chunkingClient, "/smsStatus",
                check fixtureParams("smsStatus/read"));
        test:assertEquals(response.statusCode, http:STATUS_OK);
        test:assertEquals(waitForEventCount(SMS_EVENT, STAGE_RECEIVED, OUTCOME_SUCCESS, NONE, "onRead",
                received + i + 1), received + i + 1);
        test:assertEquals(bytesCount(SMS_EVENT), bytes + (i + 1) * size);
    }
}
