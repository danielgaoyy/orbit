import AVKit
import SwiftUI
import UIKit

enum InlineMediaKind: String, Sendable {
    case video
    case image
}

struct InlineMediaRef: Identifiable, Hashable, Sendable {
    let path: String
    let filename: String
    let kind: InlineMediaKind

    var id: String { path }
}

enum InlineMediaExtractor {
    private static let videoExtensions: Set<String> = ["mp4", "mov", "webm", "m4v"]
    private static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "webp", "gif"]
    private static let regex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?:file://)?((?:/|~/)(?:[^\s`'"<>()\[\]{}*|]+?)\.(?:mp4|mov|webm|m4v|png|jpe?g|webp|gif))(?=$|[\s`'"<>()\[\]{},;:!?\u3000-\u303F\uFF00-\uFFEF])"#,
        options: [.caseInsensitive]
    )

    static func extract(from blocks: [FfiRichBlock], fallbackText: String) -> [InlineMediaRef] {
        var combined: [String] = []
        if !fallbackText.isEmpty {
            combined.append(fallbackText)
        }
        func collectSpans(_ spans: [FfiInlineSpan]) {
            for s in spans {
                if !s.text.isEmpty { combined.append(s.text) }
                if let url = s.linkUrl, !url.isEmpty { combined.append(url) }
            }
        }
        for block in blocks {
            switch block {
            case let .heading(_, spans),
                 let .paragraph(spans),
                 let .listItem(_, _, _, _, spans),
                 let .blockQuote(spans):
                collectSpans(spans)
            case let .codeBlock(_, rawCode, _, _, _):
                if !rawCode.isEmpty { combined.append(rawCode) }
            case let .table(_, headers, rows):
                for h in headers { collectSpans(h.spans) }
                for r in rows {
                    for c in r.cells { collectSpans(c.spans) }
                }
            case .horizontalRule, .mathBlock:
                break
            }
        }
        return extract(from: combined.joined(separator: "\n"))
    }

    static func extract(from text: String) -> [InlineMediaRef] {
        guard !text.isEmpty, let regex else { return [] }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        var seen = Set<String>()
        var out: [InlineMediaRef] = []
        for match in matches {
            guard match.numberOfRanges > 1 else { continue }
            var raw = ns.substring(with: match.range(at: 1))
            if raw.isEmpty || raw.hasPrefix("//") { continue }
            while let last = raw.last, [".", ",", ";", ":"].contains(String(last)) {
                raw.removeLast()
            }
            let normalized = raw.hasPrefix("~/") ? String(raw.dropFirst(1)) : raw
            let parts = normalized.split(separator: "/").filter { !$0.isEmpty }
            guard parts.count >= 2 else { continue }
            guard !seen.contains(raw) else { continue }
            seen.insert(raw)
            let filename = String(parts.last ?? Substring(raw))
            let ext = (filename as NSString).pathExtension.lowercased()
            let kind: InlineMediaKind = videoExtensions.contains(ext) ? .video : .image
            guard videoExtensions.contains(ext) || imageExtensions.contains(ext) else { continue }
            out.append(InlineMediaRef(path: raw, filename: filename, kind: kind))
            if out.count >= 8 { break }
        }
        return out
    }
}

@MainActor
private final class InlineMediaCache {
    static let shared = InlineMediaCache()

    enum Entry {
        case image(UIImage, UInt64)
        case video(URL, UInt64)
        case failed
    }

    private var entries: [String: Entry] = [:]

    func get(_ key: String) -> Entry? { entries[key] }

    func set(_ key: String, entry: Entry) {
        if entries.count > 48 {
            entries.removeAll(keepingCapacity: true)
        }
        entries[key] = entry
    }

    func writeTempVideo(data: Data, key: String, ext: String) -> URL? {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("orbit-inline-media", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let safeExt = ext.isEmpty ? "mp4" : ext
        let fileUrl = dir.appendingPathComponent("\(abs(key.hashValue)).\(safeExt)")
        do {
            try data.write(to: fileUrl, options: .atomic)
            return fileUrl
        } catch {
            return nil
        }
    }
}

private struct FullscreenMediaItem: Identifiable {
    let id = UUID()
    let media: InlineMediaRef
    let image: UIImage?
    let videoUrl: URL?
}

struct InlineMediaPreviewStrip: View {
    let hostId: String
    let cwd: String
    let items: [InlineMediaRef]
    let readFile: @Sendable (String, String, String) async -> FfiWorkspaceFile?

    @State private var fullscreenItem: FullscreenMediaItem? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(items) { item in
                InlineMediaPreviewCard(
                    hostId: hostId,
                    cwd: cwd,
                    media: item,
                    readFile: readFile,
                    onOpenFullscreen: { fs in
                        fullscreenItem = fs
                    }
                )
            }
        }
        .padding(.top, 6)
        .fullScreenCover(item: $fullscreenItem) { fs in
            FullscreenMediaOverlayView(item: fs) {
                fullscreenItem = nil
            }
        }
    }
}

private struct InlineMediaPreviewCard: View {
    let hostId: String
    let cwd: String
    let media: InlineMediaRef
    let readFile: @Sendable (String, String, String) async -> FfiWorkspaceFile?
    let onOpenFullscreen: (FullscreenMediaItem) -> Void

