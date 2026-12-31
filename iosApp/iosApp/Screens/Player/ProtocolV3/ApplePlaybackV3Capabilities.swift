import AVFoundation
import CryptoKit
import Foundation

struct ApplePlaybackV3CapabilitySnapshot: Equatable {
    let capabilities: PlaybackV3CodecCapabilities
    let context: PlaybackV3ClientContext
    let hdrAvailability: ApplePlaybackHDRAvailability
    /// The media is for an AirPlay receiver, which fetches it from the server
    /// itself. Fixed for the attempt: the server pins how its URLs sign in.
    var isForReceiver = false
    /// The receiver's stream can carry subtitles.
    var carriesReceiverSubtitles = true

    var outputContextId: String? { context.output.outputContextId }

    /// An audio or display change refreshes the output, including its ID.
    /// The attempt still has the same set of possible input files.
    func updatingOutput(from observed: Self) -> Self {
        // The receiver's limits do not follow this device's own output.
        guard !isForReceiver else { return self }
        var updated = observed.capabilities
        updated.videoDecode = capabilities.videoDecode
        return Self(capabilities: updated, context: observed.context, hdrAvailability: observed.hdrAvailability)
    }

    /// Privacy-safe fields describing the exact output capability snapshot
    /// sent with this protocol-v3 attempt. Raw route UIDs and the derived
    /// output-context identifier intentionally stay out of hosted logs.
    var outputDiagnosticsLogFields: String {
        let hdr = context.output.hdrDetails
        let dolbyVisionProfiles = hdr?.dolbyVisionProfiles ?? []
        let profiles = dolbyVisionProfiles.isEmpty
            ? "none"
            : dolbyVisionProfiles.map(String.init).joined(separator: ",")
        let sinkType = context.output.sinkType.flatMap { $0.isEmpty ? nil : $0 } ?? "unknown"
        return
            "hdrOutputEligible=\(hdrAvailability.hdrPlaybackEligible) " +
            "hdr10=\(hdr?.hdr10 ?? false) " +
            "hdr10Plus=\(hdr?.hdr10Plus ?? false) " +
            "hlg=\(hdr?.hlg ?? false) " +
            "dolbyVision=\(!dolbyVisionProfiles.isEmpty) " +
            "dvModes=\(profiles) " +
            "sinkType=\(sinkType)"
    }
}

enum ApplePlaybackV3Capabilities {
    /// Features this client understands, advertised on every request.
    ///
    /// `layout_aware_passthrough` is deliberately absent: the server grants a
    /// validated passthrough claim only to a client that enumerates real sink
    /// channel layouts at `exact` audio evidence, and Apple attests neither.
    /// Advertising it would be a claim we cannot back.
    static let features = [
        PlaybackProtocolV3.planFeature,
        PlaybackProtocolV3.clientTransformFeature,
        PlaybackProtocolV3.routeDiagnosticsFeature,
        PlaybackProtocolV3.deviceQuirksFeature,
        PlaybackProtocolV3.seekReanchorFeature,
        PlaybackProtocolV3.outputChangeFeature,
        PlaybackProtocolV3.directStreamResumeFeature,
        PlaybackProtocolV3.headerAuthenticatedMediaFeature,
        PlaybackProtocolV3.softwareVideoDecodeFeature,
        PlaybackProtocolV3.embeddedSubtitlesFeature,
        PlaybackProtocolV3.hlsSubtitleRenditionsFeature,
        PlaybackProtocolV3.hlsRemuxSubtitleRenditionsFeature,
        PlaybackProtocolV3.pausedTimeoutFeature
    ]

    /// Audiobooks currently restart sessions at part boundaries and do not
    /// retain enough plan identity to request seek re-anchors in place. Their
    /// capability snapshot is audio-only, so it must not opt into the
    /// software-video planner contract either. The server never ends an
    /// audiobook for staying paused, so it does not claim that answer.
    static let audiobookFeatures = features.filter {
        $0 != PlaybackProtocolV3.seekReanchorFeature
            && $0 != PlaybackProtocolV3.pausedTimeoutFeature
            && $0 != PlaybackProtocolV3.softwareVideoDecodeFeature
            && $0 != PlaybackProtocolV3.embeddedSubtitlesFeature
            && $0 != PlaybackProtocolV3.hlsSubtitleRenditionsFeature
            && $0 != PlaybackProtocolV3.hlsRemuxSubtitleRenditionsFeature
    }

