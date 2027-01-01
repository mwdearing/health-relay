# health_bridge.batch.v1 Contract

`health_bridge.batch.v1` is the public batch shape for synthetic fixtures and
HealthKit-derived sync payloads. The contract is intentionally batch-oriented so
sync processes can send one bounded window at a time while preserving source and
cursor provenance.

## Versioning

- `schema_id` must be `health_bridge.batch.v1`.
- `schema_version` must use semantic versioning with major version `1`.
- Consumers must reject unknown major versions before reading records.
- Additive optional fields may appear in later `1.x` schemas only after the JSON
  Schema and contract docs are updated.

## Top-Level Shape

Required fields:

- `schema_id`
- `schema_version`
- `generated_at`
- `export_window`
- `sources`
- `health_types`
- `samples`
- `workouts`
- `sleep_sessions`
- `deleted_records`
- `sync`

Optional fields (HealthRelay fork; additive under major version `1`):

- `electrocardiograms`
- `medication_dose_events`
- `lab_results`

Each top-level array holds at most 5,000 entries (`MAX_BATCH_ENTRIES`, also the
`maxItems` in the JSON Schema). A batch over that count is rejected with 422 and
nothing from it is stored. Split larger exports into several batches.

Each declared `health_types` entry is bounded too, because the receiver keeps declared types
permanently: `type_code` at most 64 characters, `display_name` 128, `default_unit` 32, at
most 16 `aliases` of up to 128 characters each (also `maxLength`/`maxItems` in the JSON
Schema). An entry over a bound is rejected with 422 and nothing is stored.

All timestamps are UTC ISO 8601 strings ending in `Z`. Values are observations
with source context, not interpretations.

## Sources

Each source has a stable `source_key`, display name, source kind, optional bundle
identifier, and optional device model. Fixture source keys are synthetic.

## Types and Aliases

`health_types` defines the type registry used by the batch. Each type includes:

- `type_code`
- `display_name`
- `category`
- `default_unit`
- `sensitivity`
- `aliases`

Aliases keep future HealthKit identifiers separate from the stable bridge type
code.

## Samples

Samples represent scalar or interval observations. Required identity fields are
`client_record_id`, `source_key`, `type_code`, `start_time`, `end_time`, `value`,
and `unit`. Ingest uses source plus client record identity for idempotent
storage.

