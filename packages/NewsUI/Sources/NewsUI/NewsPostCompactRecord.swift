import InlineStickerLayer
import Foundation
import TelegramTheme
import LoomCore
import LoomUI
import NewsRules
import TelegramCore

struct NewsPostRowTimes: Equatable {
    var fade: Double = 0

    mutating func advance(from previous: NewsPostRowItem, to item: NewsPostRowItem, now: Double) {
        if previous.feedback?.fading != true, item.feedback?.fading == true {
            fade = now
        }
        if item.feedback?.fading != true {
            fade = 0
        }
    }
}

struct NewsPostFresh: Equatable {
    let at: Double
    let delay: Double
    let first: Bool
    let last: Bool
    let landing: Bool

    var value: Value {
        .record(LoomRecord([
            "at": .double(at),
            "delay": .double(delay),
            "first": .bool(first),
            "last": .bool(last),
            "landing": .bool(landing),
        ]))
    }
}

struct NewsPostCascade: Equatable {
    let at: Double
    let delay: Double

    var value: Value {
        .record(["at": .double(at), "delay": .double(delay)])
    }
}

struct NewsPostBurst: Equatable {
    let kind: String
    let at: Double

    static let duration: Double = 1.0

    var value: Value {
        .record(["kind": .string(kind), "at": .double(at)])
    }
}

struct NewsReactionPulse: Equatable {
    let id: String
    let at: Double

    static let duration: Double = 1.0
}

struct NewsPostRowState: Equatable {
    var burst: NewsPostBurst?
    var reactionPulse: NewsReactionPulse?
    var reactionIcons: [String: String] = [:]
    var concealedReaction: String?
    var canReact = false
    var morphing = false
    var switches = 0
    var firstTileVisible = true
    var fresh: NewsPostFresh?
    var cascade: NewsPostCascade?
    var avatar = NewsStickyAvatars.RowAvatar.own
    var quiet = false
    var files: [Int: Double] = [:]
}

private extension CGRect {
    var slotFields: [String: Value] {
        ["y": .double(Double(minY)), "w": .double(Double(width)), "h": .double(Double(height))]
    }
}

extension NewsPostRowItem {
    var compactLayoutFrames: (text: CGRect, thumbnail: CGRect?) {
        let inset = compactLayout.inset
        let top = compactLayout.padding
        let text = CGRect(origin: CGPoint(x: inset, y: top + (measure?.headerHeight ?? Self.avatarSize) + 4), size: measure?.compactTextSize ?? .zero)
        let thumbnail = hasThumbnail ? CGRect(x: width - inset - compactLayout.side, y: top, width: compactLayout.side, height: compactLayout.side) : nil
        return (text, thumbnail)
    }

    var thumbnailImage: (name: String, spec: NewsRowImages.Spec)? {
        guard hasThumbnail, let media = post.media, let message = post.mediaMessage else { return nil }
        let size = CGSize(width: compactLayout.side, height: compactLayout.side)
        return NewsRowImages.image(account: context.account, message: message, media: media, size: size)
    }

    var statusBadge: (emoji: Int64?, kind: String?, size: CGSize)? {
        guard let size = statusSize else { return nil }
        let peer = badgePeer
        if peer.emojiStatus != nil, !peer.isScam, !peer.isFake {
            return (peer.id.toInt64(), nil, size)
        }
        return PremiumStatusControl.badge(peer._asPeer()).map { (nil, $0.rawValue, size) }
    }

    func headerFields(showsSelection: Bool = true) -> [String: Value] {
        let status = statusBadge
        var fields = [String: Value](minimumCapacity: 14)
        fields["identity"] = .string(post.identity)
        fields["name"] = .string(nameText)
        fields["date"] = .int(Int(post.message.timestamp))
        fields["statusEmoji"] = status?.emoji.map { .int(Int($0)) } ?? .null
        fields["statusKind"] = status?.kind.map(Value.string) ?? .null
        fields["statusW"] = .double(Double(status?.size.width ?? 0))
        fields["statusH"] = .double(Double(status?.size.height ?? 0))
        fields["selected"] = .bool(showsSelection && isActive)
        fields["active"] = .bool(showsSelection && usesSelectedForeground)
        if post.timestamp != post.message.timestamp {
            fields["timeDate"] = .int(Int(post.timestamp))
        }
        return fields
    }

