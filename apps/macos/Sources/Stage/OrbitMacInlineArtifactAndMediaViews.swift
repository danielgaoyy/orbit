import AppKit
import AVFoundation
import OrbitAppleDesign
import QuartzCore
import SwiftUI

// MARK: - Native Liquid Glass Inline Artifact Card (`<orbit-artifact ... />`)

struct OrbitMacInlineArtifactCard: View {
    private let store: OrbitMacAppStore?
    private let explicitHostId: String?
    let directive: OrbitParsedInlineArtifactDirective
    let palette: OrbitPalette
    private let onOpen: (() -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered: Bool = false
    @State private var cachedSummary: FfiArtifactSummary? = nil

    init(
        store: OrbitMacAppStore,
        directive: OrbitParsedInlineArtifactDirective,
        palette: OrbitPalette,
        hostId: String? = nil
    ) {
        self.store = store
        self.explicitHostId = hostId
        self.directive = directive
        self.palette = palette
        self.onOpen = nil
    }

    init(
        optionalStore: OrbitMacAppStore?,
        directive: OrbitParsedInlineArtifactDirective,
        palette: OrbitPalette,
        hostId: String? = nil,
        onOpen: (() -> Void)? = nil
    ) {
        self.store = optionalStore
        self.explicitHostId = hostId
        self.directive = directive
        self.palette = palette
        self.onOpen = onOpen
    }

    private var resolvedStore: OrbitMacAppStore? {
        store ?? (NSApp?.delegate as? OrbitMacAppDelegate)?.appStore
    }

    private var resolvedHostId: String? {
        if let explicitHostId, !explicitHostId.isEmpty {
            return explicitHostId
        }
        guard let targetStore = resolvedStore else { return nil }
        return targetStore.activeInspectorScope?.hostId
            ?? targetStore.fleet.selectedHostId
            ?? targetStore.fleet.hosts.first?.hostId
    }

    private func lookupMatchedSummary() -> FfiArtifactSummary? {
        guard let targetStore = resolvedStore else { return nil }
        let artifacts: [FfiArtifactSummary] = {
            if let hId = resolvedHostId,
               let hostArtifacts = targetStore.fleet.hostDetailsById[hId]?.artifacts,
               !hostArtifacts.isEmpty {
                return hostArtifacts
            }
            return targetStore.activeArtifacts
        }()
        guard !artifacts.isEmpty else { return nil }
        if let id = directive.id, !id.isEmpty,
           let byId = artifacts.first(where: { $0.artifactId == id }) {
            return byId
        }
        if let title = directive.title, !title.isEmpty,
           let byTitle = artifacts.first(where: { $0.title.caseInsensitiveCompare(title) == .orderedSame }) {
            return byTitle
        }
        return nil
    }

    private var displayTitle: String {
        if let title = directive.title, !title.isEmpty { return title }
        if let summary = cachedSummary, !summary.title.isEmpty { return summary.title }
        if let id = directive.id, !id.isEmpty { return id }
        return OrbitL10n.tr("Artifact")
    }

    private var subtitleText: String {
        if let summary = cachedSummary {
            if let lang = summary.language, !lang.isEmpty {
                return "\(OrbitL10n.tr("Artifact")) · \(lang)"
            }
            if let mime = summary.mimeType, !mime.isEmpty {
                return "\(OrbitL10n.tr("Artifact")) · \(mime)"
            }
        }
        if let uri = directive.resourceUri, !uri.isEmpty {
            return uri
        }
        if let id = directive.id, !id.isEmpty {
            return "\(OrbitL10n.tr("Artifact")) · \(id)"
        }
        return OrbitL10n.tr("Open in Artifacts")
    }

    private var iconName: String {
        let lowerUri = (directive.resourceUri ?? cachedSummary?.mimeType ?? "").lowercased()
        if lowerUri.contains("html") || lowerUri.contains("ui://") {
            return "macwindow"
        }
        if lowerUri.contains("svg") || lowerUri.contains("image") || lowerUri.contains("chart") {
            return "chart.xyaxis.line"
        }
        if lowerUri.contains("markdown") || lowerUri.contains("doc") {
            return "doc.richtext"
        }
        return "sparkles.rectangle.stack"
    }

    var body: some View {
        Button {
            if let onOpen {
                onOpen()
            } else {
                openArtifactInInspector()
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: iconName)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(palette.fgPrimary)
                    .frame(width: 30, height: 30)
                    .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text(displayTitle)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(palette.fgPrimary)
                        .lineLimit(1)
                    Text(subtitleText)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.fgMuted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 8)

                HStack(spacing: 3) {
                    Text(OrbitL10n.tr("Open"))
                        .font(.system(size: 11, weight: .medium))
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 10, weight: .semibold))
                }
                .foregroundStyle(isHovered ? palette.fgPrimary : palette.fgSecondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .frame(maxWidth: 440, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(isHovered ? palette.activeRowFill : palette.elevated)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(isHovered ? palette.borderDefault : palette.hairline, lineWidth: 0.5)
            )
            .animation(OrbitMotion.resolve(OrbitMotion.fast, reduceMotion: reduceMotion), value: isHovered)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering && OrbitMacScrollPhysicsController.shared.isActivelyScrolling {
                return
            }
            isHovered = hovering
        }
        .onAppear {
            if cachedSummary == nil {
                cachedSummary = lookupMatchedSummary()
            }
        }
        .onChange(of: directive) { _, _ in
            cachedSummary = lookupMatchedSummary()
        }
        .help(OrbitL10n.fmt("Open artifact %@", displayTitle))
    }

    private func openArtifactInInspector() {
        guard let targetStore = resolvedStore else { return }
        let summary = lookupMatchedSummary() ?? cachedSummary
        cachedSummary = summary
        let resolvedTitle: String = {
            if let title = directive.title, !title.isEmpty { return title }
            if let summary, !summary.title.isEmpty { return summary.title }
            return displayTitle
        }()
        let targetId = directive.id ?? summary?.artifactId ?? directive.resourceUri
        let targetHost = resolvedHostId
        targetStore.openInspectorTab(
            .artifacts,
            title: resolvedTitle,
            targetId: targetId,
            explicitHostId: targetHost
        )
        if let artifactId = directive.id ?? summary?.artifactId, !artifactId.isEmpty {
            Task { @MainActor in
                await targetStore.loadArtifactDetail(artifactId: artifactId)
            }
        }
    }
}

