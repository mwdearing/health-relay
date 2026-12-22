import Foundation

/// Builds a foreground ECG batch (HealthRelay addition). Mirrors `WorkoutSyncBatchFactory`.
public enum ElectrocardiogramSyncBatchFactory {
    public static let foregroundCursorKind = "foreground_electrocardiogram_sync"
    /// Upper bound on recordings per batch. Each recording can carry about 15k voltage
    /// values, so the encoded-size cap in `OutboundBatchSizePolicy` is what usually binds.
    public static let maxRecordingsPerBatch = 25

    /// Splits `batch` so every upload stays under the receiver body limit. The cursor is
    /// only on the last batch; enqueue them together with one cursor checkpoint.
    public static func boundedBatches(from batch: HealthBridgeBatchV1) -> [HealthBridgeBatchV1] {
        OutboundBatchSizePolicy.bounded(batch, maxRecordsPerBatch: maxRecordingsPerBatch)
    }

    public static func makeElectrocardiogramBatch(
        recordings: [HealthKitElectrocardiogramSummary],
        windowStart: Date,
        windowEnd: Date,
        generatedAt: Date = Date()
    ) -> HealthBridgeBatchV1 {
        let source = HealthBridgeAppleHealthSource.phone
        let window = HealthBridgeTimeWindow(
            startTime: HealthBridgeUTCFormatter.string(from: windowStart),
            endTime: HealthBridgeUTCFormatter.string(from: windowEnd)
        )

        return HealthBridgeBatchV1(
            generatedAt: HealthBridgeUTCFormatter.string(from: generatedAt),
            exportWindow: window,
            sources: [source],
            healthTypes: [.electrocardiogram],
            samples: [],
            workouts: [],
            electrocardiograms: electrocardiogramRecords(from: recordings, source: source),
            sleepSessions: [],
            deletedRecords: [],
            sync: HealthBridgeSyncContext(
                syncWindow: window,
                cursors: [
                    HealthBridgeSyncCursor(
                        sourceKey: source.sourceKey,
                        cursorKind: foregroundCursorKind,
                        cursorValue: HealthBridgeUTCFormatter.string(from: windowEnd)
                    )
                ]
            )
        )
    }

    static func electrocardiogramRecords(
        from recordings: [HealthKitElectrocardiogramSummary],
        source: HealthBridgeSource
    ) -> [HealthBridgeElectrocardiogram] {
        recordings
            .filter { $0.start < $0.end }
            .sorted { lhs, rhs in
                if lhs.start == rhs.start {
                    return lhs.uuid.uuidString < rhs.uuid.uuidString
                }
                return lhs.start < rhs.start
            }
            .map { recording in
                // The receiver requires the voltage array length to equal voltage_count;
                // a series with a gap is sent summary-only rather than mismatched.
                let voltages = recording.voltagesMicrovolts.flatMap { series -> [Double]? in
                    guard series.count == recording.voltageCount, series.allSatisfy(\.isFinite) else {
                        return nil
                    }
                    return series
                }
                let electrocardiogram = HealthBridgeElectrocardiogram(
                    clientRecordID: clientRecordID(for: recording.uuid),
                    sourceKey: source.sourceKey,
                    startTime: HealthBridgeUTCFormatter.string(from: recording.start),
                    endTime: HealthBridgeUTCFormatter.string(from: recording.end),
                    classification: recording.classification,
                    symptomsStatus: recording.symptomsStatus,
                    averageHeartRateBPM: recording.averageHeartRateBPM,
                    samplingFrequencyHz: recording.samplingFrequencyHz,
                    voltageCount: max(0, recording.voltageCount),
                    voltagesMicrovolts: voltages
                )
                // A waveform too large to send even alone is sent summary-only, so the reading still
                // arrives. The phone counts it in its waveform-left-out tally. Other records that are
                // too large still go out and reach the quarantine path on the receiver's 413.
                guard voltages != nil,
                      HealthBridgeBatchEncoder().encodedByteCount(of: electrocardiogram)
                      > summaryOnlyThresholdBytes
                else { return electrocardiogram }
                return HealthBridgeElectrocardiogram(
                    clientRecordID: electrocardiogram.clientRecordID,
                    sourceKey: electrocardiogram.sourceKey,
                    startTime: electrocardiogram.startTime,
                    endTime: electrocardiogram.endTime,
                    classification: electrocardiogram.classification,
                    symptomsStatus: electrocardiogram.symptomsStatus,
                    averageHeartRateBPM: electrocardiogram.averageHeartRateBPM,
                    samplingFrequencyHz: electrocardiogram.samplingFrequencyHz,
                    voltageCount: electrocardiogram.voltageCount,
                    voltagesMicrovolts: nil
                )
            }
    }

    /// Recordings whose waveform is sent summary-only because one series has a gap or a
    /// non-finite voltage. Counted on the phone so the omission is visible, not silent.
    public static func omittedWaveformCount(
        in recordings: [HealthKitElectrocardiogramSummary]
    ) -> Int {
        recordings
            .filter { $0.start < $0.end }
            .filter { recording in
                guard let samples = recording.voltagesMicrovolts else { return false }
                return samples.count != recording.voltageCount || !samples.allSatisfy(\.isFinite)
                    || isOversizedWaveform(recording)
            }
            .count
    }

    /// A complete waveform too large to send even alone, which the batch sends summary-only.
    /// The probe uses the real record ID and empty timestamps and source, so its size is a close
    /// estimate of the uploaded record, off by a few dozen bytes at the budget boundary.
    static func isOversizedWaveform(_ recording: HealthKitElectrocardiogramSummary) -> Bool {
        guard let samples = recording.voltagesMicrovolts,
              samples.count == recording.voltageCount,
              samples.allSatisfy(\.isFinite)
        else { return false }
        let probe = HealthBridgeElectrocardiogram(
            clientRecordID: clientRecordID(for: recording.uuid),
            sourceKey: "",
            startTime: "",
            endTime: "",
            classification: .notSet,
            symptomsStatus: .notSet,
            voltageCount: max(0, recording.voltageCount),
            voltagesMicrovolts: samples
        )
        return HealthBridgeBatchEncoder().encodedByteCount(of: probe)
            > summaryOnlyThresholdBytes
    }

    /// The largest encoded waveform that is still sent. The receiver accepts up to
    /// `receiverMaxBatchBytes` per batch; the margin leaves room for the envelope and cursors.
    static let summaryOnlyThresholdBytes = OutboundBatchSizePolicy.receiverMaxBatchBytes - 500_000

    static func clientRecordID(for uuid: UUID) -> String {
        "hk-ecg-\(uuid.uuidString.lowercased())"
    }
}
