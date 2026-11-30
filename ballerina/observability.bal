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

// Event-integration metrics and span tags for the status callbacks the listener receives (push receiver).
// Hand-written: see `docs/spec/sanitations.md` for the calls the generated sources make into this file.

import ballerina/http;
import ballerina/log;
import ballerina/observe;
import ballerina/time;

const METRIC_EVENTS = "event_total";
const METRIC_EVENTS_DESC = "Events finishing each stage of their lifecycle";
const METRIC_EVENT_BYTES_TRANSFERRED = "event_bytes_transferred_total";
const METRIC_EVENT_BYTES_TRANSFERRED_DESC = "Total payload bytes moved";
const METRIC_DATABINDING_DURATION = "event_databinding_duration_seconds";
const METRIC_DATABINDING_DURATION_DESC = "Time taken to bind received payloads to the handler's type";

const TAG_ERROR_TYPE = "error.type";
const TAG_SERVER_ADDRESS = "server.address";
const TAG_SERVER_PORT = "server.port";

const TAG_MODULE = "module";
const TAG_PROTOCOL = "protocol";
const TAG_TYPE = "type";
const TAG_DIRECTION = "direction";

const TAG_DESTINATION_TEMPLATE = "destination.template";
const TAG_DESTINATION_KIND = "destination.kind";
const TAG_CONSUMER_GROUP = "consumer.group";
const TAG_DESTINATION_PARTITION = "destination.partition";

const TAG_EVENT_STAGE = "event.stage";
const TAG_EVENT_OUTCOME = "event.outcome";
const TAG_EVENT_OUTCOME_REASON = "event.outcome_reason";
const TAG_HANDLER_NAME = "handler.name";
const TAG_EVENT_TYPE = "event.type";
const TAG_EVENT_BACKFILL = "event.backfill";

const TAG_EVENT_ID = "event.id";
const TAG_EVENT_SIZE = "event.size";
const TAG_EVENT_CREATED = "event.created";
const TAG_VENDOR_EVENT_TYPE = "vendor.event_type";

const NONE = "none";

const MODULE_TWILIO_TRIGGER = "twilio.trigger";
const PROTOCOL_HTTP_WEBHOOK = "http_webhook";
const TYPE_LISTENER = "listener";
const DESTINATION_KIND_ENDPOINT = "endpoint";
const EVENT_TYPE_NOTIFICATION = "notification";
const DIRECTION_INBOUND = "inbound";

const STAGE_RECEIVED = "received";
const STAGE_SETTLED = "settled";
const STAGE_CONFIRMED = "confirmed";

const OUTCOME_SUCCESS = "success";
const OUTCOME_SKIPPED = "skipped";
const OUTCOME_ACCEPTED = "accepted";
const OUTCOME_REJECTED = "rejected";
const OUTCOME_RELEASED = "released";
const OUTCOME_DELIVERED = "delivered";
const OUTCOME_READ = "read";
const OUTCOME_UNDELIVERED = "undelivered";
const OUTCOME_FAILED = "failed";

const REASON_SIGNATURE_INVALID = "signature_invalid";
const REASON_VALIDATION_FAILED = "validation_failed";
const REASON_NO_HANDLER_MATCHED = "no_handler_matched";
const REASON_ACK_FAILED = "ack_failed";

const CHANNEL_CALL_STATUS = "callStatus";
const CHANNEL_SMS_STATUS = "smsStatus";

const PARAM_CALL_STATUS = "CallStatus";
const PARAM_MESSAGE_STATUS = "MessageStatus";
const PARAM_CALL_SID = "CallSid";
const PARAM_MESSAGE_SID = "MessageSid";
const PARAM_TIMESTAMP = "Timestamp";

const SIGNATURE_ERROR_PREFIX = "Unauthorized:";

final readonly & observe:StatisticConfig[] DURATION_STATISTICS = [
    {percentiles: [0.5, 0.75, 0.9, 0.95, 0.99], timeWindow: 300000, buckets: 10}
];

