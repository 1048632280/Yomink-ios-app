import UIKit
import XCTest
@testable import Yomink

final class LandscapeArtworkTests: XCTestCase {
    private func id(_ color: UInt8, _ scene: UInt8, _ sky: UInt8) -> UUID {
        UUID(uuid: (color, scene, sky, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
    }

    func testAllScenesAndSkyCombinations() {
        XCTAssertEqual(LandscapeArtwork.scenes.count, 18)
        XCTAssertEqual(LandscapeArtwork.Sky.allCases.count, 5)
        let sun = LandscapeArtwork.sun.path
        let moon = LandscapeArtwork.moon.path
        XCTAssertFalse(sun === moon)
        for scene in LandscapeArtwork.scenes.indices {
            let original = LandscapeArtwork(bookID: id(0, UInt8(scene), 0))
            XCTAssertEqual(original.sceneIndex, scene)
            XCTAssertEqual(original.scene.layers.map(\.opacity), [0.12, 0.24])
            XCTAssertTrue(original.scene.layers.allSatisfy { !$0.path.isEmpty })
            for sky in UInt8(0)..<5 {
                let art = LandscapeArtwork(bookID: id(5, UInt8(scene), sky))
                XCTAssertEqual(art.sceneIndex, original.sceneIndex)
                for (layer, shared) in zip(art.scene.layers, original.scene.layers) {
                    XCTAssertTrue(layer.path === shared.path)
                }
                XCTAssertEqual(art.light?.path === sun, sky == 0 || sky == 3)
                XCTAssertEqual(art.light?.path === moon, sky == 1 || sky == 4)
                XCTAssertEqual(art.hasBirds, sky >= 2)
            }
        }
    }

    func testSkyClearsInitialAndBothLandscapeLayers() {
        // 日月不会同时出现，分别检查它们与飞鸟、底景之间的留白。
        let skyArea = CGRect(x: 10, y: 14, width: 92, height: 20)
        for (index, scene) in LandscapeArtwork.scenes.enumerated() {
            let birds = LandscapeArtwork.birds.bounds.offsetBy(dx: scene.flock.x, dy: scene.flock.y)
            let sun = LandscapeArtwork.sun.bounds.offsetBy(dx: scene.light.x, dy: scene.light.y)
            let moon = LandscapeArtwork.moon.bounds.offsetBy(dx: scene.light.x, dy: scene.light.y)
            let light = sun.union(moon)
            XCTAssertFalse(light.insetBy(dx: -4, dy: -4).intersects(birds), "场景 \(index)")
            for rect in [light, birds] {
                XCTAssertTrue(skyArea.contains(rect), "场景 \(index)")
                // 山峰与塔尖高度不同，按实际轮廓检查点缀四周两单位的空隙。
                for x in stride(from: rect.minX - 2, through: rect.maxX + 2, by: 1) {
                    for y in stride(from: rect.minY - 2, through: rect.maxY + 2, by: 1) {
                        let point = CGPoint(x: x, y: y)
                        if scene.layers.contains(where: { $0.path.contains(point, using: .evenOdd) }) {
                            return XCTFail("场景 \(index) 的底景占用了点缀留白 \(point)")
                        }
                    }
                }
            }
        }
    }

    func testWindmillSharesOneAxisAndHasAnOpenDoor() throws {
        let scene = LandscapeArtwork(bookID: id(0, 17, 4)).scene
        let path = try XCTUnwrap(scene.layers.last?.path)
        XCTAssertTrue(path.contains(CGPoint(x: 31, y: 33), using: .evenOdd))
        XCTAssertFalse(path.contains(CGPoint(x: 31, y: 52), using: .evenOdd))
        for side in [CGFloat(-1), 1] {
            let bladeX = 31 + side * 11
            XCTAssertTrue(path.contains(CGPoint(x: bladeX, y: 22), using: .evenOdd))
            XCTAssertTrue(path.contains(CGPoint(x: bladeX, y: 44), using: .evenOdd))
            XCTAssertTrue(path.contains(CGPoint(x: 31 + side * 5, y: 52), using: .evenOdd))
        }
    }

    @MainActor
    func testReusedCoverKeepsSpineAndRemovesPreviousSky() throws {
        let cover = BookCoverView(frame: CGRect(x: 0, y: 0, width: 108, height: 144))
        let samples: [(UInt8, UInt8)] = [(17, 4), (1, 2), (8, 0), (13, 1), (0, 3)]
        var previousLayers: [CAShapeLayer] = []
        for (scene, sky) in samples {
            let book = id(0, scene, sky)
            cover.configure(bookID: book, title: "山中小记", fontSize: 40, mode: .landscape)
            cover.layoutIfNeeded()
            let ornament = try XCTUnwrap(cover.subviews.compactMap { $0 as? LandscapeOrnamentView }.first)
            let layers = try XCTUnwrap(ornament.layer.sublayers).compactMap { $0 as? CAShapeLayer }
            let art = LandscapeArtwork(bookID: book)
            XCTAssertEqual(ornament.artwork, art)
            XCTAssertEqual(layers.count, art.scene.layers.count + 2 + (art.hasBirds ? 1 : 0) + (art.light == nil ? 0 : 1))
            XCTAssertTrue(layers.allSatisfy { $0.fillRule == .evenOdd })
            for (old, current) in zip(previousLayers, layers) {
                XCTAssertTrue(old === current)
            }
            previousLayers = layers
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
            let initial = try XCTUnwrap(cover.subviews.compactMap { $0 as? UILabel }.first)
            for size in [CGSize(width: 60, height: 84), CGSize(width: 33, height: 44),
                         CGSize(width: 27, height: 36), CGSize(width: 108, height: 144)] {
                cover.frame.size = size
                cover.layoutIfNeeded()
                XCTAssertEqual(ornament.frame.width, size.width, accuracy: 0.01)
                XCTAssertEqual(ornament.frame.height, size.height, accuracy: 0.01)
                XCTAssertLessThan(initial.bounds.width, size.width)
                XCTAssertEqual(initial.center.x, size.width * 0.5, accuracy: 0.01)
                XCTAssertEqual(initial.center.y, size.height * 0.36, accuracy: 0.01)
                XCTAssertEqual(initial.font.pointSize, min(28, size.width * 0.54), accuracy: 0.01)
            }
        }
    }
}