    /// `authorized_media_origins_v1` is negotiated per attempt rather than
    /// declared once, so it is never part of the static list above: the video
    /// path adds it only when the server advertises it, and both the audiobook
    /// surface and every capability report stay opted out. Audio validates
    /// media URLs as API-relative only, and adding the token there would let a
    /// plan hand it an absolute URL its resolver must reject anyway.
    ///
    /// `hls_subtitle_renditions_all_v1` is negotiated the same way: sent only to
    /// a server that advertises it, then repeated unchanged by every replan of
    /// the attempt.
    ///
    /// `forReceiver` leaves out header-authenticated media: an AirPlay
    /// receiver sends no header, so the server signs the media URL instead.
    static func startFeatures(
        authorizedMediaOrigins: Bool, subtitleRenditionsAll: Bool = false,
        forReceiver: Bool = false, receiverSubtitles: Bool = true
    ) -> [String] {
        var left: Set<String> = []
        if forReceiver {
            left.insert(PlaybackProtocolV3.headerAuthenticatedMediaFeature)
            if !receiverSubtitles {
                left.insert(PlaybackProtocolV3.hlsSubtitleRenditionsFeature)
                left.insert(PlaybackProtocolV3.hlsRemuxSubtitleRenditionsFeature)
            }
        }
        return features.filter { !left.contains($0) }
            + (authorizedMediaOrigins && !forReceiver ? [PlaybackProtocolV3.authorizedMediaOriginsFeature] : [])
            + (subtitleRenditionsAll && (!forReceiver || receiverSubtitles) ? [PlaybackProtocolV3.hlsSubtitleRenditionsAllFeature] : [])
    }

    /// The audiobook surface is migrated separately but uses the same Aether
    /// execution contract. Keep its first-build claim deliberately narrow.
    private static let audiobookAudioCodecs = [
        "aac", "ac3", "eac3", "alac", "mp3", "flac",
        "pcm", "pcm_s16le", "pcm_s24le"
    ]
    private static let audiobookOriginalContainers = ["mp4"] + AppleDecodeCapabilities.audioContainers
    private static let commonClaims = ["authenticated_stream_headers"]

    /// The Dolby Vision Profile 7 recipes Aether executes. Its route policy,
    /// not app code, is the `client` executor: it converts a Profile 7 RPU to
    /// Profile 8.1 when the live panel accepts Dolby Vision, and strips the
    /// Dolby Vision metadata down to the HDR10 base layer otherwise. Declaring
    /// them is what lets the server keep a DV7 source on `original_http`
    /// instead of remuxing it. The server gates `client_dv7_to_dv81` on the
    /// profiles in our `dolbyVisionProfiles` and `client_dv7_to_hdr10` on
    /// `hdr_details.hdr10`, both of which come from the same display
    /// snapshot, so no extra panel condition belongs here.
    ///
    /// Advertised on the `original_http` delivery only — the packaged
    /// deliveries are server-produced and carry no client recipe. These entries
    /// are only valid alongside `client_video_transformations_v1` in
    /// `features`; the server rejects the whole request if a `client` executor
    /// entry appears without that flag.
    static let clientTransformations = [
        PlaybackV3Transformation(
            name: "client_dv7_to_dv81",
            executor: "client",
            recipeVersion: "1",
            validatedClaims: [
                "profile7_rpu_converted_to_profile81",
                "hdr10_base_layer_preserved",
                "enhancement_layer_discarded"
            ]
        ),
        PlaybackV3Transformation(
            name: "client_dv7_to_hdr10",
            executor: "client",
            recipeVersion: "1",
            validatedClaims: [
                "dolby_vision_metadata_removed",
                "hdr10_base_layer_preserved",
                "enhancement_layer_discarded"
            ]
        )
    ]

    static func normalizedSubtitleCodec(_ codec: String) -> String {
        switch codec.lowercased() {
        case "srt": return "subrip"
        case "vtt": return "webvtt"
        case "tx3g": return "mov_text"
        case "pgs", "pgssub", "sup": return "hdmv_pgs_subtitle"
        case "dvdsub", "vobsub": return "dvd_subtitle"
        case "dvbsub": return "dvb_subtitle"
        default: return codec.lowercased()
        }
    }