// Must match `matchRemoteFuncForCallStatus` and `matchRemoteFuncForSmsStatus` in `dispatcher_service.bal`
final readonly & map<string> CALL_STATUS_HANDLERS = {
    "initiated": "onInitiated",
    "queued": "onQueued",
    "ringing": "onRinging",
    "in-progress": "onInProgress",
    "completed": "onCompleted",
    "busy": "onBusy",
    "failed": "onFailed",
    "no-answer": "onNoAnswer",
    "canceled": "onCanceled"
};

final readonly & map<string> SMS_STATUS_HANDLERS = {
    "accepted": "onAccepted",
    "queued": "onQueued",
    "sending": "onSending",
    "sent": "onSent",
    "failed": "onFailed",
    "delivered": "onDelivered",
    "undelivered": "onUndelivered",
    "receiving": "onReceiving",
    "received": "onReceived",
    "scheduled": "onScheduled",
    "read": "onRead",
    "canceled": "onCanceled",
    "partially_delivered": "onPartiallyDelivered"
};

// Only final answers from the far end are confirmations; `canceled` is the sender's own action
final readonly & map<string> SMS_CONFIRMED_OUTCOMES = {
    "delivered": OUTCOME_DELIVERED,
    "read": OUTCOME_READ,
    "undelivered": OUTCOME_UNDELIVERED,
    "failed": OUTCOME_FAILED
};

final readonly & map<string> CALL_CONFIRMED_OUTCOMES = {
    "completed": OUTCOME_DELIVERED,
    "busy": OUTCOME_UNDELIVERED,
    "no-answer": OUTCOME_UNDELIVERED,
    "failed": OUTCOME_FAILED
};

type EventContext record {|
    string serverAddress;
    string serverPort;
    string template;
    string channel;
|};

type ListenerEndpoint record {|
    string serverAddress;
    string serverPort;
|};

isolated function resolveListenerEndpoint(http:Listener httpListener) returns readonly & ListenerEndpoint {
    string|error host = trap httpListener.getConfig().host;
    int|error port = trap httpListener.getPort();
    return {
        serverAddress: host is string && host.trim().length() > 0 ? host.trim().toLowerAscii() : NONE,
        serverPort: port is int && port > 0 && port <= 65535 ? port.toString() : NONE
    };
}

isolated function eventContext(ListenerEndpoint endpoint, string basePath, string channel)
        returns readonly & EventContext => {
    serverAddress: endpoint.serverAddress,
    serverPort: endpoint.serverPort,
    template: basePath == "" ? string `/${channel}` : string `/${basePath}/${channel}`,
    channel
};

isolated function channelOf(string serviceType) returns string =>
    serviceType == "CallStatusService" ? CHANNEL_CALL_STATUS : CHANNEL_SMS_STATUS;

isolated function handlerFunction(string channel, string status) returns string? =>
    channel == CHANNEL_CALL_STATUS ? CALL_STATUS_HANDLERS[status] : SMS_STATUS_HANDLERS[status];

isolated function confirmedOutcome(string channel, string status) returns string? =>
    channel == CHANNEL_CALL_STATUS ? CALL_CONFIRMED_OUTCOMES[status] : SMS_CONFIRMED_OUTCOMES[status];

isolated function settledOutcome(int statusCode) returns string {
    if statusCode >= 200 && statusCode < 300 {
        return OUTCOME_ACCEPTED;
    }
    if statusCode >= 500 {
        return OUTCOME_RELEASED;
    }
    return OUTCOME_REJECTED;
}

// A body that cannot be read as a form also fails the signature check, but is invalid rather than wrongly signed
isolated function rejectionReason(error verifyError) returns string =>
    verifyError.message().startsWith(SIGNATURE_ERROR_PREFIX) ? REASON_SIGNATURE_INVALID : REASON_VALIDATION_FAILED;

isolated function errorTypeName(error err) returns string {
    string name = (typeof err).toString();
    if name.startsWith("typedesc ") {
        name = name.substring(9);
    }
    int? separator = name.lastIndexOf(":");
    if separator is int {
        name = name.substring(separator + 1);
    }
    return name.trim().length() > 0 ? name.trim() : "error";
}