    func record(key: Int, times: NewsPostRowTimes, avatar: String, state: NewsPostRowState, texts: NewsDrawnPostTexts?) -> NewsPostRowRecord {
        let started = NewsFeedTrace.enabled ? ProcessInfo.processInfo.systemUptime : 0
        guard let measure else { return NewsPostRowRecord(value: .null, images: [:], tiles: []) }
        let expandedMode = isExpanded
        let thumbnail = expandedMode ? nil : thumbnailImage
        var specs: [String: NewsRowImages.Spec] = [:]
        if let thumbnail {
            specs[thumbnail.name] = thumbnail.spec
        }
        var fields = headerFields()
        let compactText = expandedMode ? nil : compactBody
        fields["text"] = compactText?.spans ?? .list([])
        if post.translating { fields["translating"] = .double(Double(measure.compactTextSize.height)) }
        if !expandedMode { fields["compact"] = compactLayout.value }
        fields["fontSize"] = .double(Double(theme.fontSize))
        fields["header"] = .double(Double(measure.headerHeight))
        fields["thumb"] = .string(thumbnail?.name ?? "")
        fields["files"] = expandedMode ? .list([]) : .list(NewsPostFile.items(post).enumerated().map { $0.element.value(id: $0.offset) })
        fields["thumbDuration"] = .string(thumbnail?.spec.duration ?? "")
        fields["thumbProtected"] = .bool(thumbnail?.spec.isProtected ?? false)
        fields["thumbKind"] = .string(thumbnail?.spec.mediaKind ?? "")
        fields["kind"] = .string("post")
        fields["mode"] = .string(expandedMode ? "expanded" : "compact")
        fields["height"] = .double(Double(measure.height))
        fields["width"] = .double(Double(measure.width))
        fields["swipes"] = .bool(swipes)
        fields["fading"] = .bool(feedback?.fading == true)
        fields["label"] = .string(accessibilityLabel)
        fields["value"] = .string(compactText?.text.spoken ?? accessibilityValue)
        fields["reader"] = .bool(post.locksDisplayMode)
        fields["cardMatch"] = isReader ? .string(NewsPostFeedbackRowItem.cardMatch(post.identity)) : .null
        let gallery = (expandedMode || hasThumbnail) ? post.galleryItems : []
        let sharesMedia: Bool
        if isReader {
            sharesMedia = false
        } else if let thumbnail = expandedMode ? thumbnailImage : thumbnail, let first = gallery.first {
            sharesMedia = first.0.id == post.mediaMessage?.id && post.media == first.1 && thumbnail.spec.drawsWholePicture
        } else {
            sharesMedia = false
        }
        let shares = sharesMedia && state.firstTileVisible
        var tiles: [String] = []
        fields["key"] = .int(key)
        fields["thumbMatch"] = .string(shares ? "news_media_\(key)" : "news_thumb_\(key)")
        fields["avatar"] = .string(avatar)
        fields["hides"] = .bool(hidesSeparator || state.fresh.map { !$0.last } ?? false)
        fields["fadeAt"] = .double(times.fade)
        fields["appearAt"] = .double(state.cascade?.at ?? feedback?.appearTime ?? 0)
        fields["appearDelay"] = .double(state.cascade?.delay ?? NewsFeedbackTiming.appearDelay)
        fields["morphing"] = .bool(state.morphing)
        fields["quiet"] = .bool(state.quiet)
        fields["switches"] = .int(state.switches)
        fields["fresh"] = state.fresh?.value ?? .null
        fields["x"] = expandedMode ? measure.expandedLayout.map { layout in
            expandedValue(layout, key: key, gallery: gallery, statusWidth: fields["statusW"] ?? .null, nameHeight: measure.nameHeight, shares: shares, state: state, texts: texts, specs: &specs, tiles: &tiles)
        } ?? .null : .null
        if NewsFeedTrace.enabled { NewsFeedTrace.log("record \(post.identity) \(NewsFeedTrace.ms(from: started, digits: 3)) ms") }
        return NewsPostRowRecord(value: .record(LoomRecord(fields)), images: specs, tiles: tiles)
    }

