import Foundation
import SwiftUI

enum OpenSourceAcknowledgements {
    struct Resource: Sendable {
        let title: String
        let name: String
        var fileExtension: String? = "txt"
    }

    /// The AGPL's "Appropriate Legal Notices" for the Silo code in Auger:
    /// copyright, no warranty, the license and its additional permission, and
    /// where the source is published (this build's archive when stamped).
    static let siloNotice = """
    Copyright (C) 2026 Silo Media L.L.C. and contributors.

    Auger is a modified version of Silo Apple. The Silo code is free software: \
    you can redistribute it and/or modify it under the terms of the GNU Affero \
    General Public License as published by the Free \
    Software Foundation, either version 3 of the License, or (at your option) \
    any later version, with the additional permission for app store \
    distribution reproduced below.

    Auger is distributed in the hope that it will be useful, but WITHOUT ANY \
    WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS \
    FOR A PARTICULAR PURPOSE. See the GNU Affero General Public License below \
    for more details.

    Auger source code: \(SiloLegalLinks.sourceCode.absoluteString)

    The Silo name, logo, and wordmark are trademarks of Silo Media L.L.C. and \
    are not licensed under the AGPL.
    """

    /// The first two resources are the repository's own LICENSE and
    /// APPSTORE-EXCEPTION.md, copied into the bundle by project.yml.
    static let resources: [Resource] = [
        Resource(title: "GNU Affero General Public License version 3", name: "LICENSE", fileExtension: nil), // i18n-ignore: license title, legal text
        Resource(title: "Silo Apple App Store / DRM Exception", name: "APPSTORE-EXCEPTION", fileExtension: "md"), // i18n-ignore: license title, legal text
        Resource(title: "Overview and provenance", name: "README"), // i18n-ignore: heading inside the English-only license text
        Resource(
            title: "AetherEngine — LGPL 3 and Apple Store / DRM Exception", // i18n-ignore: license title, legal text
            name: "AetherEngine-LGPL-3.0-App-Store-Exception"
        ),
        Resource(title: "GNU General Public License version 3", name: "GPL-3.0"), // i18n-ignore: license title, legal text
        Resource(title: "Anime4K — MIT", name: "Anime4K-MIT"), // i18n-ignore: license title, legal text
        Resource(title: "FFmpegBuild and FFmpeg — LGPL 2.1", name: "FFmpegBuild-LGPL-2.1"), // i18n-ignore: license title, legal text
        Resource(title: "dav1d — BSD 2-Clause", name: "dav1d-BSD-2-Clause"), // i18n-ignore: license title, legal text
        Resource(title: "zimg — WTFPL version 2", name: "zimg-WTFPL"), // i18n-ignore: license title, legal text
        Resource(title: "libzvbi ure.c — MIT", name: "libzvbi-ure-MIT"), // i18n-ignore: license title, legal text
        Resource(title: "LibDovi packaging — MIT", name: "LibDovi-Packaging-MIT"), // i18n-ignore: license title, legal text
        Resource(title: "libdovi — MIT", name: "libdovi-MIT"), // i18n-ignore: license title, legal text
        Resource(title: "Nuke and NukeUI — MIT", name: "Nuke-MIT"), // i18n-ignore: license title, legal text
        Resource(title: "Silo Direct — BSD 3-Clause", name: "SiloDirect-BSD-3-Clause"), // i18n-ignore: license title, legal text
        Resource(title: "Silo Direct's Go runtime and modules", name: "SiloDirect-Third-Party-Notices"), // i18n-ignore: license title, legal text
        Resource(title: "SwiftLibass — MIT", name: "SwiftLibass-MIT"), // i18n-ignore: license title, legal text
        Resource(title: "libass — ISC", name: "libass-ISC"), // i18n-ignore: license title, legal text
        Resource(title: "Fontconfig", name: "Fontconfig"), // i18n-ignore: license title, legal text
        Resource(title: "FreeType — FreeType License", name: "FreeType"), // i18n-ignore: license title, legal text
        Resource(title: "FriBidi — LGPL 2.1", name: "FriBidi-LGPL-2.1"), // i18n-ignore: license title, legal text
        Resource(title: "HarfBuzz", name: "HarfBuzz"), // i18n-ignore: license title, legal text
        Resource(title: "libpng", name: "libpng"), // i18n-ignore: license title, legal text
        Resource(title: "ThumbHash decoder — MIT", name: "ThumbHash-MIT"), // i18n-ignore: license title, legal text
    ]

    /// One titled license text per resource.
    struct Entry: Identifiable, Sendable {
        let id: String
        let text: String
    }

    /// Silo's own notice first, then the resources in order.
    static let entries: [Entry] = [Entry(id: "Auger", text: "Auger\n=====\n\n\(siloNotice)")] + resourceEntries

    private static let resourceEntries: [Entry] = resources.map { resource in
        let body: String
        if let url = resourceURL(for: resource),
           let contents = try? String(contentsOf: url, encoding: .utf8) {
            body = contents.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            let file = [resource.name, resource.fileExtension].compactMap { $0 }.joined(separator: ".")
            body = "The bundled license resource \(file) is unavailable."
        }

        return Entry(
            id: resource.name,
            text: "\(resource.title)\n\(String(repeating: "=", count: resource.title.count))\n\n\(body)"
        )
    }