isolated function eventTotalTags(EventContext context, string stage, string outcome, string reason,
        string handlerName) returns map<string> {
    map<string> tags = destinationTags(context);
    tags[TAG_CONSUMER_GROUP] = NONE;
    tags[TAG_DESTINATION_PARTITION] = NONE;
    tags[TAG_EVENT_STAGE] = stage;
    tags[TAG_EVENT_OUTCOME] = outcome;
    tags[TAG_EVENT_OUTCOME_REASON] = reason;
    tags[TAG_HANDLER_NAME] = handlerName;
    tags[TAG_EVENT_TYPE] = EVENT_TYPE_NOTIFICATION;
    tags[TAG_EVENT_BACKFILL] = NONE;
    return tags;
}

isolated function bytesTransferredTags(EventContext context) returns map<string> {
    map<string> tags = destinationTags(context);
    tags[TAG_DIRECTION] = DIRECTION_INBOUND;
    return tags;
}

isolated function databindingTags(EventContext context, string handlerName, string errorType) returns map<string> {
    map<string> tags = destinationTags(context);
    tags[TAG_HANDLER_NAME] = handlerName;
    tags[TAG_ERROR_TYPE] = errorType;
    return tags;
}

isolated function destinationTags(EventContext context) returns map<string> => {
    [TAG_MODULE]: MODULE_TWILIO_TRIGGER,
    [TAG_PROTOCOL]: PROTOCOL_HTTP_WEBHOOK,
    [TAG_TYPE]: TYPE_LISTENER,
    [TAG_SERVER_ADDRESS]: context.serverAddress,
    [TAG_SERVER_PORT]: context.serverPort,
    [TAG_DESTINATION_TEMPLATE]: context.template,
    [TAG_DESTINATION_KIND]: DESTINATION_KIND_ENDPOINT
};

isolated function runtimeContextTags(EventContext context) returns map<string> => {
    [TAG_MODULE]: MODULE_TWILIO_TRIGGER,
    [TAG_PROTOCOL]: PROTOCOL_HTTP_WEBHOOK,
    [TAG_TYPE]: TYPE_LISTENER,
    [TAG_DESTINATION_TEMPLATE]: context.template
};

// Only the SID, the status and the time are read: the other parameters carry phone numbers, the account SID or
// message content
isolated function callbackSpanTags(EventContext context, map<string> params) returns map<string> {
    map<string> tags = {};
    boolean isCall = context.channel == CHANNEL_CALL_STATUS;
    string? sid = params[isCall ? PARAM_CALL_SID : PARAM_MESSAGE_SID];
    if sid is string && sid.length() > 0 {
        tags[TAG_EVENT_ID] = sid;
    }
    string? status = params[isCall ? PARAM_CALL_STATUS : PARAM_MESSAGE_STATUS];
    if status is string && status.length() > 0 {
        tags[TAG_VENDOR_EVENT_TYPE] = status;
    }
    string? timestamp = params[PARAM_TIMESTAMP];
    if isCall && timestamp is string {
        int? created = epochMillis(timestamp);
        if created is int {
            tags[TAG_EVENT_CREATED] = created.toString();
        }
    }
    return tags;
}

// Twilio writes the `Timestamp` of a call status callback as an RFC 5322 date
isolated function epochMillis(string value) returns int? {
    time:Civil|error civil = time:civilFromEmailString(value);
    if civil is error {
        return ();
    }
    time:Utc|error utc = time:utcFromCivil(civil);
    if utc is error {
        return ();
    }
    return utc[0] * 1000 + <int>(utc[1] * 1000d);
}

// Read before the dispatcher reads the body as a form, after which it can no longer be read as bytes
isolated function observedBodySize(http:Request request) returns int? {
    if !observe:isMetricsEnabled() && !observe:isTracingEnabled() {
        return ();
    }
    int?|error size = trap bodySize(request);
    return size is int ? size : ();
}

isolated function bodySize(http:Request request) returns int? {
    string|error contentLength = request.getHeader("Content-Length");
    if contentLength is string {
        int|error length = int:fromString(contentLength.trim());
        if length is int && length >= 0 {
            return length;
        }
    }
    byte[]|error body = request.getBinaryPayload();
    return body is byte[] ? body.length() : ();
}