    // The pinned Aether demuxer exposes FFmpeg stream ids and drains text and
    // bitmap packets from the original source. XSUB has no shipped decoder.
    // Transport streams (`ts`, and `m2ts` for Blu-ray BDAV) claim PGS only:
    // Aether reassembles a PGS display set split across MPEG-TS PES packets
    // before decoding it. Other codecs in a transport stream keep the server's
    // sidecar or burn-in route.
    static func nativeEmbeddedSubtitleCapabilities(containers: [String]) -> [PlaybackV3NativeEmbeddedSubtitleCapability] {
        var seen = Set<String>()
        return containers.map { $0.lowercased() == "matroska" ? "mkv" : $0.lowercased() }
            .filter { ["mkv", "mp4", "mov", "m4v", "webm", "ts", "m2ts"].contains($0) && seen.insert($0).inserted }.map {
            PlaybackV3NativeEmbeddedSubtitleCapability(
                container: $0,
                codecs: nativeEmbeddedSubtitleCodecs(container: $0),
                trackIdentity: "ffmpeg_stream_index",
                assStyling: true,
                fontAttachments: true
            )
        }
    }

    private static func nativeEmbeddedSubtitleCodecs(container: String) -> [String] {
        switch container {
        case "mkv": return ["subrip", "ass", "ssa", "webvtt", "hdmv_pgs_subtitle", "dvd_subtitle", "dvb_subtitle"]
        case "webm": return ["webvtt"]
        case "ts", "m2ts": return ["hdmv_pgs_subtitle"]
        default: return ["mov_text"]
        }
    }

