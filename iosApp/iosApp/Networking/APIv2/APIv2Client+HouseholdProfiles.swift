import Foundation

/// Captured once after unlocking the primary profile. Only the URL targets
/// the person being edited. Every request still acts as the same manager.
struct HouseholdProfileEdit {
    let manager: CapturedOrdinaryRequestAuth
    let profile: APIv2Profile
    let household: APIv2ProfileCollection

    var canDelete: Bool {
        !profile.isPrimary && profile.id != manager.profileId && household.items.count > 1
    }
}

extension APIv2Client {
    func householdEdit(id: String, manager: CapturedOrdinaryRequestAuth) async throws -> HouseholdProfileEdit {
        guard case .persistentServer = manager.credentialOwner else { throw HTTPError.requestIdentityChanged }
        let raw = try await profileCatalogRead(path: "/api/v2/profiles", query: [:], auth: manager)
        let household = try HTTPClient.makeJSONDecoder(artworkServerURL: raw.url)
            .decode(APIv2ProfileCollection.self, from: raw.data)
        let rows = try household.completeItems()
        guard Set(rows.map(\.id)).count == rows.count,
              let profile = rows.first(where: { $0.id == id }) else { throw APIv2Error.incompleteCollection }
        guard rows.contains(where: { $0.id == manager.profileId && $0.isPrimary && (!$0.hasPin || manager.profileToken != nil) })
        else { throw HTTPError.requestIdentityChanged }
        return HouseholdProfileEdit(manager: manager, profile: profile, household: household)
    }

    func assignableLibraries(manager: CapturedOrdinaryRequestAuth) async throws -> [APIv2UserLibrary] {
        let raw = try await profileCatalogRead(path: "/api/v2/user/libraries", query: ["include_hidden": "true"], auth: manager)
        return try HTTPClient.makeJSONDecoder(artworkServerURL: raw.url)
            .decode(APIv2CatalogReadCollection<APIv2UserLibrary>.self, from: raw.data).completeItems()
    }

    func saveHouseholdProfile(_ edit: HouseholdProfileEdit, patch: APIv2ProfilePatch) async throws -> APIv2Profile {
        let body = try Self.sortedSnakeCaseEncoder.encode(patch)
        let raw = try await householdMutation("PATCH", edit: edit, body: body)
        return try updatedProfile(raw, id: edit.profile.id)
    }

    func uploadHouseholdAvatar(_ edit: HouseholdProfileEdit, jpeg: Data) async throws -> APIv2Profile {
        guard edit.household.avatarUploadEnabled == true, !jpeg.isEmpty, jpeg.count <= 10 * 1024 * 1024
        else { throw APIv2Error.invalidCatalogQuery }
        let boundary = UUID().uuidString
        var body = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"avatar\"; filename=\"avatar.jpg\"\r\nContent-Type: image/jpeg\r\n\r\n".utf8)
        body.append(jpeg)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        let raw = try await householdMutation("PUT", edit: edit, suffix: "/avatar", body: body,
                                              contentType: "multipart/form-data; boundary=\(boundary)")
        return try updatedProfile(raw, id: edit.profile.id)
    }

    func deleteHouseholdProfile(_ edit: HouseholdProfileEdit) async throws {
        guard edit.canDelete else { throw APIv2Error.invalidCatalogQuery }
        let raw = try await householdMutation("DELETE", edit: edit)
        guard raw.statusCode == 204 else { throw APIv2Error.httpStatus(raw.statusCode) }
    }

    private func householdMutation(_ method: String, edit: HouseholdProfileEdit, suffix: String = "",
                                   body: Data? = nil, contentType: String = "application/json") async throws -> HTTPRawResponse {
        let path = "/api/v2/profiles/\(try catalogPathSegment(edit.profile.id))\(suffix)"
        return try await ownedRequest(method: method, path: path, body: body, contentType: contentType, auth: edit.manager)
    }

    private func updatedProfile(_ raw: HTTPRawResponse, id: String) throws -> APIv2Profile {
        guard raw.statusCode == 200 else { throw APIv2Error.httpStatus(raw.statusCode) }
        let row = try HTTPClient.makeJSONDecoder(artworkServerURL: raw.url).decode(APIv2Profile.self, from: raw.data)
        guard row.id == id else { throw APIv2Error.unexpectedSettingReceipt }
        return row
    }
}