isolated function observeCallbackArrived(EventContext context, int? size) {
    if observe:isMetricsEnabled() {
        foreach [string, string] [key, value] in runtimeContextTags(context).entries() {
            logFailure("runtime metric tag", trap observe:addTagToMetrics(key, value));
        }
        if size is int && size > 0 {
            logFailure("bytes transferred metric", trap incrementCounter(METRIC_EVENT_BYTES_TRANSFERRED,
                    METRIC_EVENT_BYTES_TRANSFERRED_DESC, bytesTransferredTags(context), size));
        }
    }
    if observe:isTracingEnabled() {
        foreach [string, string] [key, value] in runtimeContextTags(context).entries() {
            logFailure("span tag", trap observe:addTagToSpan(key, value));
        }
        if size is int {
            logFailure("span tag", trap observe:addTagToSpan(TAG_EVENT_SIZE, size.toString()));
        }
    }
}

isolated function observeCallbackVerified(EventContext context, map<string> params) {
    if !observe:isTracingEnabled() {
        return;
    }
    map<string>|error tags = trap callbackSpanTags(context, params);
    if tags is map<string> {
        foreach [string, string] [key, value] in tags.entries() {
            logFailure("span tag", trap observe:addTagToSpan(key, value));
        }
    }
}

isolated function observeCallbackRejected(EventContext context, int? size, error verifyError, error? ackResult) {
    observeCallbackArrived(context, size);
    observeReceived(context, OUTCOME_SKIPPED, rejectionReason(verifyError), NONE);
    observeSettled(context, http:STATUS_UNAUTHORIZED, NONE, ackResult);
}

// The dispatcher returns the error, so the HTTP module answers 500
isolated function observeCallbackInvalid(EventContext context, int? size) {
    observeCallbackArrived(context, size);
    observeReceived(context, OUTCOME_SKIPPED, REASON_VALIDATION_FAILED, NONE);
    observeSettled(context, http:STATUS_INTERNAL_SERVER_ERROR, NONE);
}

isolated function observeReceived(EventContext context, string outcome, string reason, string handlerName) {
    countEvent(context, STAGE_RECEIVED, outcome, reason, handlerName);
}

isolated function observeSettled(EventContext context, int statusCode, string handlerName, error? ackResult = ()) {
    if ackResult is error {
        // Twilio got no answer, so it treats the callback as failed
        countEvent(context, STAGE_SETTLED, OUTCOME_RELEASED, REASON_ACK_FAILED, handlerName);
    } else {
        countEvent(context, STAGE_SETTLED, settledOutcome(statusCode), NONE, handlerName);
    }
}

isolated function observeConfirmed(EventContext context, string status, string handlerName) {
    string? outcome = confirmedOutcome(context.channel, status);
    if outcome is string {
        countEvent(context, STAGE_CONFIRMED, outcome, NONE, handlerName);
    }
}

isolated function observeDataBinding(EventContext context, string handlerName, decimal startedAt,
        any|error bindResult) {
    if !observe:isMetricsEnabled() {
        return;
    }
    decimal elapsed = time:monotonicNow() - startedAt;
    string errorType = bindResult is error ? errorTypeName(bindResult) : NONE;
    logFailure("databinding duration metric", trap setGauge(METRIC_DATABINDING_DURATION,
            METRIC_DATABINDING_DURATION_DESC, databindingTags(context, handlerName, errorType), <float>elapsed));
}

isolated function countEvent(EventContext context, string stage, string outcome, string reason,
        string handlerName) {
    if !observe:isMetricsEnabled() {
        return;
    }
    logFailure("event stage metric", trap incrementCounter(METRIC_EVENTS, METRIC_EVENTS_DESC,
            eventTotalTags(context, stage, outcome, reason, handlerName), 1));
}

isolated function logFailure(string what, error? result) {
    if result is error {
        log:printDebug("Failed to report the Twilio trigger " + what, 'error = result);
    }
}

isolated function incrementCounter(string name, string description, map<string> tags, int amount) {
    observe:Counter counter = new (name, description, tags);
    // Returns the counter already registered under the same name and tags, if any
    error? registered = counter.register();
    if registered is () {
        counter.increment(amount);
    }
}

isolated function setGauge(string name, string description, map<string> tags, float value) {
    observe:Gauge gauge = new (name, description, tags, DURATION_STATISTICS);
    error? registered = gauge.register();
    if registered is () {
        gauge.setValue(value);
    }
}