    static func snapshot(
        videoCapabilityMode requestedMode: AppleDecodeCapabilities.StreamingVideoCapabilityMode? = nil,
        sourceVersions: [FileVersion] = []
    ) -> ApplePlaybackV3CapabilitySnapshot {
        let hdrAvailability = ApplePlaybackHDRAvailability.probe()
        let output = outputSnapshot(hdrAvailability: hdrAvailability)
        let videoCapabilityMode = requestedMode ?? AppleDecodeCapabilities.streamingVideoCapabilityMode
        let usesAetherDeclaration = videoCapabilityMode == .aetherDeclared
        let videoDecode: [PlaybackV3VideoDecodeCapability]
        switch videoCapabilityMode {
        case .aetherDeclared:
            videoDecode = AppleDecodeCapabilities.playbackV3VideoDecode(AppleDecodeCapabilities.declaredOnlineVideo.decode)
        case .appleTVHD:
            let interlacedH264 = sourceVersions.contains { version in
                let video = version.videoTracks?.first
                return video?.interlaced == true && (video?.codec ?? version.codecVideo)?.lowercased() == "h264"
            }
            videoDecode = AppleDecodeCapabilities.playbackV3VideoDecode(
                AppleDecodeCapabilities.appleTVHDVideoDecode(interlacedH264: interlacedH264)
            )
        case .platformAttested:
            videoDecode = AppleDecodeCapabilities.playbackV3VideoDecodeAttestation()
        }
        let videoCodecs = AppleDecodeCapabilities.streamingVideoCodecs(for: videoCapabilityMode)
        let hardwareVideoCodecs = AppleDecodeCapabilities.hardwareVideoCodecs

        // Aether owns demux/decode on original HTTP. On iOS and Apple TV 4K
        // the capability snapshot declares the pinned build: Aether's
        // load-time probe chooses native or software decode and a typed load
        // failure enters the existing bounded V3 replan path. The narrower
        // packaged delivery lists below still describe what the server may
        // emit directly to the native receiver path.
        let audioCodecs = AppleDecodeCapabilities.streamingAudioCodecs(for: videoCapabilityMode)
        let containers = AppleDecodeCapabilities.streamingContainers(for: videoCapabilityMode)
        let hdr = output.hdrDetails?.claimsAnyHDR ?? false

        let capabilities = PlaybackV3CodecCapabilities(
            // V3 skips hardware levels on platform_attested entries. Report
            // the HD's explicit limits with the declared tier that checks them.
            videoEvidence: videoCapabilityMode == .platformAttested
                ? PlaybackProtocolV3.Evidence.platformAttested
                : PlaybackProtocolV3.Evidence.declared,
            // These are the exact codecs accepted by the pinned Aether build,
            // not codecs attested by an Apple audio-decoder probe.
            audioEvidence: PlaybackProtocolV3.Evidence.declared,
            codecsVideo: videoCodecs,
            codecsVideoHardware: hardwareVideoCodecs,
            codecsAudio: audioCodecs,
            containers: containers,
            maxResolution: AppleDecodeCapabilities.streamingMaxResolutionToken(for: videoCapabilityMode),
            hdr: hdr,
            hdrDetails: output.hdrDetails,
            // No passthrough entries: Apple routes audio through the system
            // mixer and cannot enumerate a receiver's per-codec channel
            // layouts, so there is nothing here the server could validate.
            audioPassthrough: output.audioPassthrough,
            videoDecode: videoDecode
        )

        let aetherSubtitles = PlaybackV3DeliverySubtitleCapabilities(
            nativeEmbedded: nativeEmbeddedSubtitleCapabilities(containers: containers),
            embeddedText: true,
            sidecarText: true,
            // The libass overlay consumes raw ASS events, script styles, and
            // embedded or authenticated sidecar font attachments.
            assStyling: true,
            embeddedBitmap: true,
            sidecarBitmap: false,
            fontAttachments: true
        )
        let managesOriginalDynamicRange = usesAetherDeclaration || managesOriginalDynamicRangeOnMac
        // The HD uses the same exact audio stream probe as Apple TV 4K.
        // Keeping the original for a non-default audio track also lets
        // Aether read embedded subtitles without waiting for extraction.
        let selectsOriginalAudio = usesAetherDeclaration || videoCapabilityMode == .appleTVHD
        let originalHTTPClaims = commonClaims
            + ["client_subtitle_overlay"]
            + (managesOriginalDynamicRange ? [PlaybackProtocolV3.clientManagedDynamicRangeClaim] : [])
            + (selectsOriginalAudio ? [PlaybackProtocolV3.clientSelectedAudioTrackClaim] : [])
        let packagedSubtitles = PlaybackV3DeliverySubtitleCapabilities(
            embeddedText: true,
            sidecarText: true,
            assStyling: true,
            embeddedBitmap: false,
            sidecarBitmap: false,
            fontAttachments: true
        )
        let deliveries = [
            PlaybackProtocolV3.DeliveryClass.originalHTTP: PlaybackV3DeliveryCapability(
                enabled: true,
                supportedOnDevice: true,
                failureReason: nil,
                containers: containers,
                videoCodecs: videoCodecs,
                audioDecodeCodecs: audioCodecs,
                audioPassthroughCodecs: [],
                maxChannels: 8,
                hdrDetails: output.hdrDetails,
                subtitles: aetherSubtitles,
                features: [],
                authHeaderRefresh: false,
                validatedClaims: originalHTTPClaims,
                transformations: clientTransformations
            ),
            PlaybackProtocolV3.DeliveryClass.progressive: PlaybackV3DeliveryCapability(
                enabled: true,
                supportedOnDevice: true,
                failureReason: nil,
                containers: ["mp4", "mov", "m4v"],
                videoCodecs: AppleDecodeCapabilities.packagedVideoCodecs,
                audioDecodeCodecs: ["aac", "ac3", "eac3", "alac", "mp3"],
                audioPassthroughCodecs: [],
                maxChannels: 8,
                hdrDetails: output.hdrDetails,
                subtitles: packagedSubtitles,
                features: [],
                authHeaderRefresh: false,
                validatedClaims: commonClaims,
                transformations: []
            ),
            PlaybackProtocolV3.DeliveryClass.hls: PlaybackV3DeliveryCapability(
                enabled: true,
                supportedOnDevice: true,
                failureReason: nil,
                containers: ["hls", "mpegts", "fmp4", "mp4"],
                // The remote-HLS bypass is intentionally narrower than the
                // original-source Aether route.
                videoCodecs: AppleDecodeCapabilities.packagedVideoCodecs,
                audioDecodeCodecs: ["aac", "ac3", "eac3"],
                audioPassthroughCodecs: [],
                maxChannels: 8,
                hdrDetails: output.hdrDetails,
                subtitles: packagedSubtitles,
                features: [],
                authHeaderRefresh: false,
                validatedClaims: commonClaims,
                transformations: []
            )
        ]

        let context = PlaybackV3ClientContext(
            protocolVersion: PlaybackProtocolV3.version,
            formFactor: formFactor,
            appVersion: appVersion,
            appBuild: appBuild,
            appChannel: appChannel,
            device: deviceContext,
            output: output,
            deliveries: deliveries
        )
        return ApplePlaybackV3CapabilitySnapshot(
            capabilities: capabilities,
            context: context,
            hdrAvailability: hdrAvailability
        )
    }