The phone does not send zero daily totals today. HealthKit's statistics query cannot
tell a real zero from a denied read, so the iPhone app drops zero sums and the last
known total stays visible (issue #304 tracks this; it stays open). The receiver accepts an explicit
finite zero total when one arrives and reuses the same day/type identity as a positive
total. Negative, nonfinite, incomplete, and unselected aggregates are not published.
A missing sum or an empty, permission-ambiguous query emits neither a zero nor
a derived-record tombstone. A raw-sample tombstone removes only its raw identity.

Daily projection observations use the reserved cursor kind
`daily_projection_observation:<canonical-type>`. Its JSON value contains an opaque
`namespace`, a positive UInt64 `sequence`, `type_code`, `raw_intervals` with
`client_record_id`/`start_time`/`end_time`, and an optional `statistics_window`.
The producer reserves the order durably before the query. Each raw chunk carries
its own interval evidence with the same captured order; ordinary HealthKit
checkpoint cursors remain on the final chunk. Retries reuse the exact payload.

The receiver pins the initial namespace for each source/type. It rejects older
per-record mutations before changing values or validity, while retaining previously
unseen historical raw records. Raw changes invalidate overlapping daily projections;
unmapped deletions produce an explicit unknown scope. Actual newer completed values,
including zero, can revalidate their days. Empty statistics report an unknown query
window and never establish a readable baseline, zero or completed obligation.
Incomparable namespaces cannot win by arrival. No namespace reset is implicit.

Read-only daily results keep last-known totals in `daily_activity_totals` when a day's
total is uncertain. This is the chosen behaviour: the receiver keeps showing the last
known number rather than hiding it. Readers tell it apart from a current total with
`projection_status`; `daily_activity_totals` carries the number only. Retained statistics and
timeseries expose receiver-owned `projection_status` as `current`, `last_known` or
`unknown`; raw-only points use `null`. Client metadata
cannot set this field. `sample_totals` remain observed sums and can overlap daily
projections; they are not replacement merged HealthKit totals. Calendar coverage
and projection currentness are separate requirements. Legacy values remain useful
as observations without creating causal recovery proof.

## Workouts

Workouts use `client_record_id`, `source_key`, `workout_type`, `start_time`,
`end_time`, and measured fields such as duration, energy, and distance where
present.

## Electrocardiograms

Optional array (HealthRelay fork addition; the batch protocol version is bumped
to `1.1.0` when the iOS companion first sends it). Each record is one Apple Watch ECG:
`client_record_id`, `source_key`, `start_time`, `end_time`,
`classification` (Apple's `HKElectrocardiogram.Classification` in snake case:
`not_set`, `sinus_rhythm`, `atrial_fibrillation`, `inconclusive_low_heart_rate`,
`inconclusive_high_heart_rate`, `inconclusive_poor_reading`, `inconclusive_other`,
`unrecognized`), `symptoms_status` (`not_set`, `none`, `present`),
`voltage_count`, and optional `average_heart_rate_bpm`, `sampling_frequency_hz`
and `voltages_microvolts`. When `voltages_microvolts` is present its length must
equal `voltage_count`; a summary-only record omits it. A tombstone uses
`record_family` `electrocardiogram`. A receiver that predates the field
rejects the whole batch (see Compatibility).

## Medication dose events

Optional array (HealthRelay fork addition). Each record is one HealthKit medication
dose event: `client_record_id`, `source_key`, `medication_name`, optional
`medication_concept_key` (a stable hash of the HealthKit concept identifier),
`status` (`taken`, `skipped`, `not_interacted`, `snoozed`, `not_logged`,
`notification_not_sent`, `unknown`), `status_raw` (HealthKit's raw log status),
`start_time`, and optional `scheduled_time`, `dose` and `unit`. A tombstone uses
`record_family` `medication_dose_event`. A receiver that predates the field rejects the whole batch (see Compatibility). These records identify medications by name; the receiver stores them locally
and never forwards them.

## Lab results

Optional array (HealthRelay fork addition) written by the manual Health export
importer. Each record is one clinical lab observation: `client_record_id`,
`source_key`, `name`, `effective_date`, and optional `loinc`, `category`,
`value_num`, `unit`, `value_text`, `ref_low`, `ref_high` and `ref_text`. The
receiver stores them as given, in `lab_results`. A tombstone removes a record
by `client_record_id`. See
`fixtures/health_bridge_batch_v1.lab_result.synthetic.json`. A receiver that
predates the field rejects the whole batch (see Compatibility).

## Sleep

Sleep sessions contain session-level identity plus stage intervals. Intervals
must fit within the session window and must carry a stage label from the
contract's allowed list.

The iOS sleep lane uses `HKAnchoredObjectQuery` child additions/deletions and a
private, backup-excluded manifest. The manifest retains raw child UUIDs, the
last HealthKit anchor, currently published grouped sessions, a random local
identity namespace, a monotonic revision sequence, the installation-scoped
source key, and the current ordered reset epoch. A changed group gets a
new never-reused `client_record_id`; its prior identity is emitted as a
`sleep_session` tombstone in the same FIFO payload. An unchanged group retains
its identity. This supports shorter ends, shifted starts, stage-only changes,
and full deletion without treating an empty snapshot as proof of deletion.

The exact encoded payload and its post-delivery manifest are written to a private
journal before the payload enters the outbox. The manifest anchor is committed
only after the tracked FIFO item is removed by a successful receiver response.
The first successful **non-empty** anchored baseline for an ordered reset epoch is
authoritative for that installation-scoped source and replaces older receiver
sleep rows transactionally. An empty first read may persist and upload its anchor
and reset epoch, but the receiver records it as non-authoritative and deletes
nothing. A later non-empty retry for the same epoch applies the baseline. Reset
batches without a matching anchored-sleep cursor are rejected transactionally.
The receiver accepts a higher `v2:<epoch>` reset. A lower epoch is rejected with
HTTP `409` and the receiver's structured `minimum_reset_epoch` floor. An equal
epoch is idempotent: an already-authoritative baseline is ignored and returns
success, while an earlier non-authoritative empty baseline may be completed by the
first non-empty baseline for that same epoch. The receiver conservatively rejects
a different legacy UUID reset after a legacy baseline is established. Record
identity remains in a separate stable namespace, so reset ordering never reuses
retired `client_record_id` values.

Completed daily totals require exact calendar-day coverage. An explicit
`aggregation_completeness` marker must equal `complete`; partial or malformed
markers never qualify. A missing marker is accepted only with full-day coverage.
When supplied, `calendar_day` and `time_zone_identifier` must appear together
and match the interval, including daylight-saving transitions. Records with
neither calendar field use a full UTC day. Raw and partial observations remain
available as observations; missing completed totals are not zero.

## Deleted Records

`deleted_records` carries tombstones from a source so later ingest can preserve
record removals without requiring the original value. Receiver ingest retains
sleep tombstones for both source deletions and displaced/rejected revisions, so
late overlap or outbox replay cannot resurrect an obsolete session identity.

## Sync Context

`sync` includes the batch `sync_window` and source cursors. Missing data in a
future query surface must remain unknown availability: it can reflect no record,
permission limits, source gaps, or sync gaps.

## Intake Metadata

A sample's `metadata` map may carry four optional string keys that link a sample
to a logged intake. The receiver validates them and rejects the batch (schema
failure) when a rule is broken.

| Key | Rule |
| --- | --- |
| `intake_id` | lowercase canonical UUID (uppercase is rejected) |
| `intake_component_id` | slug matching `^[a-z0-9][a-z0-9._-]{0,63}$` |
| `sync_identifier` | 1 to 256 characters |
| `sync_version` | decimal text from 1 to 9223372036854775807, no sign, no leading zero |

- `intake_id` and `intake_component_id` travel together or not at all.
- `sync_identifier` and `sync_version` travel together or not at all. The sync
  pair may appear without the intake pair (for samples written by another app).
- Any other key starting with `intake_` is rejected.
- Every other metadata key (for example `sync_window` or `aggregation`) is
  unchanged and stays allowed.

The public JSON Schema mirrors these rules, except the numeric int64 upper
bound of `sync_version`, which the receiver still enforces.

See `fixtures/health_bridge_batch_v1.intake_metadata.synthetic.json`.

## Compatibility

Intake context also has its own batch contract, served on separate routes; see
[intake-context-v1.md](intake-context-v1.md). Those routes are off by default.
Use `health-bridge receiver start --db .tmp/device.sqlite --enable-intake-context`
to enable them for a receiver process. Without the switch, both routes return
404. The switch also works with `--service-config` or mailbox options; it enables
the intake HTTP routes without changing mailbox delivery. The lower-level
`build_receiver_server` and `serve_receiver` APIs accept
`intake_context_enabled=True` for the same behavior.

HTTP connections have a 30-second socket read timeout. A stalled request returns
408 `request_timeout` and closes when a response can be sent; an idle connection
without a request closes silently. The Python server APIs accept
`request_timeout_seconds` to adjust it. Unexpected exceptions return 500
`internal_error` and close the connection, with only the exception type logged.
Existing route-specific errors are preserved. See [architecture](../architecture.md)
for connection and response handling details.

The top-level batch model rejects unknown fields, and so does the JSON Schema.
A receiver that predates `electrocardiograms`, `medication_dose_events` or
`lab_results` therefore rejects a batch carrying that array as a whole. The same applies to tombstones: older receivers accept only `sample`,
`workout` and `sleep_session` in `DeletedRecord.record_family`, while the
current receiver also accepts `electrocardiogram`, `medication_dose_event` and
`lab_result`. A batch using a newer tombstone family needs a receiver upgrade
too. Check the receiver version before an app sends a new array or tombstone
family.

| Receiver feature | Route | Accepts | Ignores or rejects |
| --- | --- | --- | --- |
| Base batch (`1.x`) | `/v1/batches` | `health_bridge.batch.v1` with a receiver (batch) token | Unknown major versions are rejected; an intake-only token gets 403 |
| Optional arrays (`electrocardiograms`, `medication_dose_events`, `lab_results`) | `/v1/batches` | Arrays present in the batch | A receiver that predates an array rejects the whole batch |
| Intake metadata keys | `/v1/batches` | Valid `intake_id`, `intake_component_id`, `sync_identifier`, `sync_version` on samples | Malformed values and other `intake_*` keys are rejected |
| Intake-context batch (`1.0`) | `/v1/intake-context/batches`, `/v1/intake-context/capabilities` | `healthrelay.intake-context` with an intake-only token, when `--enable-intake-context` is on | With the flag off the routes return 404; a batch token gets 403 |

An app that sends only the base batch works against every receiver; one that
uses intake context should read the capabilities route first.