    @Environment(\.orbitPalette) private var palette
    @State private var state: LoadState = .loading
    @State private var player: AVPlayer? = nil

    private enum LoadState {
        case loading
        case image(UIImage, UInt64)
        case video(URL, UInt64)
        case failed
    }

    private var cacheKey: String { "\(hostId)::\(media.path)" }

    var body: some View {
        contentView
            .task(id: cacheKey) {
                await loadMedia()
            }
            .onDisappear {
                player?.pause()
            }
    }

    @ViewBuilder
    private var contentView: some View {
        switch state {
        case .failed:
            EmptyView()
        case .loading:
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(media.filename)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        case let .image(uiImage, sizeBytes):
            VStack(alignment: .leading, spacing: 0) {
                ZStack(alignment: .topTrailing) {
                    Image(uiImage: uiImage)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: 320, maxHeight: 240)
                        .background(Color.black.opacity(0.05))
                        .onTapGesture {
                            onOpenFullscreen(FullscreenMediaItem(media: media, image: uiImage, videoUrl: nil))
                        }
                    Button {
                        onOpenFullscreen(FullscreenMediaItem(media: media, image: uiImage, videoUrl: nil))
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(7)
                            .background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .padding(8)
                }
                footer(icon: "photo", sizeBytes: sizeBytes)
            }
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Color(.separator), lineWidth: 1)
            )
        case let .video(url, sizeBytes):
            VStack(alignment: .leading, spacing: 0) {
                ZStack(alignment: .topTrailing) {
                    if let player {
                        VideoPlayer(player: player)
                            .frame(maxWidth: 340, minHeight: 200, maxHeight: 240)
                            .background(Color.black)
                    } else {
                        ZStack {
                            Color.black
                            Image(systemName: "play.circle.fill")
                                .font(.system(size: 44))
                                .foregroundStyle(.white.opacity(0.9))
                        }
                        .frame(maxWidth: 340, minHeight: 190, maxHeight: 220)
                        .onTapGesture {
                            let p = AVPlayer(url: url)
                            player = p
                            p.play()
                        }
                    }
                    Button {
                        player?.pause()
                        onOpenFullscreen(FullscreenMediaItem(media: media, image: nil, videoUrl: url))
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(7)
                            .background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .padding(8)
                }
                footer(icon: "film", sizeBytes: sizeBytes)
            }
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Color(.separator), lineWidth: 1)
            )
        }
    }

    private func footer(icon: String, sizeBytes: UInt64) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 11))
                .foregroundStyle(Color.secondary)
            Text(media.filename)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(Color.secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            Text(formatBytes(sizeBytes))
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(Color.secondary.opacity(0.8))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(.secondarySystemBackground))
    }

    private func formatBytes(_ bytes: UInt64) -> String {
        if bytes >= 1024 * 1024 {
            return String(format: "%.1f MB", Double(bytes) / (1024.0 * 1024.0))
        }
        return "\(max(1, bytes / 1024)) KB"
    }

    @MainActor
    private func loadMedia() async {
        if let cached = InlineMediaCache.shared.get(cacheKey) {
            switch cached {
            case let .image(img, sz): state = .image(img, sz)
            case let .video(url, sz): state = .video(url, sz)
            case .failed: state = .failed
            }
            return
        }
        guard let file = await readFile(hostId, cwd, media.path),
              !file.truncated,
              !file.content.isEmpty,
              let data = Data(base64Encoded: file.content, options: .ignoreUnknownCharacters)
        else {
            InlineMediaCache.shared.set(cacheKey, entry: .failed)
            state = .failed
            return
        }
        if file.contentKind == "video" || media.kind == .video {
            let ext = (media.filename as NSString).pathExtension.lowercased()
            if let url = InlineMediaCache.shared.writeTempVideo(data: data, key: cacheKey, ext: ext) {
                InlineMediaCache.shared.set(cacheKey, entry: .video(url, file.sizeBytes))
                state = .video(url, file.sizeBytes)
            } else {
                InlineMediaCache.shared.set(cacheKey, entry: .failed)
                state = .failed
            }
        } else if let img = UIImage(data: data) {
            InlineMediaCache.shared.set(cacheKey, entry: .image(img, file.sizeBytes))
            state = .image(img, file.sizeBytes)
        } else {
            InlineMediaCache.shared.set(cacheKey, entry: .failed)
            state = .failed
        }
    }
}

private struct FullscreenMediaOverlayView: View {
    let item: FullscreenMediaItem
    let onDismiss: () -> Void

    @State private var player: AVPlayer? = nil

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            if let videoUrl = item.videoUrl {
                VideoPlayer(player: player)
                    .ignoresSafeArea()
                    .onAppear {
                        let p = AVPlayer(url: videoUrl)
                        player = p
                        p.play()
                    }
                    .onDisappear {
                        player?.pause()
                    }
            } else if let img = item.image {
                ScrollView([.horizontal, .vertical], showsIndicators: false) {
                    Image(uiImage: img)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: UIScreen.main.bounds.width, maxHeight: UIScreen.main.bounds.height)
                }
                .onTapGesture {
                    onDismiss()
                }
            }
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(10)
                    .background(Color.white.opacity(0.2), in: Circle())
            }
            .padding(.top, 16)
            .padding(.trailing, 16)
        }
    }
}
