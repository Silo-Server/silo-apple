import Foundation

struct IssueSubject: Identifiable {
    struct Version: Identifiable, Equatable {
        let id: String
        let label: String
    }

    struct Playback: Equatable {
        let sessionId: String
        let fileId: String
        let positionMs: Int64
        let observations: IssueSubmission.Observations?

        init?(sessionId: String, fileId: Int, seconds: Double, subtitleDelayMs: Int,
              droppedFrames: Int? = nil, decoder: String? = nil) {
            guard !sessionId.isEmpty, fileId > 0, seconds.isFinite,
                  let position = Int64(exactly: (max(0, seconds) * 1000).rounded()) else { return nil }
            self.sessionId = sessionId
            self.fileId = String(fileId)
            positionMs = position
            let delay = (-600000...600000).contains(subtitleDelayMs) ? subtitleDelayMs : nil
            let dropped = droppedFrames.flatMap { (0...100_000_000).contains($0) ? $0 : nil }
            let engine = decoder.flatMap { !$0.isEmpty && $0.utf8.count <= 64 && !$0.utf8.contains(0) ? $0 : nil }
            observations = delay == nil && dropped == nil && engine == nil ? nil
                : .init(subtitleDelayMs: delay, droppedFrames: dropped, decodeEngine: engine)
        }
    }

    let target: IssueSubmission.Target
    let title: String
    var versions: [Version] = []
    var selectedFileId: String?
    var playback: Playback?
    var id: String { "issue." + target.kind.rawValue + "." + target.contentId }

    static func movie(_ detail: ItemDetail, selected: Int?) -> [Self] {
        guard let kind = IssueSubmission.Target.Kind(rawValue: detail.type),
              kind == .movie || kind == .episode else { return [] }
        return [video(kind: kind, id: detail.contentId, title: detail.title, files: detail.versions ?? [],
                      variants: detail.playbackVariants, selected: selected)]
    }

    static func series(_ detail: ItemDetail, season: Season?, episode: EpisodeListItem?,
                       files: [FileVersion], variants: [PlaybackVariant]?, selected: Int?, locale: Locale) -> [Self] {
        var subjects = [Self(target: .init(kind: .series, contentId: detail.seriesId ?? detail.contentId),
                             title: detail.title)]
        if let season, !season.contentId.isEmpty {
            subjects.append(Self(target: .init(kind: .season, contentId: season.contentId),
                                 title: season.displayName(locale: locale)))
        }
        if let episode, !episode.contentId.isEmpty {
            let title = episodeLabel(season: episode.seasonNumber, episode: episode.episodeNumber,
                                     title: episode.title, locale: locale)
            let fallback = (episode.files ?? []).map {
                FileVersion(fileId: $0.fileId, fileName: nil, resolution: $0.resolution, codecVideo: $0.codecVideo,
                            codecAudio: nil, hdr: $0.hdr, container: $0.container, fileSize: $0.fileSize, duration: nil,
                            bitrate: nil, videoTracks: nil, audioTracks: nil, subtitleTracks: nil, chapters: nil)
            }
            subjects.append(video(kind: .episode, id: episode.contentId, title: title, files: files + fallback,
                                  variants: variants, selected: selected))
        }
        return subjects
    }

    static func episodeLabel(season: Int, episode: Int, title: String?, locale: Locale) -> String {
        let code = EpisodeLabel.code(season: season, episode: episode, locale: locale)
        guard let title, !title.isEmpty else { return code }
        return AppLanguage.string(.webIssuesTargetEpisodeWithTitle(code, title), locale: locale)
    }

