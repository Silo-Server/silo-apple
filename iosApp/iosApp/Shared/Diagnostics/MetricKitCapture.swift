#if os(iOS)
import Foundation
import MetricKit
import Synchronization

/// A MetricKit payload has an interval but no profile or run identifier. Keep
/// the last uninterrupted reporting window across a crash. An interval crossing
/// an identity or destination boundary cannot be attributed safely.
struct MetricKitSession: Codable, Equatable {
    let binding: DiagnosticsBinding
    let profileID: String
    let start: Date

    func covers(start: Date, end: Date, through: Date, binding: DiagnosticsBinding) -> Bool {
        self.binding == binding && self.start <= start && start <= end && end <= through
    }
}

final class MetricKitCapture: NSObject, MXMetricManagerSubscriber {
    static let shared = MetricKitCapture()

    private var isStarted = false
    private static let key = "diagnostics.metricKitSession"
    private let launch = Date()
    private let previous = Mutex<MetricKitSession?>(
        UserDefaults.standard.data(forKey: MetricKitCapture.key)
            .flatMap { try? JSONDecoder().decode(MetricKitSession.self, from: $0) }
    )
    private let current = Mutex<MetricKitSession?>(nil)

    var currentSession: MetricKitSession? { current.withLock { $0 } }

    func beginSession(binding: DiagnosticsBinding, profileID: String) {
        current.withLock { session in
            guard session?.binding != binding || session?.profileID != profileID else { return }
            let next = MetricKitSession(binding: binding, profileID: profileID, start: Date())
            UserDefaults.standard.set(try? JSONEncoder().encode(next), forKey: Self.key)
            session = next
        }
    }

    func endSession(matching binding: DiagnosticsBinding? = nil) {
        current.withLock { session in
            if let binding, session?.binding != binding { return }
            session = nil
            UserDefaults.standard.removeObject(forKey: Self.key)
        }
    }

    func discardSessions(for binding: DiagnosticsBinding) {
        previous.withLock { session in
            if session?.binding == binding { session = nil }
        }
        endSession(matching: binding)
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        endSession()
        MXMetricManager.shared.add(self)
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for payload in payloads {
            for diagnostic in payload.crashDiagnostics ?? [] {
                capture(
                    rawJSON: diagnostic.jsonRepresentation(),
                    type: .crash,
                    applicationVersion: diagnostic.applicationVersion,
                    periodStart: payload.timeStampBegin,
                    periodEnd: payload.timeStampEnd
                )
            }
            for diagnostic in payload.hangDiagnostics ?? [] {
                capture(
                    rawJSON: diagnostic.jsonRepresentation(),
                    type: .hang,
                    applicationVersion: diagnostic.applicationVersion,
                    periodStart: payload.timeStampBegin,
                    periodEnd: payload.timeStampEnd
                )
            }
        }
    }

    private func capture(
        rawJSON: Data,
        type: ReportType,
        applicationVersion: String,
        periodStart: Date,
        periodEnd: Date
    ) {
        Task {
            let previousRun = periodEnd <= launch
            let source = previousRun ? previous.withLock { $0 } : currentSession
            guard let source,
                  let context = await DiagnosticsCoordinator.shared.captureContext(
                    applicationVersionOverride: applicationVersion
                  ),
                  source.covers(
                    start: periodStart, end: periodEnd, through: previousRun ? launch : Date(),
                    binding: context.binding
                  ) else { return }
            // MetricKit exposes a reporting interval, not the instant or local
            // run that produced a crash/hang. A relaunch can occur before that
            // interval ends, so timestamp filtering cannot safely distinguish
            // failed-run breadcrumbs/logs from the new session. Keep only the
            // MetricKit diagnostic and post-restart device snapshot until a
            // reliable incident/run correlation is available.
            let report = try? Self.captureFixtureDiagnostic(
                rawJSON: rawJSON,
                type: type,
                periodStart: periodStart,
                periodEnd: periodEnd,
                context: context.overridingProfileID(source.profileID),
                store: PendingReportStore.shared,
                deviceSnapshotBuilder: .live
            ) {
                let session = previousRun ? self.previous.withLock { $0 } : self.currentSession
                return session == source && DiagnosticsCoordinator.canCommitMetricKitReport(
                    context: context, source: source
                )
            }
            if report != nil {
                NotificationCenter.default.post(name: .diagnosticsPendingReportCreated, object: nil)
            }
        }
    }

    @discardableResult
    static func captureFixtureDiagnostic(
        rawJSON: Data,
        type: ReportType,
        periodStart: Date,
        periodEnd: Date,
        context: DiagnosticsCaptureContext,
        store: PendingReportStore,
        deviceSnapshotBuilder: DeviceSnapshotBuilder,
        canCommit: () -> Bool = { true }
    ) throws -> PendingReport? {
        let fingerprint = MetricKitDiagnosticParser.fingerprint(for: rawJSON)
        guard !store.hasSeenFingerprint(fingerprint, now: periodEnd) else {
            return nil
        }

        let device = deviceSnapshotBuilder.build(provenance: .postRestart)
        let crash = MetricKitDiagnosticParser.crashInfo(
            rawJSON: rawJSON,
            type: type,
            periodStart: periodStart,
            periodEnd: periodEnd
        )
        let manifest = context.makeManifestDraft(
            type: type,
            capturedAt: periodEnd,
            crash: crash,
            deviceSummary: deviceSnapshotBuilder.deviceSummary(from: device),
            // MetricKit does not expose a local run/incident identifier. A
            // binding-scoped recent-session list can include playback from the
            // relaunch that receives this payload, so it cannot be attributed
            // safely to the diagnostic.
            playbackSessionIDs: []
        )

        let artifacts = [
            PendingReportArtifact(relativePath: "crash/metrickit.json", data: rawJSON),
            // Freeze the intentional absence of attributable logs. Without
            // this sentinel, bundle construction falls back to the live ring
            // of the later launch that receives MetricKit data.
            PendingReportArtifact(relativePath: "logs.jsonl", data: Data()),
        ]

        return try store.save(PendingReportCapture(
            binding: context.binding,
            profileID: context.profileID,
            type: type,
            fingerprint: fingerprint,
            capturedAt: periodEnd,
            manifest: manifest,
            deviceSnapshot: device,
            artifacts: artifacts
        ), canCommit: canCommit)
    }
}