// MARK: - Inline Audio / Video Player Card (Play/Pause, Scrubbing, Cite [MM:SS], Expand)

struct OrbitMacInlineMediaPlayerView: View {
    private let store: OrbitMacAppStore?
    let pathOrUrl: String
    let alt: String
    let modality: OrbitMacMediaModality
    let palette: OrbitPalette
    private let onResolveURL: ((String) async -> URL?)?
    private let onExpandOverride: (() -> Void)?
    private let onCiteOverride: ((String, Double) -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var resolvedURL: URL?
    @State private var posterURL: URL?
    @State private var posterImage: NSImage?
    @State private var didResolve: Bool = false
    @State private var isPlayerActivated: Bool = false
    @State private var player: AVPlayer?
    @State private var isPlaying: Bool = false
    @State private var currentTime: Double = 0
    @State private var duration: Double = 0
    @State private var isScrubbing: Bool = false
    @State private var scrubPosition: Double = 0
    @State private var timeObserverToken: Any?
    @State private var observedPlayer: AVPlayer?
    @State private var endObserver: NSObjectProtocol?
    @State private var durationLoadTask: Task<Void, Never>?
    @State private var justCited: Bool = false
    @State private var citeResetTask: Task<Void, Never>?
    @State private var loadError: String?

    init(
        store: OrbitMacAppStore,
        pathOrUrl: String,
        alt: String,
        modality: OrbitMacMediaModality,
        palette: OrbitPalette
    ) {
        self.store = store
        self.pathOrUrl = pathOrUrl
        self.alt = alt
        self.modality = modality
        self.palette = palette
        self.onResolveURL = nil
        self.onExpandOverride = nil
        self.onCiteOverride = nil
    }

    init(
        optionalStore: OrbitMacAppStore?,
        pathOrUrl: String,
        alt: String,
        modality: OrbitMacMediaModality,
        palette: OrbitPalette,
        onResolveURL: ((String) async -> URL?)? = nil,
        onExpandOverride: (() -> Void)? = nil,
        onCiteOverride: ((String, Double) -> Void)? = nil
    ) {
        self.store = optionalStore
        self.pathOrUrl = pathOrUrl
        self.alt = alt
        self.modality = modality
        self.palette = palette
        self.onResolveURL = onResolveURL
        self.onExpandOverride = onExpandOverride
        self.onCiteOverride = onCiteOverride
    }

    private var resolvedStore: OrbitMacAppStore? {
        store ?? (NSApp?.delegate as? OrbitMacAppDelegate)?.appStore
    }

    private var displayTitle: String {
        let trimmedAlt = alt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedAlt.isEmpty { return trimmedAlt }
        let base = OrbitPathLogic.basename(pathOrUrl)
        return base.isEmpty ? pathOrUrl : base
    }

    private var displayedSeconds: Double {
        isScrubbing ? scrubPosition : currentTime
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if modality == .video {
                videoStageArea
            }
            controlBar
        }
        .frame(maxWidth: modality == .video ? 480 : 440, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(palette.elevated)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.borderDefault, lineWidth: 0.5)
        )
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onDisappear {
            teardownPlayer()
            citeResetTask?.cancel()
            citeResetTask = nil
        }
        .task(id: pathOrUrl) {
            await resolveMediaAsset()
        }
    }

    @ViewBuilder
    private var videoStageArea: some View {
        ZStack {
            Color.black.opacity(0.92)
            if isPlayerActivated, let player {
                OrbitInlineVideoLayerView(player: player)
            } else if let posterImage {
                Image(nsImage: posterImage)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            } else {
                videoPosterPlaceholder
            }

            if !isPlayerActivated {
                Button {
                    activateAndTogglePlay()
                } label: {
                    Image(systemName: "play.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(Color.white)
                        .frame(width: 48, height: 48)
                        .background(Color.black.opacity(0.55), in: Circle())
                        .overlay(Circle().strokeBorder(Color.white.opacity(0.32), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Play video"))
            }
        }
        .frame(height: 240)
        .frame(maxWidth: .infinity)
        .clipped()
    }

    private var videoPosterPlaceholder: some View {
        VStack(spacing: 6) {
            Image(systemName: "film")
                .font(.system(size: 26))
                .foregroundStyle(Color.white.opacity(0.45))
            Text(displayTitle)
                .font(.system(size: 12))
                .foregroundStyle(Color.white.opacity(0.65))
                .lineLimit(1)
        }
    }

    private var controlBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    activateAndTogglePlay()
                } label: {
                    Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(palette.onPrimary)
                        .frame(width: 26, height: 26)
                        .background(palette.primary, in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(resolvedURL == nil && didResolve)
                .help(isPlaying ? OrbitL10n.tr("Pause") : OrbitL10n.tr("Play"))

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 5) {
                        Image(systemName: modality.symbolName)
                            .font(.system(size: 11))
                            .foregroundStyle(palette.fgMuted)
                        Text(displayTitle)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.fgPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    if let loadError {
                        Text(loadError)
                            .font(.system(size: 11))
                            .foregroundStyle(palette.warning)
                            .lineLimit(1)
                    } else {
                        let cur = OrbitMacMediaURLHelper.formatDuration(displayedSeconds)
                        let tot = duration > 0 ? OrbitMacMediaURLHelper.formatDuration(duration) : "--:--"
                        Text("\(cur) / \(tot)")
                            .font(.system(size: 11, design: .monospaced).monospacedDigit())
                            .foregroundStyle(palette.fgMuted)
                    }
                }

                Spacer(minLength: 6)

                // Cite [MM:SS]
                Button {
                    citeCurrentTimestamp()
                } label: {
                    let stamp = OrbitMacMediaURLHelper.formatDuration(displayedSeconds)
                    HStack(spacing: 4) {
                        Image(systemName: justCited ? "checkmark" : "quote.opening")
                            .font(.system(size: 10, weight: .semibold))
                        Text(justCited ? OrbitL10n.tr("Cited") : OrbitL10n.fmt("Cite [%@]", stamp))
                            .font(.system(size: 11, weight: .medium, design: .monospaced).monospacedDigit())
                    }
                    .foregroundStyle(justCited ? palette.added : palette.fgPrimary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(palette.subtleFill, in: Capsule())
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Cite current timestamp in Composer"))

                // Expand in Media Preview Lightbox
                Button {
                    expandInPreview()
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.fgSecondary)
                        .frame(width: 24, height: 24)
                        .background(palette.subtleFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .help(OrbitL10n.tr("Expand"))
            }

            // Interactive scrubbing bar
            let maxDuration = max(duration, 0.1)
            Slider(
                value: Binding(
                    get: { min(max(0, displayedSeconds), maxDuration) },
                    set: { next in
                        scrubPosition = next
                        if !isScrubbing {
                            seek(to: next)
                        }
                    }
                ),
                in: 0...maxDuration,
                onEditingChanged: { editing in
                    isScrubbing = editing
                    if !editing {
                        seek(to: scrubPosition)
                    }
                }
            )
            .controlSize(.mini)
            .disabled(player == nil && resolvedURL == nil)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .background(palette.drawer)
    }

    private func resolveMediaAsset() async {
        teardownPlayer()
        isPlayerActivated = false
        currentTime = 0
        duration = 0
        scrubPosition = 0
        resolvedURL = nil
        posterURL = nil
        posterImage = nil
        didResolve = false
        loadError = nil
        let url: URL?
        if let direct = OrbitMacAppStore.isAllowedDirectRemoteMediaURL(pathOrUrl) {
            url = direct
        } else if let onResolveURL {
            url = await onResolveURL(pathOrUrl)
        } else if let targetStore = resolvedStore {
            url = await targetStore.resolveMediaURLAsync(pathOrUrl: pathOrUrl)
        } else {
            url = nil
        }
        guard !Task.isCancelled else { return }
        resolvedURL = url
        didResolve = true
        if url == nil {
            loadError = OrbitL10n.tr("Media unavailable")
        }
        if let url, modality == .video,
           let pURL = OrbitMacMediaURLHelper.videoPosterURL(from: url, maxEdge: 960) {
            posterURL = pURL
            if let cached = OrbitStageImageCache.shared.cachedImage(for: pURL, maxPixelDimension: 960) {
                posterImage = cached
            } else {
                let loaded = await OrbitStageImageCache.shared.loadImage(url: pURL, maxPixelDimension: 960)
                if !Task.isCancelled {
                    posterImage = loaded
                }
            }
        }
    }

    private func ensurePlayerPrepared() -> AVPlayer? {
        if let player { return player }
        guard let resolvedURL else { return nil }
        let streamURL = modality == .video
            ? OrbitMacMediaURLHelper.videoStreamURL(from: resolvedURL, fast: true)
            : resolvedURL
        let item = AVPlayerItem(url: streamURL)
        let newPlayer = AVPlayer(playerItem: item)
        player = newPlayer
        isPlayerActivated = true
        observedPlayer = newPlayer

        durationLoadTask?.cancel()
        durationLoadTask = Task { @MainActor in
            do {
                let loadedDuration = try await item.asset.load(.duration)
                guard !Task.isCancelled, player === newPlayer else { return }
                let secs = CMTimeGetSeconds(loadedDuration)
                if secs.isFinite && secs > 0 {
                    duration = secs
                }
            } catch {
                // Duration will also update via periodic observer once stream metadata is ready.
            }
        }

        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        timeObserverToken = newPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { time in
            let secs = CMTimeGetSeconds(time)
            guard secs.isFinite && secs >= 0 else { return }
            Task { @MainActor in
                if !isScrubbing {
                    currentTime = secs
                }
                if duration <= 0, let curItem = player?.currentItem {
                    let dur = CMTimeGetSeconds(curItem.duration)
                    if dur.isFinite && dur > 0 {
                        duration = dur
                    }
                }
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { _ in
            Task { @MainActor in
                isPlaying = false
                player?.seek(to: .zero)
                currentTime = 0
            }
        }
        return newPlayer
    }

    private func activateAndTogglePlay() {
        guard let active = ensurePlayerPrepared() else { return }
        if isPlaying {
            active.pause()
            isPlaying = false
        } else {
            active.play()
            isPlaying = true
        }
    }

    private func seek(to seconds: Double) {
        guard let active = ensurePlayerPrepared() else { return }
        let cmTime = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
        active.seek(to: cmTime, toleranceBefore: .zero, toleranceAfter: .zero)
        currentTime = seconds
    }

    private func citeCurrentTimestamp() {
        let secs = displayedSeconds
        if let onCiteOverride {
            onCiteOverride(pathOrUrl, secs)
        } else {
            resolvedStore?.citeMediaTimestampInComposer(path: pathOrUrl, timestampSeconds: secs)
        }
        justCited = true
        citeResetTask?.cancel()
        citeResetTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 1_500_000_000)
            } catch {
                return
            }
            if !Task.isCancelled {
                justCited = false
            }
        }
    }

    private func expandInPreview() {
        player?.pause()
        isPlaying = false
        if let onExpandOverride {
            onExpandOverride()
        } else {
            resolvedStore?.openMediaPreview(pathOrUrl: pathOrUrl, alt: displayTitle, mediaKind: modality.rawValue)
        }
    }

    private func teardownPlayer() {
        durationLoadTask?.cancel()
        durationLoadTask = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        if let token = timeObserverToken, let owner = observedPlayer {
            owner.removeTimeObserver(token)
        }
        timeObserverToken = nil
        observedPlayer = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        isPlaying = false
    }
}

private struct OrbitInlineVideoLayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> OrbitPlayerLayerHostView {
        let view = OrbitPlayerLayerHostView()
        view.playerLayer.player = player
        return view
    }

    func updateNSView(_ nsView: OrbitPlayerLayerHostView, context: Context) {
        if nsView.playerLayer.player !== player {
            nsView.playerLayer.player = player
        }
    }
}

private final class OrbitPlayerLayerHostView: NSView {
    let playerLayer = AVPlayerLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        playerLayer.videoGravity = .resizeAspect
        layer?.addSublayer(playerLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        CATransaction.commit()
    }
}