    /// Playback selectors may group files by edition and hide later parts.
    /// Reporting always offers the complete set without changing those picks.
    static func video(kind: IssueSubmission.Target.Kind, id: String, title: String,
                      files: [FileVersion], variants: [PlaybackVariant]?, selected: Int?) -> Self {
        var subject = Self(target: .init(kind: kind, contentId: id), title: title)
        var seen = Set<Int>()
        let parts = (variants ?? []).flatMap(\.parts).flatMap(\.versions)
        let unique = (files + parts).filter { $0.fileId > 0 && seen.insert($0.fileId).inserted }
        guard unique.count > 1 else { return subject }
        let labels = unique.map { file in
            var label = DetailPlaybackFormatting.versionPrimaryText(file, includeFileName: false)
            if let edition = file.editionRaw?.trimmingCharacters(in: .whitespacesAndNewlines), !edition.isEmpty {
                label = AppLanguage.string(.webIssuesVersionEditionQuality(edition, label))
            }
            if let part = file.presentationPartIndex, (file.presentationPartTotal ?? 0) > 1 {
                label = AppLanguage.string(.webIssuesVersionPart(part, label))
            }
            return label
        }
        let counts = Dictionary(grouping: labels, by: { $0 })
        subject.versions = zip(unique, labels).map { file, label in
            let id = String(file.fileId)
            let text = counts[label]?.count == 1 ? label :
                AppLanguage.string(.webIssuesVersionEditionQuality(label, AppLanguage.string(.detailVersionFileId(id))))
            return Version(id: id, label: text)
        }
        if let selected, seen.contains(selected) { subject.selectedFileId = String(selected) }
        return subject
    }
}

enum IssueText {
    static let limit = 2000
    static func trim(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    static func valid(_ text: String) -> Bool {
        !text.utf8.contains(0) && text.unicodeScalars.count <= limit
    }
}

@Observable @MainActor
final class IssueDraft: Identifiable {
    let session: IssueSession
    let subject: IssueSubject
    var category: IssueCategory?
    var note = ""
    var fileId: String?
    private(set) var checking = true
    var ready: Bool { !checking && session.ready }
    private(set) var sending = false
    private(set) var sent: String?
    private(set) var failure: LocalizedStringResource?
    private var last: IssueSubmission?

    init(_ subject: IssueSubject, session: IssueSession) {
        self.subject = subject
        self.session = session
        fileId = subject.selectedFileId
    }

    var selected: IssueCategory? {
        guard let category, session.status.choices.contains(category) else { return nil }
        return category
    }

    func refresh() async {
        checking = true
        await session.checkAudience()
        checking = false
        if selected == nil { category = nil }
    }

    var canSend: Bool {
        ready && !sending && selected != nil
            && IssueText.valid(IssueText.trim(note)) && (selected != .other || !IssueText.trim(note).isEmpty)
    }

    func send() async {
        guard canSend, let selected, sent == nil else { return }
        sending = true
        defer { sending = false }
        failure = nil
        let input = Self.submission(subject, category: selected, note: note, fileId: fileId, previous: last)
        last = input
        do {
            let report = try await session.perform { try await $0.createIssue(input, auth: $1) }
            sent = report.id
        } catch {
            failure = IssueFailure.message(error, fallback: .webIssuesReportErrorGeneric)
        }
    }

    static func submission(_ subject: IssueSubject, category: IssueCategory, note: String, fileId: String?,
                           previous: IssueSubmission?) -> IssueSubmission {
        let text = IssueText.trim(note)
        let context = subject.playback
        var input = IssueSubmission(target: subject.target, category: category, description: text.isEmpty ? nil : text,
                                    mediaFileId: context?.fileId ?? fileId, positionMs: context?.positionMs,
                                    playbackSessionId: context?.sessionId, clientObservations: context?.observations)
        if let previous {
            let fresh = input.submissionId
            input.submissionId = previous.submissionId
            if input != previous || !text.utf8.elementsEqual((previous.description ?? "").utf8) {
                input.submissionId = fresh
            }
        }
        return input
    }
}

extension IssueFailure {
    static func message(_ error: Error, fallback: LocalizedStringResource) -> LocalizedStringResource {
        switch classify(error) {
        case .disabled: .webIssuesReportErrorDisabled
        case .forbidden: .errorPermissionDenied
        case .missing: .webIssuesReportErrorUnavailable
        case .quota: .webIssuesReportErrorQuota
        case .later: .webIssuesReportErrorLater
        case .invalid: .errorValidationFailed
        case .conflict: .errorConflict
        case nil: fallback
        }
    }
}
