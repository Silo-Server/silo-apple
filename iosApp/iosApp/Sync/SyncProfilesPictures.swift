#if !os(tvOS)
import Foundation

extension SyncProfilesAPI {
    /// The set summary omits local restrictions. Read them before suggesting an
    /// import so that a child cannot become an unrestricted profile by default.
    func localProfiles(_ locals: [SyncJSON]) async throws -> [SyncJSON] {
        let result = try await transport.request("GET", "/api/v2/profiles", headers: headers)
        let rows = try result.syncObjects("items")
        var enriched = [SyncJSON]()
        for var local in locals {
            guard let row = rows.first(where: { $0.localID == local.localID && $0.sharedID.isEmpty }),
                  row.profileName == local.profileName,
                  row["is_primary"] as? Bool == local["is_primary"] as? Bool,
                  row["has_pin"] as? Bool == local["has_pin"] as? Bool,
                  let allowed = row["requests_allowed"] as? Bool else { throw SyncFailure.changed }
            for field in ["is_child", "max_content_rating", "max_advisory_age", "require_advisory_age"] {
                guard let value = row[field] else { throw SyncFailure.malformed }
                local[field] = value
            }
            local["requests_blocked"] = !allowed
            switch row["avatar_source"] as? String {
            case "upload":
                let data = try await picture(row)
                local["picture"] = "sha256:" + data.syncHash.map { String(format: "%02x", $0) }.joined()
            case "preset": local["picture"] = try row.syncString("avatar")
            case "none": local["picture"] = ""
            default: throw SyncFailure.malformed
            }
            enriched.append(local)
        }
        return enriched
    }

    func avatarURL(_ row: SyncJSON) throws -> URL {
        let path = try row.syncString("avatar_url")
        let address = path.hasPrefix("/") ? transport.base + path : path
        guard let url = URL(string: address), url.scheme == "https", url.host != nil,
              url.user == nil, url.password == nil, url.fragment == nil else { throw SyncFailure.malformed }
        return url
    }

    /// An avatar URL can be a signed CDN URL. Never forward the account session.
    func picture(_ row: SyncJSON) async throws -> Data {
        let url = try avatarURL(row)
        let (data, response) = try await SyncTransport.session.data(for: URLRequest(url: url))
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == url,
              http.mimeType?.hasPrefix("image/") == true, !data.isEmpty, data.count <= 8_388_608
        else { throw SyncFailure.unavailable }
        return data
    }

    func upload(_ data: Data, hash: String, local: String, auth: [String: String]) async throws {
        guard hash.range(of: #"^[0-9a-f]{64}$"#, options: .regularExpression) != nil,
              local.range(of: #"^[a-zA-Z0-9_-]+$"#, options: .regularExpression) != nil,
              let url = URL(string: transport.base + "/api/v2/profiles/\(local)/avatar")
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
        let (_, response) = try await SyncTransport.session.data(for: request)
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
                    try await refresh()
                    guard try profileList().syncNumber("version") == list.syncNumber("version") else { throw SyncFailure.changed }
                    try await api.upload(bytes, hash: String(picture.dropFirst(7)), local: destination.localID, auth: auth)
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
