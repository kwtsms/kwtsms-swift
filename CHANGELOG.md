# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Changed
- A Kuwait number without 965 gets a clear message: add 965 in front.

## [0.7.0] - 2027-01-01

### Changed
- One API call takes up to 500 numbers, before 200. A longer list is split into groups of 500.
- The list of error codes matches the API documentation: ERR005 and ERR034 are gone.

### Fixed
- Bug fixes.
## [0.6.0] - 2026-12-30

### Added
- `UNKNOWN_OUTCOME` result code for a send that may have reached kwtSMS but got no clear answer. Such a send is never retried automatically.
- Optional `clientRef` on `send()`, so that the same send is not made twice by one client instance. It works with up to 200 numbers per call; with more, nothing is sent and the result is `ERR_INVALID_INPUT`.
- `REFERENCE_REUSED` result code: a reference used again for a different message is refused and nothing is sent.
- A `send()` to more than 200 numbers lists the failed and unknown batches in `errors`.
- A redirect (3xx) answer to a send is not followed and is reported as `UNKNOWN_OUTCOME`.

### Changed
- Message cleaning keeps text such as "1 < 2", and phone numbers with digits other than 0-9, Arabic or Persian are refused.

### Fixed
- Bug fixes.

## [0.5.1] - 2026-12-24

### Changed
- The client writes a log file only when you give it a path. If you want a log, use a full path outside any web folder. A path that you already set in `KWTSMS_LOG_FILE` stays in use. Delete any `kwtsms.log` that an older version left in your project folder.

## [0.5.0] - 2026-12-20

### Added
- Error codes ERR034, ERR035, ERR036, ERR037 (HTTPS required).

### Changed
- Breaking: credit values keep decimals: `SendResult.pointsCharged` is `Double?` (was `Int?`), `BulkSendResult.pointsCharged` is `Double` (was `Int`).
- Credit values use the exact decimal values when the API sends them.
- KWTSMS_TEST_MODE accepts 1, true, yes or on, in any case, like the other kwtSMS libraries.

### Fixed
- Bug fixes.

## [0.4.0] - 2026-11-06

### Added

- Client identifies itself with its name and version; optional `appName` argument.

## [0.3.0] - 2026-03-13

### Added

- Country-specific phone validation.
- Production OTP example with a storage adapter.
- App Attest and token authentication helpers.
- Vapor and Hummingbird examples.
- CI, dependency and code analysis workflows.

### Changed

- Cross-platform improvements for Linux.

## [0.1.0] - 2026-03-05

### Added

- Initial release of the kwtSMS Swift client library.
- Full API coverage: send, balance, verify, validate, sender IDs, coverage, status, delivery reports.
- Auto-batching for large lists and automatic retry when the queue is full.
- Phone number and message cleaning utilities.
- All kwtSMS error codes mapped to clear action messages.
- `.env` loading and JSONL logging.
- Zero external dependencies; iOS 15+, macOS 12+, tvOS 15+, watchOS 8+ and Linux.