    /// What an AirPlay receiver plays: server HLS and nothing else, with
    /// subtitles in the stream or in the picture. Whatever this device would
    /// decode or draw itself never reaches the receiver's screen.
    ///
    /// A stream with subtitles is a multivariant playlist, which has to say
    /// when its video is HDR, and an Apple TV refuses one that does. So an
    /// HDR title plays in HDR without subtitles, on the plain playlist, and
    /// the server tone-maps it to SDR when the viewer wants them.
    static func receiverSnapshot(
        sourceIsHDR: Bool = false, wantsSubtitles: Bool = true
    ) -> ApplePlaybackV3CapabilitySnapshot {
        let base = snapshot()
        let playsHDR = sourceIsHDR && !wantsSubtitles
        let videoCodecs = ["h264", "hevc"]
        let audioCodecs = ["aac", "ac3", "eac3"]
        let containers = ["hls", "mpegts", "fmp4", "mp4"]
        let hdr = PlaybackV3HDRCapabilities(hdr10: playsHDR, hdr10Plus: false, hlg: playsHDR, dolbyVisionProfiles: [])
        let capabilities = PlaybackV3CodecCapabilities(
            videoEvidence: PlaybackProtocolV3.Evidence.declared,
            audioEvidence: PlaybackProtocolV3.Evidence.declared,
            codecsVideo: videoCodecs,
            codecsVideoHardware: videoCodecs,
            codecsAudio: audioCodecs,
            containers: containers,
            maxResolution: base.capabilities.maxResolution,
            hdr: hdr.claimsAnyHDR,
            hdrDetails: hdr,
            audioPassthrough: nil,
            videoDecode: AppleDecodeCapabilities.playbackV3VideoDecodeAttestation()
                .filter { $0.hardware && videoCodecs.contains($0.codec) }
        )
        let hls = PlaybackV3DeliveryCapability(
            enabled: true,
            supportedOnDevice: true,
            failureReason: nil,
            containers: containers,
            videoCodecs: videoCodecs,
            audioDecodeCodecs: audioCodecs,
            audioPassthroughCodecs: [],
            maxChannels: 8,
            hdrDetails: hdr,
            subtitles: PlaybackV3DeliverySubtitleCapabilities(
                embeddedText: true,
                // The server puts a text track in the stream only for a
                // client that takes text; without it every track is burned in.
                sidecarText: true,
                assStyling: false,
                embeddedBitmap: false,
                sidecarBitmap: false,
                fontAttachments: false
            ),
            features: [],
            authHeaderRefresh: false,
            validatedClaims: [],
            transformations: []
        )
        let output = base.context.output
        return ApplePlaybackV3CapabilitySnapshot(
            capabilities: capabilities,
            context: PlaybackV3ClientContext(
                protocolVersion: base.context.protocolVersion,
                formFactor: base.context.formFactor,
                appVersion: base.context.appVersion,
                appBuild: base.context.appBuild,
                appChannel: base.context.appChannel,
                device: base.context.device,
                output: PlaybackV3OutputContext(
                    hdrDetails: hdr,
                    audioPassthrough: nil,
                    currentSink: output.currentSink,
                    sinkType: output.sinkType,
                    outputContextId: output.outputContextId
                ),
                deliveries: [PlaybackProtocolV3.DeliveryClass.hls: hls]
            ),
            hdrAvailability: base.hdrAvailability,
            isForReceiver: true,
            carriesReceiverSubtitles: !playsHDR
        )
    }

    /// A Mac keeps the bounded codec attestation, so the HDR originals the
    /// server sends it are mostly hardware-decoded HEVC. Aether routes those
    /// through AVPlayer, which maps HDR onto an SDR display itself, so the
    /// server need not tone-map them. Intel Macs keep server tone mapping.
    /// The claim makes the server ignore the output HDR evidence, and nothing
    /// on macOS forces an HDR original to SDR output, so the Mac drops it
    /// while the HDR setting is off.
    static func macManagesOriginalDynamicRange(machineIdentifier: String, hdrEnabled: Bool) -> Bool {
        hdrEnabled && machineIdentifier == "arm64"
    }

