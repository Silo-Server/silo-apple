import Foundation

/// Onboarding v2 (`docs/settings-api.md` → Revision-guarded onboarding in
/// silo-server): the capability flags and the active profile's tasks. The
/// compact introduction itself is `onboardingRead(surface:compact:)`.
extension APIv2Client {
    /// `GET /api/v2/onboarding/capabilities` for the active profile.
    func onboardingCapabilities() async throws -> OnboardingCapabilities {
        try await profileRequest(OnboardingCapabilities.self, method: "GET", path: "/api/v2/onboarding/capabilities")
    }

    /// `GET /api/v2/onboarding/tasks`: what the active profile answered,
    /// dismissed or deferred. A task with no row hasn't been asked.
    func onboardingTasks() async throws -> [OnboardingTask] {
        try await profileRequest(OnboardingTaskList.self, method: "GET", path: "/api/v2/onboarding/tasks").tasks
    }

    /// `PUT /api/v2/onboarding/tasks/{id}`. The server keeps a stronger stored
    /// state and answers with it, so a retry is safe.
    @discardableResult
    func onboardingWriteTask(id: String, state: OnboardingTaskState, surface: String?) async throws -> OnboardingTask {
        guard let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else {
            throw APIv2Error.httpStatus(422)
        }
        let body = try Self.snakeCaseEncoder.encode(OnboardingTaskWrite(state: state, surface: surface))
        return try await profileRequest(OnboardingTask.self, method: "PUT", path: "/api/v2/onboarding/tasks/\(encoded)", body: body)
    }

    /// One request under the active profile's captured owner, decoded on 200.
    private func profileRequest<T: Decodable>(_ type: T.Type, method: String, path: String,
                                              body: Data? = nil) async throws -> T {
        try await gate()
        guard let auth = await tokenStore.captureOrdinaryRequestAuth(), let profile = auth.profileId else {
            throw HTTPError.requestIdentityChanged
        }
        let identity = Self.requestIdentity(auth, profile: profile)
        let raw = try await tokenStore.withOwnerFence(auth) {
            try await mapErrors {
                try await http.requestData(method: method, path: path, body: body,
                    requestIdentity: identity, expectedAccount: auth.account, expectedAuth: auth)
            }
        }
        guard raw.statusCode == 200 else { throw APIv2Error.httpStatus(raw.statusCode) }
        return try HTTPClient.makeJSONDecoder().decode(T.self, from: raw.data)
    }
}
