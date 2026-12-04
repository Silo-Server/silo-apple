import Foundation

/// Groups a content's file versions into editions (Director's Cut, Theatrical,
/// …) and resolves the edition that owns a given file. The server's
/// `edition_key` is the stable grouping identity; display uses `edition_raw`,
/// then "Standard".
/// Files with no `edition_key` form the unnamed edition, whose id is "" and
/// whose label is "Standard". It stays apart from a cut whose key is
/// `standard`, so both can be listed, each with its own row.
enum PlaybackEditions {
    struct Edition: Identifiable, Hashable {
        let id: String          // trimmed, lowercased key; "" for the unnamed edition
        let label: String       // display name
        let versions: [FileVersion]
    }

    /// Distinct editions in server `playback_variants` order when variants are
    /// provided, else first-seen order in `versions`.
    static func editions(from versions: [FileVersion], variants: [PlaybackVariant]? = nil) -> [Edition] {
        var order: [String] = []
        var groups: [String: [FileVersion]] = [:]
        var labels: [String: String] = [:]

        func append(_ version: FileVersion, key: String, label: String) {
            if groups[key] == nil {
                order.append(key)
                groups[key] = []
                labels[key] = label
            }
            if groups[key]?.contains(where: { $0.fileId == version.fileId }) != true {
                groups[key]?.append(version)
            }
        }

        if let variants, !variants.isEmpty {
            let versionsById = Dictionary(versions.map { ($0.fileId, $0) }, uniquingKeysWith: { first, _ in first })
            let versionsByKey = Dictionary(grouping: versions, by: { normalizedKey(for: $0) })
            for variant in variants {
                let key = normalizedKey(variant.editionKey ?? "")
                let label = variant.editionRaw?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                    ? variant.editionRaw!.trimmingCharacters(in: .whitespacesAndNewlines)
                    : (versionsByKey[key]?.first?.editionDisplayLabel ?? standardLabel)
                let sortedParts = variant.parts.sorted { $0.partIndex < $1.partIndex }
                let partVersions = sortedParts.flatMap(\.versions)
                if !partVersions.isEmpty {
                    for version in partVersions {
                        if let supplied = versionsById[version.fileId] {
                            append(supplied, key: key, label: label)
                        }
                    }
                } else if let matching = versionsByKey[key] {
                    for version in matching {
                        append(version, key: key, label: label)
                    }
                }
            }
        }

        for version in versions {
            append(version, key: normalizedKey(for: version), label: version.editionDisplayLabel)
        }

        var serverOrder: [Int: Int] = [:]
        for (index, version) in versions.enumerated() where serverOrder[version.fileId] == nil {
            serverOrder[version.fileId] = index
        }

        return order.map { key in
            var editionVersions = groups[key] ?? []
            if editionVersions.count > 1 && !serverOrder.isEmpty {
                // When multiple presentations share one edition (e.g., a
                // multipart group plus a single file), keep the server's
                // top-level `versions` order across the merged list.
                editionVersions.sort { lhs, rhs in
                    (serverOrder[lhs.fileId] ?? Int.max) < (serverOrder[rhs.fileId] ?? Int.max)
                }
            }
            return Edition(
                id: key,
                label: labels[key] ?? standardLabel,
                versions: editionVersions
            )
        }
    }

    /// The label of a version with no named edition. It is data as well as
    /// text: `FileVersion.editionDisplayLabel` returns it and the download
    /// sheet compares against it, so it stays English and is translated only
    /// where it is shown.
    static let standardLabel = "Standard" // i18n-ignore: compared edition value; shown through displayLabel

    /// An edition label as shown: the catalog's "Standard" for the unnamed
    /// edition, otherwise the label from the file.
    static func displayLabel(_ label: String, locale: Locale) -> String {
        label == standardLabel ? AppLanguage.string(.detailEditionStandard, locale: locale) : label
    }

    /// The edition that owns `fileId`, if any.
    static func edition(forFileId fileId: Int?, in versions: [FileVersion]) -> Edition? {
        guard let fileId else { return nil }
        return editions(from: versions).first { edition in
            edition.versions.contains { $0.fileId == fileId }
        }
    }

    /// The edition whose key is `key` (an `Edition.id` or a server
    /// `edition_key`), if any. A present empty key names the unnamed
    /// edition; nil names none.
    static func edition(forKey key: String?, in versions: [FileVersion]) -> Edition? {
        guard let key else { return nil }
        let id = normalizedKey(key)
        return editions(from: versions).first { $0.id == id }
    }

    private static func normalizedKey(for version: FileVersion) -> String {
        normalizedKey(version.editionKey ?? "")
    }

    private static func normalizedKey(_ key: String) -> String {
        key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