    private static var managesOriginalDynamicRangeOnMac: Bool {
        #if os(macOS)
        macManagesOriginalDynamicRange(
            machineIdentifier: AppleDecodeCapabilities.machineIdentifier,
            hdrEnabled: PlayerSettings.shared.hdrEnabled
        )
        #else
        false
        #endif
    }

    /// Capability evidence for Aether's audio-only execution mode. Keep every
    /// advertised delivery executable without relying on a video surface.
    static func audiobookSnapshot(
        videoCapabilityMode requestedMode: AppleDecodeCapabilities.StreamingVideoCapabilityMode? = nil
    ) -> ApplePlaybackV3CapabilitySnapshot {
        let base = snapshot(videoCapabilityMode: requestedMode)
        let noSubtitles = PlaybackV3DeliverySubtitleCapabilities(
            embeddedText: false,
            sidecarText: false,
            assStyling: false,
            embeddedBitmap: false,
            sidecarBitmap: false,
            fontAttachments: false
        )
        let deliveries = [
            PlaybackProtocolV3.DeliveryClass.originalHTTP: PlaybackV3DeliveryCapability(
                enabled: true,
                supportedOnDevice: true,
                failureReason: nil,
                containers: audiobookOriginalContainers,
                videoCodecs: [],
                audioDecodeCodecs: audiobookAudioCodecs,
                audioPassthroughCodecs: [],
                maxChannels: 8,
                hdrDetails: nil,
                subtitles: noSubtitles,
                features: [],
                authHeaderRefresh: false,
                validatedClaims: commonClaims,
                transformations: []
            ),
            PlaybackProtocolV3.DeliveryClass.progressive: PlaybackV3DeliveryCapability(
                enabled: true,
                supportedOnDevice: true,
                failureReason: nil,
                containers: ["mp4", "mov", "m4v"],
                videoCodecs: [],
                audioDecodeCodecs: ["aac", "ac3", "eac3", "alac", "mp3"],
                audioPassthroughCodecs: [],
                maxChannels: 8,
                hdrDetails: nil,
                subtitles: noSubtitles,
                features: [],
                authHeaderRefresh: false,
                validatedClaims: commonClaims,
                transformations: []
            ),
            PlaybackProtocolV3.DeliveryClass.hls: PlaybackV3DeliveryCapability(
                enabled: true,
                supportedOnDevice: true,
                failureReason: nil,
                containers: ["hls", "mpegts", "fmp4", "mp4"],
                videoCodecs: [],
                audioDecodeCodecs: ["aac", "ac3", "eac3"],
                audioPassthroughCodecs: [],
                maxChannels: 8,
                hdrDetails: nil,
                subtitles: noSubtitles,
                features: [],
                authHeaderRefresh: false,
                validatedClaims: commonClaims,
                transformations: []
            )
        ]
        let capabilities = PlaybackV3CodecCapabilities(
            videoEvidence: base.capabilities.videoEvidence,
            audioEvidence: base.capabilities.audioEvidence,
            codecsVideo: [],
            codecsVideoHardware: [],
            codecsAudio: audiobookAudioCodecs,
            containers: audiobookOriginalContainers,
            maxResolution: nil,
            hdr: false,
            hdrDetails: nil,
            audioPassthrough: nil,
            videoDecode: []
        )
        let output = PlaybackV3OutputContext(
            hdrDetails: nil,
            audioPassthrough: nil,
            currentSink: base.context.output.currentSink,
            sinkType: base.context.output.sinkType,
            outputContextId: base.context.output.outputContextId
        )
        let context = PlaybackV3ClientContext(
            protocolVersion: base.context.protocolVersion,
            formFactor: base.context.formFactor,
            appVersion: base.context.appVersion,
            appBuild: base.context.appBuild,
            appChannel: base.context.appChannel,
            device: base.context.device,
            output: output,
            deliveries: deliveries
        )
        return ApplePlaybackV3CapabilitySnapshot(
            capabilities: capabilities,
            context: context,
            hdrAvailability: base.hdrAvailability
        )
    }

