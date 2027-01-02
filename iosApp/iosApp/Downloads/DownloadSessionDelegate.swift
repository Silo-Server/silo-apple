import Foundation
import OSLog

/// The task an event came from: its session-local identifier, the owner tag
/// it was started with, and the request the manager attributes an untagged
/// task by (see `DownloadTaskTag.attributing`).
struct DownloadTaskRef: Sendable, Equatable {
    let taskId: Int
    /// Nil for an untagged task, and for a tag from before accounts whose
    /// server had no legacy data owner yet when the event was read.
    let tag: DownloadTaskTag?
    /// The raw tag, so the manager can resolve one from before accounts
    /// again once the legacy data owner is known.
    let taskDescription: String?
    let requestURL: URL?
    let requestProfileId: String?

    init(
        taskId: Int,
        tag: DownloadTaskTag?,
        taskDescription: String? = nil,
        requestURL: URL?,
        requestProfileId: String?
    ) {
        self.taskId = taskId
        self.tag = tag
        self.taskDescription = taskDescription ?? tag?.taskDescription
        self.requestURL = requestURL
        self.requestProfileId = requestProfileId
    }

    /// A task created from resume data rebuilds its original request,
    /// headers included, so this reads the same for either kind of task.
    init(_ task: URLSessionTask, in session: URLSession) {
        let request = task.originalRequest ?? task.currentRequest
        self.init(
            taskId: DownloadSessionDelegate.taskId(task, in: session),
            tag: DownloadTaskTag(taskDescription: task.taskDescription),
            taskDescription: task.taskDescription,
            requestURL: request?.url,
            requestProfileId: request?.value(forHTTPHeaderField: "X-Profile-Id")
        )
    }
}

/// Events surfaced by the background download session, consumed by
/// `DownloadManager` on the MainActor via an `AsyncStream`.
enum DownloadSessionEvent: Sendable {
    /// `at` is when the delegate saw the bytes. Events can wait in the stream
    /// (a busy main actor, or a cold launch holding them until the store
    /// loads), so rates must use this time rather than the time they're handled.
    case progress(DownloadTaskRef, bytesWritten: Int64, totalExpected: Int64, at: Date)
    /// Media transfer succeeded (HTTP 2xx). The volatile temp file has
    /// already been moved to `fileURL` synchronously inside the delegate
    /// callback: the owner's `DownloadFilePaths.finishedTransferURL(for:)`
    /// for a tagged task, the staging directory for an untagged one.
    case finished(DownloadTaskRef, fileURL: URL)
    /// Transfer ended without a usable file: a network error, a
    /// cancellation, or a non-2xx server response (e.g. 409 revoked).
    case failed(DownloadTaskRef, statusCode: Int?, resumeData: Data?, message: String, cause: DownloadFailureCause)
    /// All of one session's background events for this launch have been
    /// delivered; the app may call that session's completion handler.
    case allEventsDelivered(session: String)
    /// The shared transfer slot can be used again, including after cancellation.
    case transferEnded
}

/// Pairs the completion handler iOS hands over for a session with the end of
/// that session's events, whichever comes first, so each handler runs once.
struct BackgroundEventHandlers {
    private var handlers: [String: [() -> Void]] = [:]
    /// Sessions whose events ended before their handler was here.
    private var ended: Set<String> = []

    /// Whether the session's events have ended already.
    mutating func store(_ handler: @escaping () -> Void, forSession session: String) -> Bool {
        handlers[session, default: []].append(handler)
        return ended.remove(session) != nil
    }

    /// Whether the session's handler is here already.
    mutating func delivered(session: String) -> Bool {
        if handlers[session] == nil { ended.insert(session) }
        return handlers[session] != nil
    }

    mutating func take(forSession session: String) -> [() -> Void] {
        handlers.removeValue(forKey: session) ?? []
    }
}

/// Why a transfer ended without a file, where that changes what happens next.
enum DownloadFailureCause: Sendable, Equatable {
    case other
    /// The user closed Silo from the app switcher, which cancels every
    /// background transfer. Not the transfer's fault.
    case forceQuit
    /// The device ran out of space for the file. Retrying won't help.
    case storageFull
}