    struct Block: Identifiable, Sendable {
        let license: String
        let firstLine: Int
        let text: String

        // The lazy stack shares one set of IDs across all the licenses.
        var id: String { "\(license):\(firstLine)" }
    }

    // A single Text for the Go notices can scroll through blank screens
    // even with all 3,400 lines in the accessibility tree. Break only at
    // line endings, retaining blank lines and indentation.
    static let blocks: [Block] = entries.flatMap { entry in
        let lines = entry.text.split(separator: "\n", omittingEmptySubsequences: false)
        let linesPerBlock = 32
        return stride(from: 0, to: lines.count, by: linesPerBlock).map { start in
            Block(license: entry.id, firstLine: start, text: lines[start...].prefix(linesPerBlock).joined(separator: "\n"))
        }
    }

    static func resourceURL(for resource: Resource) -> URL? {
        Bundle.main.url(
            forResource: resource.name,
            withExtension: resource.fileExtension,
            subdirectory: "OpenSourceLicenses"
        ) ?? Bundle.main.url(forResource: resource.name, withExtension: resource.fileExtension)
    }
}

private struct LicenseText: View {
    var body: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(OpenSourceAcknowledgements.blocks) { block in
                let startsNewLicense = block.firstLine == 0 && block.license != OpenSourceAcknowledgements.entries.first?.id
                Text(verbatim: block.text)
                    .padding(.top, startsNewLicense ? 32 : 0)
            }
        }
    }
}

struct OpenSourceAcknowledgementsView: View {
    var body: some View {
        ScrollView {
            LicenseText()
                .font(.system(.footnote, design: .monospaced))
                .foregroundStyle(Color.siloOnSurface)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
                #if !os(tvOS)
                .textSelection(.enabled)
                #endif
        }
        #if os(macOS)
        .siloPageBackground()
        #else
        .background(Color.siloBackground)
        #endif
        .navigationTitle(Text(.settingsAboutOpenSourceLicenses))
        .siloNavigationTitleDisplayMode(.inline)
        .siloToolbarColorSchemeDark()
    }
}

#if os(tvOS)
struct TVOpenSourceAcknowledgementsOverlay: View {
    let dismiss: () -> Void

    @FocusState private var focusedElement: FocusedElement?

    var body: some View {
        ZStack {
            Color.black.opacity(0.82)
                .ignoresSafeArea()

            VStack(alignment: .leading, spacing: 24) {
                HStack(spacing: 24) {
                    VStack(alignment: .leading, spacing: 7) {
                        Text(.settingsAboutCreditsHeaderTv)
                            .font(.system(size: 15, weight: .semibold, design: .monospaced))
                            .tracking(2)
                            .foregroundStyle(Color.siloSecondaryText)

                        Text(.settingsAboutAcknowledgements)
                            .font(.system(size: 38, weight: .semibold))
                            .foregroundStyle(Color.siloOnSurface)
                    }

                    Spacer(minLength: 40)

                    Button(.commonDone, action: dismiss)
                        .font(.system(size: 24, weight: .semibold))
                        .frame(width: 210)
                        .buttonStyle(TVSettingsPaneRowStyle())
                        .focused($focusedElement, equals: .done)
                }

                ScrollView(.vertical) {
                    // Passive content: the scroll view stays the one focus
                    // target, so the services read first without new stops.
                    VStack(alignment: .leading, spacing: 28) {
                        ForEach(ThirdPartyCredits.credits) { credit in
                            ThirdPartyCreditRow(
                                credit: credit,
                                nameFont: .system(size: 24, weight: .semibold),
                                detailFont: .system(size: 20),
                                logoHeight: 20
                            )
                        }
                        Text(ThirdPartyCredits.trademarkNotice)
                            .font(.system(size: 20))
                            .foregroundStyle(Color.siloSecondaryText)

                        LicenseText()
                            .font(.system(size: 20, design: .monospaced))
                            .foregroundStyle(Color.siloOnSurface)
                            .padding(.top, 12)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                }
                .focusable()
                .focused($focusedElement, equals: .document)
                .accessibilityLabel(Text(.settingsAboutAcknowledgementsLabel))
            }
            .padding(40)
            .frame(maxWidth: 1500, maxHeight: 900, alignment: .topLeading)
            .background(
                RoundedRectangle(cornerRadius: 32, style: .continuous)
                    .fill(Color.siloSurfaceElevated)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 32, style: .continuous)
                    .strokeBorder(Color.siloChromeRestingBorder, lineWidth: 1)
            }
            .focusSection()
            .defaultFocus($focusedElement, .document, priority: .userInitiated)
        }
        .onAppear { focusedElement = .document }
        .onExitCommand(perform: dismiss)
    }

    private enum FocusedElement: Hashable {
        case document
        case done
    }
}
#endif