    private static func outputSnapshot(
        hdrAvailability: ApplePlaybackHDRAvailability
    ) -> PlaybackV3OutputContext {
        // This describes the active output, not just formats the decoder can
        // open. The server gives output HDR evidence precedence over device
        // decoder evidence, so a hardcoded device-wide claim could select an
        // HDR route for an SDR display chain.
        let hdrCapabilities = hdrDetails(
            hdr10: PlayerSettings.shared.hdrEnabled && hdrAvailability.supportsHDR10,
            hlg: PlayerSettings.shared.hdrEnabled && hdrAvailability.supportsHLG,
            dolbyVision: PlayerSettings.shared.hdrEnabled
                && PlayerSettings.shared.dolbyVisionEnabled
                && hdrAvailability.supportsDolbyVision
        )

        let sink: String
        let sinkType: String
        #if os(macOS)
        sink = "default"
        sinkType = "mac"
        #else
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        sink = outputs.map { $0.uid }.sorted().joined(separator: ",")
        sinkType = outputs.map { $0.portType.rawValue }.sorted().joined(separator: ",")
        #endif
        let hdrIdentity =
            "\(hdrCapabilities.hdr10)|\(hdrCapabilities.hdr10Plus)|\(hdrCapabilities.hlg)|" +
            hdrCapabilities.dolbyVisionProfiles.map(String.init).joined(separator: ",")
        let identity = [platformName, formFactor, sink, sinkType, hdrIdentity].joined(separator: "|")
        return PlaybackV3OutputContext(
            hdrDetails: hdrCapabilities,
            // Apple cannot enumerate receiver codec/layout passthrough facts,
            // and platform-attested audio evidence never earns passthrough.
            audioPassthrough: nil,
            currentSink: boundedField(sink),
            sinkType: boundedField(sinkType),
            outputContextId: outputContextId(identity)
        )
    }

    static func hdrDetails(
        hdr10: Bool,
        hlg: Bool,
        dolbyVision: Bool
    ) -> PlaybackV3HDRCapabilities {
        PlaybackV3HDRCapabilities(
            hdr10: hdr10,
            // Apple exposes no independent HDR10+ output attestation.
            hdr10Plus: false,
            hlg: hlg,
            dolbyVisionProfiles: dolbyVision ? [5, 8] : []
        )
    }

    /// A stable, opaque token for the current output route.
    ///
    /// The server only ever compares this for equality — in attempt keys and
    /// plan invalidation — so a digest of the route identity is exactly as
    /// useful as the identity itself, and stays inside the contract's 128-byte
    /// field bound however many sinks are attached.
    private static func outputContextId(_ identity: String) -> String {
        let digest = SHA256.hash(data: Data(identity.utf8))
        return "apple:" + digest.map { String(format: "%02x", $0) }.joined().prefix(16)
    }

    /// Truncate to the contract's 128-character limit for free-form context
    /// strings; an over-long value is rejected outright by the server.
    private static func boundedField(_ value: String) -> String? {
        guard !value.isEmpty else { return nil }
        return String(value.prefix(128))
    }

    private static var platformName: String {
        #if os(tvOS)
        "tvos"
        #elseif os(macOS)
        "macos"
        #else
        "ios"
        #endif
    }

    private static var formFactor: String {
        #if os(tvOS)
        "tv"
        #elseif os(macOS)
        "desktop"
        #else
        "mobile"
        #endif
    }

    // Version/build/channel come from the same readers the HTTP headers use,
    // so the two carriers cannot disagree about the same running binary. They
    // deliberately do NOT go through `AppleDeviceIdentity.current`: that
    // initializer also resolves the keychain-backed device id, and a capability
    // snapshot has no need to block on the keychain. A missing Info.plist key
    // reports `unknown` rather than a plausible-looking "0".
    private static var appVersion: String {
        AppleDeviceIdentity.bundleAppVersion
    }

    private static var appBuild: String {
        AppleDeviceIdentity.bundleAppBuild
    }

    private static var appChannel: String {
        AppleDeviceIdentity.buildChannel
    }

    private static var deviceContext: PlaybackV3DeviceContext {
        let machine = AppleDecodeCapabilities.machineIdentifier
        let version = ProcessInfo.processInfo.operatingSystemVersion
        var details = ["os_name": platformName]
        if !machine.isEmpty {
            details["machine"] = machine
        }
        #if targetEnvironment(simulator)
        details["simulator"] = "true"
        #endif
        return PlaybackV3DeviceContext(
            platform: platformName,
            osVersion: "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)",
            manufacturer: "Apple",
            model: boundedField(machine),
            platformDetails: details
        )
    }
}