/// Owns the background `URLSession`s used to transfer media files. A
/// background session continues across suspension/termination and
/// resumes via HTTP Range, so this is an `NSObject` delegate (background
/// sessions cannot use the async `URLSession` data API).
///
/// iOS fixes the networks a session and a request may use when they are
/// created, and resume data keeps its request's. So requests allow every
/// network, and Wi-Fi Only transfers run in a session limited to Wi-Fi: a
/// transfer changes sides by resume data, without losing what it has.
final class DownloadSessionDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    static let sessionIdentifier = "org.siloserver.silo.downloads"
    static let wifiSessionIdentifier = "org.siloserver.silo.downloads.wifi"
    /// Each session numbers its tasks from 1. Added to those of the Wi-Fi
    /// session, so an identifier names one task across both.
    private static let wifiTaskOffset = 1 << 32

    /// Builds before the continuum → silo rename ran their transfers in a
    /// session with this identifier. The system keeps that session's tasks
    /// across an update, but nothing would ever collect their results.
    static let legacySessionIdentifier = "com.continuum.play.downloads"
    private static let legacySessionDrainedKey = "downloads.legacySessionDrained.v1"

    private static let logger = Logger.downloads

    private let continuation: AsyncStream<DownloadSessionEvent>.Continuation
    /// When each task's progress was last passed on. Touched only on the
    /// sessions' serial delegate queue.
    private var lastProgressYield: [Int: Date] = [:]
    /// Progress callbacks arrive many times a second per task; totals are
    /// cumulative, so passing on the latest every half second loses nothing
    /// and keeps a long queue from flooding the main actor.
    private static let progressInterval: TimeInterval = 0.5
    let events: AsyncStream<DownloadSessionEvent>

    override init() {
        let (stream, continuation) = AsyncStream<DownloadSessionEvent>.makeStream()
        self.events = stream
        self.continuation = continuation
        super.init()
        _ = sessions   // force lazy creation so the delegate is registered
    }

    private let delegateQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        return queue
    }()
    private lazy var session = makeSession(Self.sessionIdentifier, allowsCellular: true)
    private lazy var wifiSession = makeSession(Self.wifiSessionIdentifier, allowsCellular: false)
    private var sessions: [URLSession] { [session, wifiSession] }

    private func makeSession(_ identifier: String, allowsCellular: Bool) -> URLSession {
        let config = URLSessionConfiguration.background(withIdentifier: identifier)
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        config.allowsCellularAccess = allowsCellular
        config.httpMaximumConnectionsPerHost = 4
        // The user asked for these files and watches them arrive. Without
        // this, iOS carries background-session transfers in its background
        // traffic class, whose receive-side LEDBAT keeps the window so small
        // that a 70 ms path tops out near 1 MB/s even on a fast network.
        config.networkServiceType = .responsiveData
        return URLSession(configuration: config, delegate: self, delegateQueue: delegateQueue)
    }

    static func taskId(_ task: URLSessionTask, in session: URLSession) -> Int {
        session.configuration.identifier == wifiSessionIdentifier
            ? task.taskIdentifier + wifiTaskOffset : task.taskIdentifier
    }

    private func owningSession(ofTask taskId: Int) -> URLSession {
        taskId > Self.wifiTaskOffset ? wifiSession : session
    }

    private func allTasks() async -> [(task: URLSessionTask, session: URLSession)] {
        var all: [(task: URLSessionTask, session: URLSession)] = []
        for session in sessions {
            all += await session.allTasks.map { (task: $0, session: session) }
        }
        return all
    }

    // MARK: - Allowed networks

    /// The running transfers whose session `wifiOnly` rules out. One whose
    /// request an earlier version limited to Wi-Fi keeps that limit in either
    /// session, so it stays where it is.
    func transfers(notMatchingWifiOnly wifiOnly: Bool) async -> [DownloadTaskRef] {
        await allTasks().filter { task, session in
            task.state == .running && session.configuration.allowsCellularAccess == wifiOnly
                && task.originalRequest?.allowsCellularAccess != false
        }.map { DownloadTaskRef($0.task, in: $0.session) }
    }

    // MARK: - Task control

    /// Start a fresh media download owned by `tag`. Returns the task
    /// identifier the record keeps to cancel or pause it.
    func start(request: URLRequest, tag: DownloadTaskTag, wifiOnly: Bool) -> Int {
        let session = wifiOnly ? wifiSession : self.session
        let task = session.downloadTask(with: request)
        task.taskDescription = tag.taskDescription
        task.resume()
        return Self.taskId(task, in: session)
    }

    /// Resume a previously-interrupted download from its `resumeData`.
    /// Returns nil, without sending anything, when the data resumes a
    /// request other than a v2 download file route (for example one saved
    /// before the file route moved); the caller restarts from the manifest.
    /// A request an earlier version limited to Wi-Fi stays limited in either
    /// session: only starting over would lift that.
    func resume(data: Data, tag: DownloadTaskTag, wifiOnly: Bool) -> Int? {
        let session = wifiOnly ? wifiSession : self.session
        let task = session.downloadTask(withResumeData: data)
        guard !Self.isRetired(task) else {
            Self.logger.notice("Discarding resume data for a retired download URL")
            task.cancel()
            return nil
        }
        task.taskDescription = tag.taskDescription
        task.resume()
        return Self.taskId(task, in: session)
    }

    /// Whether a task requests a URL that is not a v2 download file route.
    /// A task whose request is unknown is kept; a stale one still ends in a
    /// 410, which restarts its download.
    private static func isRetired(_ task: URLSessionTask) -> Bool {
        guard let url = task.originalRequest?.url ?? task.currentRequest?.url else { return false }
        return !APIv2Client.isDownloadFileURL(url)
    }

    /// Whether a task may be controlled by a caller that expects `expected`
    /// to own it. Identifiers repeat across session instances, so the
    /// identifier alone proves nothing: a task whose tag names another owner
    /// is never touched. An untagged task (from an earlier build) carries no
    /// tag, so it must be attributed to `expected` exactly as its events are
    /// (`DownloadTaskTag.attributing`): its request names `expected`'s
    /// download file and profile, on the first of `servers` whose file URL
    /// shares its origin and path. Download ids are unique only within a
    /// server, so the server is compared too. `servers` is a registry
    /// snapshot the caller takes on the main actor, since this runs on the
    /// session's queue. A task no server in it claims is left alone, as its
    /// events reach no record either.
    private static func isOwned(
        _ ref: DownloadTaskRef, by expected: DownloadTaskTag, servers: [(id: String, url: String)]
    ) -> Bool {
        if let tag = ref.tag { return tag == expected }
        return DownloadTaskTag.attributing(
            requestURL: ref.requestURL, profileId: ref.requestProfileId, servers: servers
        ) == expected
    }

    /// Cancels the task only while it still requests a retired URL, so an
    /// identifier the session has since given a current transfer is left
    /// alone.
    func cancelRetired(taskId: Int) {
        let session = owningSession(ofTask: taskId)
        session.getAllTasks { tasks in
            guard let task = tasks.first(where: { Self.taskId($0, in: session) == taskId && Self.isRetired($0) }) else { return }
            task.cancel()
        }
    }

    /// Cancels the task only if it is transferring `downloadId`'s file. An
    /// identifier kept on a record can belong to another download's task
    /// once a relaunched session has reused it.
    func cancel(taskId: Int, ifDownloading downloadId: String) {
        let session = owningSession(ofTask: taskId)
        session.getAllTasks { tasks in
            guard let task = tasks.first(where: { Self.taskId($0, in: session) == taskId }),
                  APIv2Client.downloadFileID(task.originalRequest?.url ?? task.currentRequest?.url) == downloadId
            else { return }
            task.cancel()
        }
    }

    /// Cancels every task owned by one account, on any of its profiles.
    /// `servers` attributes an untagged task; see `isOwned`. Returns the
    /// owners of the tasks it cancelled, once the cancels are issued.
    func cancelTasks(
        ofAccount localAccountId: String, onServer serverId: String, servers: [(id: String, url: String)]
    ) async -> [(taskId: Int, owner: DownloadTaskTag)] {
        var cancelled: [(taskId: Int, owner: DownloadTaskTag)] = []
        for (task, session) in await allTasks() {
            let ref = DownloadTaskRef(task, in: session)
            guard let owner = ref.tag ?? DownloadTaskTag.attributing(
                requestURL: ref.requestURL, profileId: ref.requestProfileId, servers: servers
            ), owner.isOwned(byAccount: localAccountId, onServer: serverId) else { continue }
            task.cancel()
            cancelled.append((ref.taskId, owner))
        }
        return cancelled
    }

    /// Cancel every task in the sessions, including ones an earlier app
    /// version started that the system reattached on launch. Returns once
    /// the cancels are issued; their final events still arrive later.
    func cancelAllTasks() async {
        for (task, _) in await allTasks() { task.cancel() }
    }

    /// Suspend a transfer by cancelling it with resume data. Returns `nil`
    /// when the server/transfer doesn't support ranged resume or the task is
    /// no longer live — callers must treat that as "restart from zero". A
    /// task owned by someone other than `expected` is left running;
    /// `servers` attributes an untagged task (see `isOwned`).
    func pause(
        taskId: Int, expecting expected: DownloadTaskTag, servers: [(id: String, url: String)]
    ) async -> Data? {
        let owned = await allTasks().first { task, session in
            let ref = DownloadTaskRef(task, in: session)
            return ref.taskId == taskId && Self.isOwned(ref, by: expected, servers: servers)
        }
        guard let task = owned?.task as? URLSessionDownloadTask else { return nil }
        return await task.cancelByProducingResumeData()
    }

    /// Background tasks from all profiles share a single transfer slot.
    func hasActiveTransfer() async -> Bool {
        await allTasks().contains { $0.task.state != .completed }
    }

    /// Tasks still live in the (possibly relaunched) sessions, of every
    /// scope. `retired` holds the live tasks that request anything other
    /// than a v2 download file route; the caller cancels them and restarts
    /// their downloads.
    func liveTasks() async -> (current: [DownloadTaskRef], retired: [DownloadTaskRef]) {
        var current: [DownloadTaskRef] = []
        var retired: [DownloadTaskRef] = []
        let tasks = await allTasks()
        // A transfer that changed sessions can still list the task it left.
        let running = Set(tasks.filter { $0.task.state == .running }.compactMap(\.task.taskDescription))
        for (task, session) in tasks {
            if task.state != .running, let owner = task.taskDescription, running.contains(owner) { continue }
            if Self.isRetired(task) {
                retired.append(DownloadTaskRef(task, in: session))
            } else {
                current.append(DownloadTaskRef(task, in: session))
            }
        }
        return (current, retired)
    }

    /// Stops every transfer still running in the pre-rename session and
    /// returns the resume data of those that can continue, keyed by
    /// `legacyTransferKey` of the file they request. Task identifiers aren't
    /// used: they repeat across sessions and scopes. Runs until one drain completes;
    /// later calls return an empty map without touching the old session.
    static func drainLegacySession(defaults: UserDefaults = .standard) async -> [String: Data] {
        guard !defaults.bool(forKey: legacySessionDrainedKey) else { return [:] }
        let config = URLSessionConfiguration.background(withIdentifier: legacySessionIdentifier)
        let session = URLSession(configuration: config, delegate: LegacySessionDrain(), delegateQueue: nil)
        var resumeData: [String: Data] = [:]
        for task in await session.allTasks {
            if let download = task as? URLSessionDownloadTask,
               let key = legacyTransferKey(task.originalRequest?.url ?? task.currentRequest?.url),
               let data = await download.cancelByProducingResumeData() {
                resumeData[key] = data
            } else {
                task.cancel()
            }
        }
        session.invalidateAndCancel()
        // Marked only once the session is fully drained: a process killed
        // mid-drain retries on its next launch instead of leaving the old
        // transfers running unobserved. `DownloadManager` shares one drain
        // per process, so the session is never opened twice at once.
        defaults.set(true, forKey: legacySessionDrainedKey)
        if !resumeData.isEmpty {
            logger.notice("Moved \(resumeData.count, privacy: .public) transfers out of the pre-rename download session")
        }
        return resumeData
    }

    /// Identifies a download file request by server and download id, so a
    /// drained transfer can only be matched to the record on the server it
    /// came from. Nil for anything but a v2 download file URL.
    static func legacyTransferKey(_ url: URL?) -> String? {
        guard APIv2Client.isDownloadFileURL(url), let url,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), let host = parts.host?.lowercased() else { return nil }
        let port = parts.port ?? (scheme == "https" ? 443 : 80)
        return "\(scheme)://\(host):\(port)\(parts.percentEncodedPath)"
    }

    // MARK: - URLSessionDownloadDelegate

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        // The body of an error answer is not the file.
        if let answer = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(answer.statusCode) { return }
        let now = Date()
        let taskId = Self.taskId(downloadTask, in: session)
        // Always pass on the last write of a file of known length.
        let finished = totalBytesExpectedToWrite > 0 && totalBytesWritten >= totalBytesExpectedToWrite
        if !finished,
           now.timeIntervalSince(lastProgressYield[taskId] ?? .distantPast) < Self.progressInterval {
            return
        }
        lastProgressYield[taskId] = now
        continuation.yield(.progress(
            DownloadTaskRef(downloadTask, in: session),
            bytesWritten: totalBytesWritten,
            totalExpected: totalBytesExpectedToWrite,
            at: now
        ))
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let ref = DownloadTaskRef(downloadTask, in: session)
        let taskId = ref.taskId
        let statusCode = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0

        // A non-2xx "success" means the body is an error envelope, not media.
        guard (200..<300).contains(statusCode) else {
            Self.logger.error("Download task \(taskId) finished with HTTP \(statusCode); treating as failure")
            continuation.yield(.failed(
                ref,
                statusCode: statusCode,
                resumeData: nil,
                message: "HTTP \(statusCode)", // i18n-ignore: English data: logged or sent to the server (D44)
                cause: .other
            ))
            return
        }

        // The temp file is only valid during this callback — move it
        // synchronously, then hand off the path. A tagged task's file goes
        // straight into its owner's download directory, so it survives
        // whichever scope is loaded and the process itself. A transfer
        // started before accounts parks under its server's legacy data
        // owner, which takes over the rest of those downloads on its next
        // load; with no owner known yet it is staged like an untagged one.
        let destination = ref.tag.map(DownloadFilePaths.finishedTransferURL(for:))
            ?? DownloadFilePaths.stagingFileURL(taskIdentifier: taskId)
        do {
            try DownloadFilePaths.park(location, at: destination)
            // The move keeps the temp file's date; the stale-staging sweep
            // must see when it was staged.
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: destination.path)
            continuation.yield(.finished(ref, fileURL: destination))
        } catch {
            Self.logger.error("Failed to stage finished download \(taskId): \(String(describing: error), privacy: .public)")
            continuation.yield(.failed(
                ref,
                statusCode: statusCode,
                resumeData: nil,
                message: "stage_failed", // i18n-ignore: English data: logged or sent to the server (D44)
                cause: Self.isOutOfSpace(error) ? .storageFull : .other
            ))
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        // Every task ends here, including one that finished downloading.
        lastProgressYield[Self.taskId(task, in: session)] = nil
        // Success path is handled in didFinishDownloadingTo. Only act on a
        // real transport error / cancellation here.
        defer { continuation.yield(.transferEnded) }
        guard let error else { return }
        let nsError = error as NSError
        let resumeData = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        let statusCode = (task.response as? HTTPURLResponse)?.statusCode
        let cause: DownloadFailureCause
        if (nsError.userInfo[NSURLErrorBackgroundTaskCancelledReasonKey] as? Int)
            == NSURLErrorCancelledReasonUserForceQuitApplication {
            cause = .forceQuit
        } else if Self.isOutOfSpace(error) {
            cause = .storageFull
        } else {
            cause = .other
        }
        // A user-initiated cancel still surfaces here; the manager checks
        // its own intent and ignores cancellations it requested.
        continuation.yield(.failed(
            DownloadTaskRef(task, in: session),
            statusCode: statusCode,
            resumeData: resumeData,
            message: error.localizedDescription,
            cause: cause
        ))
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        continuation.yield(.allEventsDelivered(session: session.configuration.identifier ?? Self.sessionIdentifier))
    }

    /// Whether a transfer or file move failed because the device is full.
    static func isOutOfSpace(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain, nsError.code == NSFileWriteOutOfSpaceError { return true }
        if nsError.domain == NSPOSIXErrorDomain, nsError.code == Int(ENOSPC) { return true }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error, isOutOfSpace(underlying) { return true }
        return false
    }

    /// Background sessions can stop delivering progress for running tasks
    /// after the app comes back from the background or is relaunched
    /// (Apple bug r. 32247561). Resuming a running task is harmless and,
    /// per Apple, restores the callbacks.
    func refreshProgressDelivery() {
        for session in sessions {
            session.getAllTasks { tasks in
                for task in tasks where task.state == .running {
                    task.resume()
                }
            }
        }
    }
}

/// Builds an authenticated `URLRequest` for the background download
/// session, replicating the header set `HTTPClient` applies (the background
/// session can't share that actor's `URLSession`). The headers come from one
/// captured owner, so a request never mixes one owner's token with another's
/// profile.
enum DownloadAuthHeaders {
    static func authorizedRequest(url: URL, auth: CapturedOrdinaryRequestAuth) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.networkServiceType = .responsiveData

        if let token = auth.accessToken {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let profileId = auth.profileId {
            request.setValue(profileId, forHTTPHeaderField: "X-Profile-Id")
        }
        if let profileToken = auth.profileToken {
            request.setValue(profileToken, forHTTPHeaderField: "X-Profile-Token")
        }
        AppleDeviceIdentity.current.applyHeaders(to: &request)
        return request
    }
}

/// Delegate for the pre-rename session while it is drained. A transfer that
/// finished while the app wasn't running delivers its file here; that file
/// has no record to land in, so it is dropped and the download restarts.
private final class LegacySessionDrain: NSObject, URLSessionDownloadDelegate {
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
}