enum MetricKitDiagnosticParser {
    static func fingerprint(for rawJSON: Data) -> String {
        DiagnosticsSHA256.hex(data: canonicalJSON(rawJSON))
    }

    static func crashInfo(
        rawJSON: Data,
        type: ReportType,
        periodStart: Date,
        periodEnd: Date
    ) -> DiagnosticsCrashInfo {
        let stackExcerpt = stackExcerpt(from: rawJSON)
        let summary = summary(type: type, stackExcerpt: stackExcerpt)
        return DiagnosticsCrashInfo(
            summary: summary,
            stackExcerpt: stackExcerpt,
            thread: nil,
            foreground: nil,
            source: .metrickit,
            provenance: .metricReportingPeriod,
            occurredAt: DiagnosticsTimestamp.string(from: periodEnd),
            occurredAtStart: DiagnosticsTimestamp.string(from: periodStart),
            occurredAtEnd: DiagnosticsTimestamp.string(from: periodEnd)
        )
    }

    private static func canonicalJSON(_ rawJSON: Data) -> Data {
        guard let object = try? JSONSerialization.jsonObject(with: rawJSON),
              JSONSerialization.isValidJSONObject(object),
              let canonical = try? JSONSerialization.data(
                withJSONObject: object,
                options: [.sortedKeys, .withoutEscapingSlashes]
              ) else {
            return rawJSON
        }
        return canonical
    }

    private static func stackExcerpt(from rawJSON: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: rawJSON) as? [String: Any],
              let rootFrames = attributedRootFrames(in: root) else {
            return nil
        }
        var frames: [String] = []
        collectFrames(rootFrames, into: &frames)
        guard !frames.isEmpty else {
            return nil
        }
        return truncatedToUTF8ByteLimit(frames.joined(separator: "\n"), crashTextByteLimit)
    }

    /// The root frames of the stack MetricKit attributes the diagnostic to:
    /// the crashed thread for a crash, the main thread for a hang. Falls back
    /// to the first stack when none carries `threadAttributed`.
    private static func attributedRootFrames(in root: [String: Any]) -> [Any]? {
        let tree = (root["callStackTree"] as? [String: Any]) ?? root
        if let stacks = tree["callStacks"] as? [[String: Any]], !stacks.isEmpty {
            let stack = stacks.first(where: { ($0["threadAttributed"] as? Bool) == true }) ?? stacks[0]
            return stack["callStackRootFrames"] as? [Any]
        }
        return tree["callStackRootFrames"] as? [Any]
    }

    private static func summary(type: ReportType, stackExcerpt: String?) -> String {
        let prefix = type == .hang ? "Main thread hang reported by MetricKit" : "Crash reported by MetricKit"
        guard let firstFrame = stackExcerpt?.split(separator: "\n").first else {
            return prefix
        }
        // The first frame is prefixed here without its own cap, and it can
        // itself be near the limit. Trim the prefixed result the same
        // byte-safe way stackExcerpt() does so the schema's crash.summary cap
        // isn't exceeded (local validation only checks non-empty, so an
        // over-cap summary would build locally and then fail upload).
        return truncatedToUTF8ByteLimit("\(prefix): \(firstFrame)", crashTextByteLimit)
    }

    /// The byte cap DiagnosticsCrashInfo.validate() enforces on `stackExcerpt`
    /// and `summary`.
    private static let crashTextByteLimit = 8192

    /// The most frames `stackExcerpt` keeps from the attributed stack.
    private static let maxExcerptFrames = 12

    /// Trims `value` to at most `maxBytes` UTF-8 bytes without splitting a
    /// character, so multibyte content can't push the result past the limit.
    private static func truncatedToUTF8ByteLimit(_ value: String, _ maxBytes: Int) -> String {
        var result = value
        while result.utf8.count > maxBytes {
            result.removeLast()
        }
        return result
    }

    /// Walks frames in call-stack order, each frame before its `subFrames`,
    /// until `maxExcerptFrames` are collected.
    private static func collectFrames(_ values: [Any], into frames: inout [String]) {
        for case let frame as [String: Any] in values {
            guard frames.count < maxExcerptFrames else {
                return
            }
            if let rendered = renderFrame(frame) {
                frames.append(rendered)
            }
            if let subFrames = frame["subFrames"] as? [Any] {
                collectFrames(subFrames, into: &frames)
            }
        }
    }

    private static func renderFrame(_ dictionary: [String: Any]) -> String? {
        let symbol = firstString(dictionary, keys: ["symbol", "symbolName", "functionName", "binaryName", "module"])
        let offset = firstNumberString(dictionary, keys: ["offsetIntoBinaryTextSegment", "offset", "address"])
        guard let symbol else {
            return nil
        }
        if let offset {
            return "\(symbol) \(offset)"
        }
        return symbol
    }

    private static func firstString(_ dictionary: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = dictionary[key] as? String, !value.isEmpty {
                return value
            }
        }
        return nil
    }

    private static func firstNumberString(_ dictionary: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = dictionary[key] as? NSNumber {
                return value.stringValue
            }
            if let value = dictionary[key] as? String, !value.isEmpty {
                return value
            }
        }
        return nil
    }
}
#endif
