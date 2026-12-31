import InputDataUI
import TelegramMediaImages
import LoomApp

final class GalleryThumbnails {
    let images = LoomMediaImages()
    var onUpdate: ((Value) -> Void)?
    private let policy = GalleryInteractionPolicy()
    private(set) var items: [MGalleryItem] = []
    var ends: [Value] = []

    func item(_ key: String) -> MGalleryItem? { items.first { $0.identifier == key } }

    func layoutItems(with galleryItems: [MGalleryItem], selectedIndex requested: Int, animated: Bool) {
        let (index, range) = thumbnailSelection(count: galleryItems.count, requested: requested) { galleryItems[$0].entry }
        let shown = galleryItems[range], known = Set(items.map(\.stableId))
        for item in shown where !known.contains(item.stableId) && (item is MGalleryPhotoItem || item is MGalleryPeerPhotoItem) { item.fetch() }
        let pictures = Dictionary(shown.compactMap { item in Self.thumbnail(for: item).map { (item.identifier, $0) } }, uniquingKeysWith: { $1 })
        images.remove(items.map(\.identifier).filter { pictures[$0] == nil })
        images.update(pictures)
        items = Array(shown)
        onUpdate?(.record([
            "index": .int(index), "total": .int(galleryItems.count), "ends": .list(ends), "animated": .bool(animated),
            "selectedKey": galleryItems.indices.contains(index) ? .string(galleryItems[index].identifier) : .null,
            "items": .list(items.map { item in
                .record(["id": .string(item.identifier), "hasImage": .bool(pictures[item.identifier] != nil),
                         "protected": .bool(item.entry.isProtected(cachedData: item.cachedPeerData))])
            }),
        ]))
    }

    func thumbnailSelection(count: Int, requested: Int, entry: (Int) -> GalleryEntry) -> (index: Int, range: Range<Int>) {
        let facts = (0 ..< count).map { Self.thumbnailFacts(entry($0)) }
        guard case let .record(selection) = policy.decide("thumbnails", .list(facts), .int(requested)),
              let index = selection["index"]?.asInt,
              let start = selection["start"]?.asInt, let end = selection["end"]?.asInt,
              start >= 0, start <= end, end <= count else { return (requested, 0 ..< 0) }
        return (index, start ..< end)
    }

    private static func thumbnailFacts(_ entry: GalleryEntry) -> Value {
        let kind: String
        switch entry {
        case .message: kind = "message"
        case .photo: kind = "photo"
        case .media: kind = "media"
        case .instantMedia: kind = "instantMedia"
        }
        let message = entry.message
        return .record([
            "kind": .string(kind),
            "group": message?.groupInfo.map { .int(Int($0.stableId)) } ?? .null,
            "messageId": message.map { .int(Int($0.id.id)) } ?? .null,
            "peer": message.map { .int(Int($0.id.peerId.toInt64())) } ?? .null,
            "rich": .bool(message?.richText != nil),
        ])
    }

    private static func thumbnail(for item: MGalleryItem) -> LoomMediaImages.Item? {
        let account = item.context.account
        if let photo = item as? MGalleryPhotoItem, let dimensions = photo.media.representations.first?.dimensions.size {
            let reference = photo.entry.reference(for: photo.media)
            return .init(media: photo.media, dimensions: dimensions) { scale in
                chatWebpageSnippetPhoto(account: account, imageReference: reference, scale: scale, small: true, applyOrientation: true)
            }
        }
        if let peerPhoto = item as? MGalleryPeerPhotoItem, let dimensions = peerPhoto.media.representations.first?.dimensions.size {
            let reference = peerPhoto.entry.reference(for: peerPhoto.media)
            return .init(media: peerPhoto.media, dimensions: dimensions) { scale in
                chatMessagePhoto(account: account, imageReference: reference, scale: scale)
            }
        }
        let file = (item as? MGalleryGIFItem)?.media ?? (item as? MGalleryVideoItem)?.media
        if let file {
            let reference = item.entry.reference(for: file)
            return .init(media: file, dimensions: file.videoSize) { scale in
                chatMessageVideo(account: account, fileReference: reference, scale: scale)
            }
        }
        return nil
    }
}
