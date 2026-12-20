#if !os(tvOS)
import Foundation

extension SyncProfilesAPI {
    func avatarURL(_ row: SyncJSON) throws -> URL {
        let path = try row.syncString("avatar_url")
        let address = path.hasPrefix("/") ? transport.destination + path : path
        guard let url = URL(string: address), url.scheme == "https", url.host != nil,
              url.user == nil, url.password == nil, url.fragment == nil else { throw SyncFailure.malformed }
        return url
    }

    /// The server can resize an upload, so the source hash describes the
    /// original photo. Recheck it after fetching the image and display only
    /// those bytes, never a second download from a possibly changed URL.
    func preview(_ profile: SyncJSON) async -> Data? {
        let reference = profile.mergeText("picture")
        guard reference.hasPrefix("sha256:"), !profile.localID.isEmpty,
              let rows = try? await transport.request("GET", "/api/v2/profiles", headers: headers),
              let row = rows.mergeRows("items").first(where: {
                  $0.localID == profile.localID && $0["avatar_source"] as? String == "upload"
              }), let bytes = try? await picture(row),
              let fresh = try? await SyncProfilesTexts.decode(SyncProfilesRead.shared.read(self)),
              (fresh.mergeRows("items") + fresh.mergeRows("local_only")).contains(where: {
                  $0.localID == profile.localID && $0.sharedID == profile.sharedID && $0.mergeText("picture") == reference
              }), !Task.isCancelled else { return nil }
        return bytes
    }

    /// An avatar URL can be a signed CDN URL. Never forward the account session.
    func picture(_ row: SyncJSON) async throws -> Data {
        let url = try avatarURL(row)
        return try await Self.downloadPicture(url, using: transport.avatarSession(for: url), limit: 8_388_608)
    }

    static func downloadPicture(_ url: URL, using session: URLSession, limit: Int) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = false
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == url,
              http.mimeType?.hasPrefix("image/") == true else { throw SyncFailure.unavailable }
        guard http.expectedContentLength <= limit else { throw SyncFailure.tooLarge }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw SyncFailure.tooLarge }
            data.append(byte)
        }
        guard !data.isEmpty else { throw SyncFailure.unavailable }
        return data
    }

    func upload(_ data: Data, hash: String, local: String, auth: [String: String]) async throws {
        guard hash.range(of: #"^[0-9a-f]{64}$"#, options: .regularExpression) != nil,
              local.range(of: #"^[a-zA-Z0-9_-]+$"#, options: .regularExpression) != nil,
              let url = URL(string: transport.destination + "/api/v2/profiles/\(local)/avatar")
        else { throw SyncFailure.malformed }
        let boundary = UUID().uuidString
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.allHTTPHeaderFields = auth
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        var body = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"source_sha256\"\r\n\r\n\(hash)\r\n".utf8)
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"avatar\"; filename=\"avatar.webp\"\r\nContent-Type: image/webp\r\n\r\n".utf8))
        body.append(data)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        request.httpBody = body
        let (_, response) = try await transport.send(request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode), http.url == url
        else { throw SyncFailure.unavailable }
    }
}

extension SyncStore {
    func copyProfilePictures(_ draft: SyncProfiles, to api: SyncProfilesAPI, ids: [String],
                             verified: [String: String]?) async throws {
        guard !ids.isEmpty else { return }
        let list = try profileList()
        let fresh = try await api.read(list)
        var auth = verified
        if auth == nil { auth = try await api.verifyMain(fresh, pin: "") }
        guard let auth else { throw SyncFailure.unavailable }
        for id in ids where draft.selection.contains(id) && !draft.hidden.contains(id) {
            guard let picture = draft.items.first(where: { $0.sharedID == id })?["picture"] as? String,
                  picture.hasPrefix("sha256:"), let destination = fresh.members.first(where: { $0.sharedID == id })
            else { continue }
            var copied = false
            for source in accounts where source.id != api.target.id && source.consent == true {
                do {
                    let reader = try await SyncProfilesAPI.connect(source)
                    let held = try await reader.read(list)
                    guard held.active, held.selection.contains(id), !held.disconnect, !held.hidden.contains(id),
                          let member = held.members.first(where: { $0.sharedID == id && $0["picture"] as? String == picture }) else { continue }
                    let rows = try await reader.transport.request("GET", "/api/v2/profiles", headers: reader.headers)
                    guard let row = try rows.syncObjects("items").first(where: {
                        $0.sharedID == id && $0.localID == member.localID && $0["avatar_source"] as? String == "upload"
                    }) else { continue }
                    let bytes = try await reader.picture(row)
                    let checked = try await reader.read(list)
                    guard checked.members.contains(where: {
                        $0.sharedID == id && $0.localID == member.localID && $0["picture"] as? String == picture
                    }) else { continue }
                    try await refreshIfAvailable()
                    guard try profileList().syncNumber("version") == list.syncNumber("version") else { throw SyncFailure.changed }
                    try api.checkLogin()
                    try await api.upload(bytes, hash: String(picture.dropFirst(7)), local: destination.localID, auth: auth)
                    let delivered = try await api.read(list)
                    guard delivered.members.contains(where: {
                        $0.sharedID == id && $0.localID == destination.localID && $0["picture"] as? String == picture
                    }) else { throw SyncFailure.changed }
                    copied = true
                    break
                } catch is CancellationError { throw CancellationError() }
                catch { continue }
            }
            if !copied { throw SyncFailure.unavailable }
        }
    }
}
#endif
