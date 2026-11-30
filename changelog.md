# Changelog
This file contains all the notable changes done to the Ballerina Twilio trigger through the releases.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added
- Event-integration metrics for status callbacks: `event_total` (`received`, `settled` and `confirmed` stages), `event_bytes_transferred_total` and `event_databinding_duration_seconds`
- Event-integration tracing for status callbacks: the standard tags and `event.id`, `event.size`, `event.created` and `vendor.event_type` on the span of each callback request

### Changed
- Move to Ballerina Swan Lake Update 14 (2201.14.2) and Java 25

## [1.0.0]

### Changed
- The trigger is now generally available as 1.0.0. There are no API changes from 0.9.0.

## [0.9.0]

### Added
- The `twilio.trigger` package, replacing `trigger.twilio` from the `asyncapi-triggers` monorepo. It is generated from the AsyncAPI definition in `docs/spec` with the Ballerina AsyncAPI tool. See the [migration notes](docs/migration-notes.md) for what changed from `trigger.twilio`.
- Request signature verification with the account's Auth Token (`X-Twilio-Signature`, HMAC-SHA1 over the full callback URL and the sorted form parameters). `trigger.twilio` accepted unsigned requests.
- Call and message status callbacks each have their own path, `/callStatus` and `/smsStatus`, so call status callbacks now reach `CallStatusService`.
- The `initiated` call status and the `scheduled`, `read`, `canceled` and `partially_delivered` message statuses, plus the extra callback parameters Twilio documents.
- Services on the trigger listener are listed by `bal build --export-endpoints`, through a compiler plugin packaged with the trigger. Endpoint export needs Ballerina 2201.13.6 or later.
- Trigger metadata and icons under `metadata/` for low-code tooling.
- The listener a trigger creates from a port caps request bodies at 25 MB, as each body is read before its signature is checked.