    private func expandedValue(_ layout: NewsExpandedPostLayout, key: Int, gallery: [(EngineMessage, EngineMedia)], statusWidth: Value, nameHeight: CGFloat, shares: Bool, state: NewsPostRowState, texts: NewsDrawnPostTexts?,
                               specs: inout [String: NewsRowImages.Spec], tiles: inout [String]) -> Value {
        var fields: [String: Value] = [:]
        fields["nameH"] = .double(Double(nameHeight))
        fields["columnW"] = .double(Double(layout.columnWidth))
        fields["hasMore"] = .bool(layout.hasMore)
        fields["moreY"] = .double(Double(layout.bodyFrame.maxY))
        fields["statusW"] = statusWidth
        fields["galleryY"] = .double(Double(layout.galleryY))
        fields["galleryH"] = .double(Double(layout.gallerySize.height))
        fields["galleryW"] = .double(Double(layout.gallerySize.width))
        fields["grid"] = .bool(layout.isGrid)
        fields["gridW"] = .double(Double(layout.gallerySize.width))
        fields["username"] = isReader ? post.peer.addressName.flatMap { $0.isEmpty ? nil : Value.string($0) } ?? .null : .null
        fields["moreInline"] = moreInlineValue(layout)
        let made = tileValues(layout, key: key, gallery: gallery, shares: shares, specs: &specs)
        fields["tiles"] = .list(made.map(\.value))
        tiles = made.map(\.name)
        let files = layout.files.enumerated().map { index, file in
            let thumbnail = file.thumbnail(account: context.account)
            if let thumbnail {
                specs[thumbnail.name] = thumbnail.spec
            }
            let value = file.value(id: index, thumb: thumbnail?.name ?? "")
            guard let progress = state.files[index], case var .record(row) = value else { return value }
            row["progress"] = .double(progress)
            return .record(row)
        }
        fields["files"] = files.isEmpty ? .null : .record(LoomRecord([
            "y": .double(Double(layout.filesY)),
            "rows": .list(files),
        ]))
        fields["actions"] = actionsValue(layout)
        fields["body"] = drawnBodyValue(layout, texts: texts) ?? layout.body.map { slotValue(source: "news-body:\(key)", mount: $0.mountKey(recommendation: post.recommendation(for: post.message.id), surface: post.surface), frame: layout.bodyFrame) } ?? .null
        fields["preview"] = drawnPreviewValue(layout, texts: texts) ?? .null
        fields["avatarMode"] = .string(state.avatar.mode.rawValue)
        fields["avatarX"] = .double(Double(state.avatar.x))
        fields["bar"] = isReader ? .record(LoomRecord(["burst": state.burst?.value ?? .null, "motion": .bool(!NewsMorphMotion.reducesMotion)])) : .null
        fields["reactions"] = layout.reactions.map { reactionsValue($0.chips, y: layout.reactionsY, state: state) } ?? .null
        return .record(LoomRecord(fields))
    }

    private func tileValues(_ layout: NewsExpandedPostLayout, key: Int, gallery: [(EngineMessage, EngineMedia)], shares: Bool, specs: inout [String: NewsRowImages.Spec]) -> [(value: Value, name: String)] {
        var tiles: [(value: Value, name: String)] = []
        tiles.reserveCapacity(min(gallery.count, layout.galleryItems.count))
        for (index, ((message, media), frame)) in zip(gallery, layout.galleryItems).enumerated() {
            let (name, spec) = NewsRowImages.image(account: context.account, message: message, media: media, size: frame.size, fits: isReader)
            var tile: [String: Value] = [:]
            tile["id"] = .int(index)
            tile["x"] = .double(Double(layout.isGrid ? frame.minX : frame.minX + layout.bodyFrame.minX))
            if layout.isGrid {
                tile["y"] = .double(Double(frame.minY))
            }
            tile["w"] = .double(Double(frame.width))
            tile["h"] = .double(Double(frame.height))
            specs[name] = spec
            tile["image"] = .string(name)
            let drawing = spec.drawingSize
            if isReader, spec.drawsWholePicture, abs(drawing.width - frame.width) > 1 || abs(drawing.height - frame.height) > 1 {
                tile["blur"] = .string(NewsRowImages.blurName(name))
            }
            tile["duration"] = .string(spec.duration)
            tile["protected"] = .bool(spec.isProtected)
            tile["mediaKind"] = .string(spec.mediaKind)
            tile["match"] = .string(index == 0 && shares ? "news_media_\(key)" : "news_tile_\(key)_\(index)")
            tiles.append((.record(LoomRecord(tile)), name))
        }
        return tiles
    }

    private func slotValue(source: String, mount: String, frame: CGRect) -> Value {
        var slot = frame.slotFields
        slot["source"] = .string(source)
        slot["mount"] = .string(mount)
        return .record(LoomRecord(slot))
    }

