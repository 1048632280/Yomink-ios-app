import UIKit
import XCTest
@testable import Yomink

final class LandscapeArtworkTests: XCTestCase {
    private func id(_ color: UInt8, _ scene: UInt8, _ sky: UInt8) -> UUID {
        UUID(uuid: (color, scene, sky, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
    }

    func testAllScenesAndSkyCombinations() {
        XCTAssertEqual(LandscapeArtwork.scenes.count, 3)
        let sun = LandscapeArtwork.sun.path
        let moon = LandscapeArtwork.moon.path
        XCTAssertFalse(sun === moon)
        for scene in UInt8(0)..<3 {
            let original = LandscapeArtwork(bookID: id(0, scene, 0))
            XCTAssertEqual(original.sceneIndex, Int(scene))
            XCTAssertEqual(original.scene.light, CGPoint(x: scene == 1 ? 29.5 : 78.5, y: 25.5))
            XCTAssertEqual(original.scene.layers.map(\.opacity), [0.12, 0.24])
            XCTAssertTrue(original.scene.layers.allSatisfy { !$0.path.isEmpty })
            for sky in UInt8(0)..<5 {
                let art = LandscapeArtwork(bookID: id(5, scene, sky))
                XCTAssertEqual(art.sceneIndex, original.sceneIndex)
                XCTAssertTrue(art.scene.layers.first?.path === original.scene.layers.first?.path)
                XCTAssertEqual(art.light?.path === sun, sky == 0 || sky == 3)
                XCTAssertEqual(art.light?.path === moon, sky == 1 || sky == 4)
                XCTAssertEqual(art.hasBirds, sky >= 2)
            }
        }
    }

    @MainActor
    func testReusedCoverKeepsSpineAndRemovesPreviousSky() throws {
        let cover = BookCoverView(frame: CGRect(x: 0, y: 0, width: 108, height: 144))
        let samples: [(UInt8, UInt8)] = [(0, 4), (1, 2), (2, 0), (0, 1), (1, 3)]
        for (scene, sky) in samples {
            let book = id(0, scene, sky)
            cover.configure(bookID: book, title: "山中小记", fontSize: 40, mode: .landscape)
            cover.layoutIfNeeded()
            let ornament = try XCTUnwrap(cover.subviews.compactMap { $0 as? LandscapeOrnamentView }.first)
            let layers = try XCTUnwrap(ornament.layer.sublayers).compactMap { $0 as? CAShapeLayer }
            let art = LandscapeArtwork(bookID: book)
            XCTAssertEqual(ornament.artwork, art)
            XCTAssertEqual(layers.count, art.scene.layers.count + 2 + (art.hasBirds ? 1 : 0) + (art.light == nil ? 0 : 1))
            XCTAssertEqual(layers.dropLast().last?.frame, CGRect(x: 5, y: 0, width: 1, height: 144))
            XCTAssertEqual(layers.last?.path?.boundingBoxOfPath, CGRect(x: 0, y: -72, width: 6, height: 144))
            XCTAssertEqual(layers.last?.frame, CGRect(x: 0, y: 0, width: 6, height: 144))
        }
        let initial = try XCTUnwrap(cover.subviews.compactMap { $0 as? UILabel }.first)
        XCTAssertEqual(initial.font, UIFont.systemFont(ofSize: 40, weight: .medium))
    }

    @MainActor
    func testOriginalPaletteAndThumbnailSizes() throws {
        let cover = BookCoverView(frame: .zero)
        for i in UInt8(0)..<6 {
            let book = id(i, i, 3)
            cover.configure(bookID: book, title: "秋水集", fontSize: 28, mode: .pastel)
            let color = try XCTUnwrap(cover.backgroundColor)
            cover.configure(bookID: book, title: "秋水集", fontSize: 28, mode: .landscape)
            for style in [UIUserInterfaceStyle.light, .dark] {
                let traits = UITraitCollection(userInterfaceStyle: style)
                XCTAssertEqual(color.resolvedColor(with: traits), cover.backgroundColor?.resolvedColor(with: traits))
            }
            let ornament = try XCTUnwrap(cover.subviews.compactMap { $0 as? LandscapeOrnamentView }.first)
            for size in [CGSize(width: 60, height: 84), CGSize(width: 33, height: 44), CGSize(width: 108, height: 144)] {
                cover.frame.size = size
                cover.layoutIfNeeded()
                XCTAssertEqual(ornament.frame.width, size.width, accuracy: 0.01)
                XCTAssertEqual(ornament.frame.height, size.height, accuracy: 0.01)
            }
        }
    }
}
