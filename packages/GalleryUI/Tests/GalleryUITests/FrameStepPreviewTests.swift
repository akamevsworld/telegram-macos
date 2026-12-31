import LoomApp
import LoomUI
import MediaPlayerCore
import SwiftSignalKit
import XCTest
@testable import GalleryUI

final class FrameStepPreviewTests: XCTestCase {
    func testFrameStepPreviewSkipsWaitingForDataAndDeliversImage() throws {
        let expected = try XCTUnwrap(LoomBitmap.image([UInt8](repeating: 0, count: 64), width: 4, height: 4, bytesPerRow: 16, space: LoomRasterSpace.sRGB))
        let stream = Signal<MediaPlayerFramePreviewResult, NoError> { subscriber in
            subscriber.putNext(.waitingForData)
            subscriber.putNext(.image(expected))
            subscriber.putCompletion()
            return EmptyDisposable
        }
        var received: LoomPixelImage?
        _ = firstFrameStepImage(from: stream).start(next: { image in
            received = image
        })
        XCTAssertTrue(received === expected)
        let playback = GalleryVideoPlayback(context: GalleryAdReportTests.Context())
        let next = try XCTUnwrap(LoomBitmap.image([UInt8](repeating: 9, count: 64), width: 4, height: 4, bytesPerRow: 16, space: LoomRasterSpace.sRGB))
        var shown: [String: LoomPixelImage] = [:]
        let show = { (image: LoomPixelImage) in playback.updatePreviewFrame(image, size: .zero, quarterTurn: false, place: "stepFrame") }
        let ask = { (name: String, width: Double) in _ = playback.images.loadImage("galleryVideo:stepFrame:\(name)", size: CGSize(width: width, height: 4), scale: 1) { image, _ in shown["\(name) \(width)"] = image } }
        show(expected)
        ask("1", 4)
        ask("1", 8)
        show(next)
        XCTAssertTrue(shown.count == 2 && shown.values.allSatisfy { $0 === next })
        playback.hidePreview("stepFrame")
        show(expected)
        XCTAssertTrue(shown.values.allSatisfy { $0 === next })
        ask("2", 4)
        XCTAssertTrue(shown["2 4.0"] === expected)
    }
}