    private func drawnBodyValue(_ layout: NewsExpandedPostLayout, texts: NewsDrawnPostTexts?) -> Value? {
        guard let body = layout.body, let spans = texts?.body else { return nil }
        var fields = layout.bodyFrame.slotFields
        fields["s"] = spans
        fields["tx"] = .double(Double(body.textOrigin.x))
        fields["ty"] = .double(Double(body.textOrigin.y))
        return .record(LoomRecord(fields))
    }

    private func drawnPreviewValue(_ layout: NewsExpandedPostLayout, texts: NewsDrawnPostTexts?) -> Value? {
        guard let preview = layout.preview?.drawnPreview, let parts = texts?.preview else { return nil }
        var fields = layout.previewFrame.slotFields
        fields["parts"] = parts
        fields["under"] = preview.under
        fields["over"] = preview.over
        fields["anchors"] = preview.anchors
        fields["ox"] = .double(Double(preview.origin.x))
        fields["oy"] = .double(Double(preview.origin.y))
        return .record(LoomRecord(fields))
    }

    private func chipFields(_ chip: NewsPostReactionChip) -> [String: Value] {
        var fields: [String: Value] = [
            "id": .string(chip.id), "count": .string(chip.count), "chosen": .bool(chip.chosen),
            "w": .double(Double(chip.width)), "stars": .bool(chip.reaction == .stars), "emoji": .null, "file": .null,
        ]
        if case let .builtin(emoji) = chip.reaction {
            fields["emoji"] = .string(emoji)
        }
        return fields
    }

    private func reactionsValue(_ reactions: [NewsPostReactionChip], y: CGFloat, state: NewsPostRowState) -> Value {
        let icons = state.reactionIcons
        let chips: [Value] = reactions.map { chip in
            var fields = chipFields(chip)
            fields["concealed"] = .bool(state.concealedReaction == chip.id)
            switch chip.reaction {
            case .builtin:
                if let icon = icons[chip.id] {
                    fields["file"] = .string(icon)
                }
            case let .custom(fileId):
                fields["file"] = .string(icons[chip.id] ?? "emoji:\(fileId)")
            case .stars:
                break
            }
            return .record(LoomRecord(fields))
        }
        return .record([
            "y": .double(Double(y)),
            "pulse": state.reactionPulse.map { .record(["id": .string($0.id), "at": .double($0.at)]) } ?? .null,
            "motion": .bool(!NewsMorphMotion.reducesMotion),
            "chips": .list(chips),
            "canReact": .bool(state.canReact),
        ])
    }

    private func moreInlineValue(_ layout: NewsExpandedPostLayout) -> Value {
        guard let point = layout.moreInline else { return .null }
        return .record(["x": .double(Double(point.x)), "y": .double(Double(point.y)), "w": .double(Double(NewsExpandedPostLayout.moreInlineWidth))])
    }

    private func actionsValue(_ layout: NewsExpandedPostLayout) -> Value {
        guard isReader, let y = layout.actionsY else { return .null }
        let attributes = post.message.attributes
        let thread = attributes.compactMap { $0 as? ReplyThreadMessageAttribute }.first
        let forwards = attributes.compactMap { ($0 as? ForwardCountMessageAttribute)?.count }.first
        let views = attributes.compactMap { ($0 as? ViewCountMessageAttribute)?.count }.first
        var fields: [String: Value] = [:]
        fields["y"] = .double(Double(y))
        fields["comments"] = .bool(thread != nil)
        fields["commentCount"] = thread.map { .int(Int($0.count)) } ?? .null
        fields["forward"] = .bool(!post.isCopyProtected)
        fields["forwards"] = forwards.map { .int(Int($0)) } ?? .null
        fields["views"] = views.map { .int(Int($0)) } ?? .null
        fields["feedback"] = .bool(feedback != nil)
        fields["liked"] = .bool(feedback?.liked == true)
        return .record(LoomRecord(fields))
    }

}

struct NewsPostRowRecord {
    let value: Value
    let images: [String: NewsRowImages.Spec]
    let tiles: [String]
}

struct NewsPostRowMeasure {
    let width: CGFloat
    let height: CGFloat
    let headerHeight: CGFloat
    let nameHeight: CGFloat
    let compactTextSize: CGSize
    let expandedLayout: NewsExpandedPostLayout?
}
