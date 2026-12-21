import CoreGraphics
import Foundation

/// 配色、场景与天景使用书籍标识中不同的字节，日月不会同框。
struct LandscapeArtwork: Equatable {
    enum Sky: Int, CaseIterable {
        case sun, moon, birds, sunAndBirds, moonAndBirds
    }

    let sceneIndex: Int
    let sky: Sky

    init(bookID: UUID) {
        let bytes = bookID.uuid
        sceneIndex = Int(bytes.1) % Self.scenes.count
        sky = Sky.allCases[Int(bytes.2) % Sky.allCases.count]
    }

    /// 一组同色笔画共用一条路径。坐标以 108 × 144 封面下半部的左上角为原点。
    struct Ink {
        let path: CGPath
        let bounds: CGRect
        let opacity: Float
        let lineWidth: CGFloat

        init(_ opacity: Float, stroke: CGFloat = 0, _ draw: (CGMutablePath) -> Void) {
            let path = CGMutablePath()
            draw(path)
            // 图层会复制可变路径，在定义图案时就冻结为共享的不可变路径。
            guard let immutable = path.copy() else { preconditionFailure("无法生成封面路径") }
            self.path = immutable
            bounds = path.boundingBoxOfPath.insetBy(dx: -stroke / 2, dy: -stroke / 2)
            self.opacity = opacity
            self.lineWidth = stroke
        }
    }

    struct Scene {
        let layers: [Ink]
        let light: CGPoint
        let flock: CGPoint

        init(_ layers: [Ink], _ x: CGFloat, _ y: CGFloat, _ bx: CGFloat, _ by: CGFloat) {
            self.layers = layers
            light = CGPoint(x: x, y: y)
            flock = CGPoint(x: bx, y: by)
        }
    }

    var scene: Scene { Self.scenes[sceneIndex] }

    var light: Ink? {
        switch sky {
        case .sun, .sunAndBirds: return Self.sun
        case .moon, .moonAndBirds: return Self.moon
        case .birds: return nil
        }
    }

    var hasBirds: Bool { sky == .birds || sky == .sunAndBirds || sky == .moonAndBirds }

    static let spine = Ink(0.08) { $0.rect(0, -72, 6, 144) }
    static let sun = Ink(0.33) { $0.circle(0, 0, 6.5) }
    static let moon = Ink(0.43) { path in
        path.start(2, -7)
        path.cubic(-10, -7, -9, 10, 3.5, 6)
        path.quad(6, 5, 7, 2)
        path.cubic(-1, 6, -5, -3, 2, -7)
    }
    static let birds = Ink(0.46) { path in
        path.start(0, 1)
        path.quad(4, -1, 7, 1)
        path.quad(9, -2, 13, -3)
        path.quad(9, -1, 7, 3)
        path.quad(4, 1, 0, 1)
        path.start(11, 6)
        path.quad(14, 4, 17, 5)
        path.quad(18, 2, 22, 2)
        path.quad(19, 3, 17, 7)
        path.quad(14, 5, 11, 6)
    }

    // 基础轮廓、装饰和天景分开复用，颜色、书名和书籍数量不影响路径数量。
    static let scenes: [Scene] = [
        Scene(water + [boat(34, 55, 1.1)], 77, 12, 34, 13),  // 汀舟
        Scene(mountains, 22, 15, 62, 11),  // 叠峦
        Scene(village, 76, 14, 35, 11),  // 烟村
        Scene(bamboo, 83, 16, 47, 10),  // 风竹
        Scene([waves], 46, 12, 71, 13),  // 青海波
        Scene(plum, 86, 16, 30, 8),  // 疏梅
        Scene(bridge + [rail, pines([(8, 42, 0.7), (99, 42, 0.78)])], 73, 11, 29, 10),  // 石桥
        Scene(
            ridge + [pines([(58, 54, 0.66), (67, 50, 0.93), (79, 50, 0.72), (93, 48, 1.19), (36, 60, 0.52)])], 26, 14, 49, 10
        ),  // 松岭
        Scene(ridge + [tower(73, 49, 1.36), pines([(93, 48, 0.72), (101, 44, 0.52)])], 28, 14, 47, 11),  // 远塔
        Scene(water + [sail(66, 47, 0.58, 0.36), sail(22, 54, 1.26)], 76, 12, 40, 9),  // 双帆
        Scene(lotus, 63, 16, 16, 9),  // 晚荷
        Scene(lake + [reeds], 61, 18, 22, 14),  // 芦岸
        Scene(lake + [pavilion(77, 52, 1.06), pines([(99, 50, 0.84)])], 29, 15, 48, 11),  // 水榭
        Scene([fans], 29, 12, 54, 12),  // 叠扇
        Scene([lattice], 78, 12, 31, 10),  // 窗棂
        Scene(lake + [reeds, boat(30, 54, 0.76)], 79, 12, 30, 11),  // 渔汀
        Scene(lake + [sail(16, 55, 1.2)], 69, 16, 36, 10),  // 孤帆
        Scene(bridge + [bridgeLanding, pavilion(81, 30.5, 0.9)], 29, 12, 44, 10),  // 桥畔
        Scene(ridge + [pavilion(73.5, 49, 1), pines([(91, 48, 0.7), (101, 44, 0.86)])], 30, 14, 49, 8),  // 山亭
        Scene(
            mountains + [pines([(5, 63, 0.79), (20, 60, 1.21), (35, 59, 0.7), (77, 49, 0.62), (96, 45, 1.1)])],
            75, 13, 32, 12
        ),  // 林海
        Scene(lake + [tower(77.5, 52, 1.29), boat(23, 50, 0.63)], 30, 14, 49, 9),  // 江塔
        Scene(ripples, 78.5, 25.5, 29, 16),  // 平波
        Scene(folds, 29.5, 25.5, 52, 11),  // 山折
        Scene(eaves, 78.5, 25.5, 33, 11),  // 屋檐
        Scene(ripples + [boat(26, 48, 1.08)], 77, 22, 27, 15),  // 轻舟
        Scene(folds + [pines([(67, 54, 0.86), (89, 43, 1.02), (101, 49, 0.67)])], 29, 17, 46, 10),  // 疏松
        Scene(eaves + [alley, road], 81, 17, 28, 12),  // 小巷
        Scene(ripples + [sail(62, 49, 1.2)], 30, 23, 45, 12),  // 归帆
        Scene([distantFold, hilltop, pavilion(35, 37, 0.94)], 83, 11, 46, 10),  // 云亭
        Scene(eaves + [rain, road], 26, 16, 59, 9),  // 檐雨
    ]
}

// MARK: - 基础轮廓
private extension LandscapeArtwork {
    static let ripples = [CGFloat(39), 57].map { y in
        Ink(y == 39 ? 0.12 : 0.24) { path in
            path.start(0, y)
            path.cubic(36, y - 17, 61, y + 22, 108, y - 7)
            path.to(108, 72)
            path.to(0, 72)
        }
    }
    static let distantFold = Ink(0.12) {
        $0.points((0, 48), (24, 30), (41, 42), (72, 20), (108, 42), (108, 72), (0, 72))
    }
    static let folds = [
        distantFold,
        Ink(0.24) {
            $0.points((0, 54), (35, 35), (67, 54), (91, 42), (108, 52), (108, 72), (0, 72))
        },
    ]
    static let hilltop = Ink(0.24) {
        $0.points((0, 54), (24, 37), (46, 37), (67, 54), (91, 42), (108, 52), (108, 72), (0, 72))
    }
    static let eaves = [
        Ink(0.12) {
            $0.points(
                (0, 42), (16, 32), (33, 42), (33, 49), (45, 49), (45, 38), (61, 27), (78, 38), (78, 49), (108, 49),
                (108, 72), (0, 72))
        },
        Ink(0.24) {
            $0.points(
                (0, 55), (27, 55), (27, 50), (48, 39), (68, 50), (68, 55), (76, 55), (76, 44), (91, 34), (108, 44),
                (108, 72), (0, 72))
        },
    ]
    static let alley = Ink(0.42) {
        $0.points((24, 48), (48, 36), (71, 48), (68, 50), (48, 39), (27, 50))
        $0.points((73, 43), (91, 31), (108, 41), (108, 44), (91, 34), (76, 44))
        $0.rect(33, 53, 5, 5)
        $0.rect(54, 52, 6, 10)
        $0.rect(82, 47, 4, 6)
        $0.rect(95, 47, 5, 6)
    }
    static let road = Ink(0.21) { $0.points((0, 64), (27, 62), (68, 62), (108, 64), (108, 72), (0, 72)) }
    static let rain = Ink(0.41, stroke: 1.1) {
        $0.points((0, 41), (16, 30), (34, 41))
        $0.points((43, 37), (61, 25), (80, 37))
        $0.points((74, 43), (91, 32), (108, 42))
        for (x, y) in [(12, 17), (41, 16), (49, 22), (94, 14), (102, 22), (41, 39), (83, 22)] {
            $0.points((CGFloat(x), CGFloat(y)), (CGFloat(x - 4), CGFloat(y + 8)))
        }
    }
}

// MARK: - 山水、村落与石桥
private extension LandscapeArtwork {
    static let water = [
        Ink(0.11) {
            $0.points(
                (0, 29), (8, 32), (19, 24), (28, 29), (33, 28), (50, 38), (65, 30), (71, 32), (96, 19), (108, 22), (108, 72),
                (0, 72))
        },
        Ink(0.18) {
            $0.points((0, 22), (15, 34), (20, 33), (39, 42), (55, 45), (0, 45))
            $0.points((108, 27), (97, 31), (93, 30), (86, 37), (65, 44), (56, 45), (108, 45))
        },
        Ink(0.25) {
            $0.points((0, 33), (19, 42), (35, 45), (0, 45))
            $0.points((108, 34), (85, 42), (70, 45), (108, 45))
        },
        Ink(0.28, stroke: 0.8) {
            $0.points((0, 51), (14, 51))
            $0.points((72, 53), (94, 53))
            $0.points((4, 59), (20, 59))
            $0.points((75, 60), (89, 60))
            $0.points((15, 65), (36, 65))
            $0.points((67, 66), (88, 66))
            $0.points((41, 68), (49, 68))
        },
    ]
    static let mountains = [
        Ink(0.11) {
            $0.points(
                (0, 35), (13, 29), (19, 31), (35, 20), (41, 24), (45, 23), (56, 32), (74, 37), (95, 23), (99, 24), (108, 18),
                (108, 43), (0, 43))
        },
        Ink(0.14) {
            $0.points(
                (0, 42), (11, 38), (22, 31), (26, 32), (34, 27), (52, 38), (68, 32), (75, 34), (92, 29), (108, 39), (108, 46)
            )
            $0.quad(82, 40, 63, 45)
            $0.quad(44, 50, 0, 48)
        },
        Ink(0.2) {
            $0.points(
                (0, 41), (24, 46), (37, 51), (51, 47), (66, 42), (78, 40), (82, 36), (91, 33), (108, 42), (108, 72), (0, 72))
        },
        Ink(0.27) {
            $0.points(
                (0, 64), (17, 59), (27, 60), (39, 57), (45, 58), (63, 51), (72, 48), (85, 48), (101, 42), (108, 43),
                (108, 72), (0, 72))
        },
        Ink(0.16) {
            $0.points((0, 53), (14, 46), (24, 50), (32, 50), (47, 59), (64, 61), (40, 68), (0, 68))
            $0.points((0, 71), (21, 65), (39, 66), (48, 63), (66, 61), (92, 53), (108, 56), (108, 72), (0, 72))
        },
    ]
    static let ridge = [
        Ink(0.11) {
            $0.points(
                (0, 37), (17, 23), (27, 29), (34, 28), (47, 37), (59, 31), (64, 32), (76, 24), (88, 33), (99, 28), (108, 34),
                (108, 52), (0, 52))
        },
        Ink(0.15) {
            $0.points(
                (0, 31), (11, 36), (18, 35), (32, 44), (52, 46), (64, 42), (78, 40), (108, 30), (108, 46), (86, 48),
                (60, 50), (31, 47), (0, 48))
        },
        Ink(0.21) {
            $0.start(0, 40)
            $0.quad(17, 43, 28, 50)
            $0.quad(39, 57, 55, 56)
            $0.to(32, 60)
            $0.to(0, 65)
        },
        Ink(0.39) {
            $0.points((0, 65), (32, 60), (55, 56), (62, 49), (85, 49), (93, 47), (108, 40), (108, 72), (0, 72))
        },
        Ink(0.24) {
            $0.start(0, 71)
            $0.quad(12, 66, 28, 68)
            $0.quad(44, 70, 58, 63)
            $0.quad(78, 59, 108, 60)
            $0.to(108, 72)
            $0.to(0, 72)
        },
    ]
    static let lake = [
        Ink(0.1) {
            $0.start(0, 31)
            $0.quad(7, 32, 15, 27)
            $0.quad(23, 22, 34, 27)
            $0.quad(64, 42, 84, 28)
            $0.quad(98, 20, 108, 20)
            $0.to(108, 38)
            $0.to(0, 38)
            $0.rect(0, 41, 108, 31)
        },
        Ink(0.15) {
            $0.start(0, 35)
            $0.quad(12, 31, 22, 34)
            $0.quad(37, 41, 55, 37)
            $0.quad(78, 39, 85, 33)
            $0.quad(97, 28, 108, 28)
            $0.to(108, 41)
            $0.to(0, 41)
        },
        Ink(0.3) {
            $0.points((0, 35), (9, 38), (21, 40), (31, 42), (0, 42))
            $0.points((108, 36), (96, 37), (87, 40), (65, 43), (108, 43))
            $0.points((0, 60), (14, 61), (24, 64), (59, 72), (0, 72))
            $0.points((108, 48), (95, 50), (90, 52), (65, 52), (49, 56), (108, 56))
        },
        Ink(0.33, stroke: 0.85) {
            $0.points((3, 47), (14, 47))
            $0.points((46, 44), (57, 44))
            $0.points((54, 60), (82, 60))
            $0.points((66, 63), (84, 63))
            $0.points((32, 62), (40, 62))
            $0.points((51, 66), (65, 66))
            $0.points((87, 68), (104, 68))
        },
    ]

    static let village: [Ink] = {
        let houses: [(CGFloat, CGFloat, CGFloat)] = [
            (4, 60, 0.83), (26, 60, 1), (54, 54, 1.17), (82, 60, 1), (104, 60, 0.83),
        ]
        return [
            Ink(0.12) {
                $0.points(
                    (0, 27), (15, 20), (30, 28), (43, 23), (53, 29), (60, 26), (78, 32), (99, 22), (108, 24), (108, 37),
                    (0, 37))
                $0.rect(0, 63, 108, 9)
            },
            Ink(0.25) { path in
                path.points((0, 37), (12, 30), (19, 34), (27, 29), (40, 37), (40, 41), (0, 41))
                path.points((68, 37), (77, 30), (89, 37), (100, 31), (108, 36), (108, 41), (68, 41))
                for (x, y, s) in houses {
                    path.rect(x - 12 * s, y - 12 * s, 11 * s, 12 * s)
                    path.rect(x + 4 * s, y - 9 * s, 5 * s, 9 * s)
                }
            },
            Ink(0.59) { path in
                for (x, y, s) in houses {
                    path.start(x - 14.5 * s, y - 15 * s)
                    path.quad(x - 9 * s, y - 14 * s, x - 3 * s, y - 22 * s)
                    path.to(x + 3 * s, y - 22 * s)
                    path.quad(x + 9 * s, y - 14 * s, x + 14.5 * s, y - 15 * s)
                    path.to(x + 12 * s, y - 12 * s)
                    path.to(x - 12 * s, y - 12 * s)
                    path.rect(x - 9 * s, y - 9 * s, 3 * s, 4 * s)
                    path.rect(x - 5 * s, y - 9 * s, 3 * s, 4 * s)
                    path.rect(x - 12 * s, y - 12 * s, s, 12 * s)
                    path.rect(x + 11 * s, y - 12 * s, s, 12 * s)
                }
            },
            Ink(0.35) {
                $0.points((0, 60), (40, 60), (40, 54), (68, 54), (68, 60), (108, 60), (108, 63), (0, 63))
                $0.rect(0, 65, 31, 0.8)
                $0.rect(40, 66, 31, 0.8)
                $0.rect(79, 65, 29, 0.8)
                $0.rect(6, 69, 8, 0.8)
                $0.rect(24, 68, 11, 0.8)
                $0.rect(55, 70, 17, 0.8)
            },
        ]
    }()

    static let bridge = [
        Ink(0.12) {
            $0.points(
                (0, 33), (17, 34), (27, 28), (33, 30), (52, 22), (64, 30), (73, 27), (85, 36), (108, 26), (108, 40),
                (80, 49), (65, 48), (39, 49), (0, 43))
            $0.rect(0, 55, 108, 17)
        },
        Ink(0.13) {
            $0.points((0, 36), (12, 28), (24, 35), (37, 37), (48, 43), (75, 39), (102, 31), (108, 32), (108, 55), (0, 55))
            $0.points((0, 56), (26, 56))
            $0.quad(54, 83, 82, 56)
            $0.to(108, 56)
            $0.to(108, 64)
            $0.to(66, 72)
            $0.to(42, 72)
            $0.to(0, 63)
        },
        Ink(0.53) {
            $0.start(0, 46)
            $0.quad(54, 12, 108, 46)
            $0.to(108, 55)
            $0.to(82, 55)
            $0.cubic(77, 28, 31, 28, 26, 55)
            $0.to(0, 55)
        },
        Ink(0.43, stroke: 1) {
            $0.start(24, 55)
            $0.cubic(30, 25, 78, 25, 84, 55)
            $0.points((0, 57), (17, 57))
            $0.points((23, 60), (32, 60))
            $0.points((78, 59), (101, 59))
            $0.points((4, 66), (25, 66))
            $0.points((34, 65), (48, 65))
            $0.points((57, 68), (80, 68))
        },
    ]

    // 栏杆跟随桥面的抛物线，在桥亭两侧断开。
    static func railing(_ path: CGMutablePath, from start: Int, to end: Int) {
        var previous: (CGFloat, CGFloat)?
        for i in start...end {
            let x = CGFloat(i) * 9
            let t = (x - 54) / 54
            let y = 29 + 17 * t * t
            if let previous { path.points(previous, (x, y - 5)) }
            previous = (x, y - 5)
            path.points((x, y - 6.4), (x, y + 0.3))
        }
    }

    static let rail = Ink(0.58, stroke: 1.12) { railing($0, from: 0, to: 12) }
    static let bridgeLanding = Ink(0.58, stroke: 1.12) {
        railing($0, from: 0, to: 7)
        railing($0, from: 11, to: 12)
        $0.points((63, 24.5), (69, 25.5), (69, 30.5), (93, 30.5), (93, 38))
        $0.points((93, 33), (99, 35.8))
    }
}

// MARK: - 小景
private extension LandscapeArtwork {
    static func boat(_ x: CGFloat, _ y: CGFloat, _ scale: CGFloat) -> Ink {
        Ink(0.58) { path in
            path.place(x, y, scale) {
                $0.start(0, -4)
                $0.quad(9, -2, 24, -4)
                $0.to(19, 0)
                $0.to(5, 0)
                $0.start(4, -3)
                $0.quad(4, -9, 8, -9)
                $0.to(12, -9)
                $0.quad(15, -9, 15, -3)
                $0.to(13, -3)
                $0.quad(13, -8, 10, -8)
                $0.quad(8, -8, 8, -3)
                $0.points((16, -3), (18, -11), (19, -11), (19, -8), (24, -4), (23, -3), (18.5, -7), (18, -3))
                $0.circle(18.3, -11.5, 1.4)
                $0.wake()
            }
        }
    }

    static func sail(_ x: CGFloat, _ y: CGFloat, _ scale: CGFloat, _ opacity: Float = 0.58) -> Ink {
        Ink(opacity) { path in
            path.place(x, y, scale) {
                $0.start(2, -4)
                $0.quad(10, -14, 11, -23)
                $0.to(11, -5)
                $0.points((14, -19), (14, -5), (22, -6))
                $0.quad(18, -9, 14, -19)
                $0.rect(12, -23, 1, 21)
                $0.points((0, -3), (12, -2), (24, -4), (20, 0), (5, 0))
                $0.wake()
            }
        }
    }

    static func pavilion(_ x: CGFloat, _ y: CGFloat, _ scale: CGFloat) -> Ink {
        Ink(0.62) { path in
            path.place(x, y, scale) {
                $0.start(-12, -14)
                $0.quad(-6, -14, 0, -22)
                $0.quad(6, -14, 12, -14)
                $0.to(9, -12)
                $0.to(-9, -12)
                $0.rect(-0.6, -23, 1.2, 3)
                for offset in [-7, -3, 3, 7] {
                    $0.rect(CGFloat(offset) - 0.6, -12, 1.2, 9)
                }
                $0.rect(-8, -6, 16, 1)
                $0.rect(-10, -3, 20, 2)
                $0.rect(-11, -1, 22, 1)
            }
        }
    }

    static func tower(_ x: CGFloat, _ y: CGFloat, _ scale: CGFloat) -> Ink {
        Ink(0.59) { path in
            path.place(x, y, scale) {
                $0.rect(-0.58, -23, 1.16, 4)
                $0.circle(0, -21.3, 0.95)
                for level in 0...3 {
                    let w = 5.5 + 1.7 * CGFloat(level)
                    let h = CGFloat(level) * 4.35 - 18
                    $0.start(-w, h)
                    $0.quad(-w / 3, h - 1, 0, h - w * 0.41)
                    $0.quad(w / 3, h - 1, w, h)
                    $0.to(w * 0.64, h + 0.7)
                    $0.to(-w * 0.64, h + 0.7)
                    $0.rect(-w * 0.4, h, w * 0.8, 4)
                }
                $0.rect(-7, -2, 14, 2)
                $0.rect(-9, -1, 18, 1)
            }
        }
    }

    static func pines(_ trees: [(CGFloat, CGFloat, CGFloat)]) -> Ink {
        Ink(0.53) { path in
            for (x, y, scale) in trees {
                path.place(x, y, scale) {
                    $0.points((1, 0), (-1, 0), (-1, -6), (-9, -4))
                    $0.quad(-5, -7, -3, -11)
                    $0.to(-8, -9)
                    $0.quad(-3, -13, -2, -16)
                    $0.to(-6, -15)
                    $0.quad(-2, -18, 0, -24)
                    $0.quad(2, -18, 6, -15)
                    $0.to(2, -16)
                    $0.quad(3, -13, 8, -9)
                    $0.to(3, -11)
                    $0.quad(5, -7, 9, -4)
                    $0.to(1, -6)
                }
            }
        }
    }

    static let reeds = Ink(0.55) { path in
        for (x, y, s) in [(10, 63, 0.92), (25, 66, 0.72), (100, 55, 0.6)] {
            path.place(CGFloat(x), CGFloat(y), CGFloat(s)) { tuft in
                for (dx, dy) in [(-11, -18), (-10, -8), (-5, -23), (3, -20), (11, -21), (11, -12)] {
                    let u = CGFloat(dx), v = CGFloat(dy)
                    tuft.start(0, 0)
                    if u < 0 {
                        tuft.quad(u / 3, v * 0.82, u, v)
                        tuft.quad(u / 2, v * 0.57, 0, 0)
                    } else {
                        tuft.quad(u / 2, v * 0.57, u, v)
                        tuft.quad(u / 3, v * 0.82, 0, 0)
                    }
                }
            }
        }
    }
}

// MARK: - 草木
private extension LandscapeArtwork {
    static let bamboo = [
        Ink(0.14) {
            $0.start(0, 64)
            $0.quad(21, 59, 45, 66)
            $0.quad(69, 73, 108, 56)
            $0.to(108, 72)
            $0.to(0, 72)
        },
        Ink(0.52, stroke: 1.24) {
            $0.points((11, 56), (17, 57))
            $0.points((15, 38), (20, 39))
            $0.points((14, 56), (26, 45), (39, 37), (53, 35))
            $0.points((20, 65), (35, 56), (53, 54))
            $0.points((18, 39), (11, 31))
            $0.points((108, 65), (94, 55), (85, 52))
        },
        Ink(0.57) {
            $0.start(8, 72)
            $0.quad(17, 42, 19, 16)
            $0.quad(20, 43, 12, 72)
            $0.start(17, 72)
            $0.quad(23, 49, 47, 24)
            $0.quad(26, 51, 20, 72)
            $0.leaves(11, 31, 0.74, -25)
            $0.leaves(26, 45, 1, -19)
            $0.leaves(39, 37, 0.93, 14)
            $0.leaves(53, 35, 0.84, 26)
            $0.leaves(35, 56, 0.88, 33)
            $0.leaves(53, 54, 0.98, 36)
        },
        Ink(0.31) {
            $0.leaves(94, 55, 1, -128)
            $0.leaves(85, 52, 0.74, -161)
        },
    ]
    static let plum = [
        Ink(0.14) {
            $0.start(0, 72)
            $0.quad(18, 56, 43, 66)
            $0.quad(68, 76, 108, 60)
            $0.to(108, 72)
        },
        Ink(0.59) {
            $0.points(
                (0, 62), (15, 54), (20, 50), (32, 48), (49, 42), (58, 35), (67, 33), (75, 28), (68, 35), (59, 37), (51, 45),
                (33, 52), (21, 54), (16, 59), (0, 70))
            $0.circle(26, 24, 1.54)
            $0.circle(55, 31, 1.2)
            $0.circle(75, 28, 1.52)
            $0.circle(99, 40, 1.7)
            $0.circle(98, 55, 1.48)
        },
        Ink(0.63, stroke: 1.26) {
            $0.points((20, 52), (22, 41), (29, 35), (26, 24))
            $0.points((34, 50), (47, 53), (65, 48), (80, 47), (99, 40))
            $0.points((65, 48), (76, 54), (98, 55))
            $0.points((48, 44), (50, 34), (55, 31))
        },
        Ink(0.62, stroke: 0.89) {
            $0.bloom(22, 41, 19, 39, 0.82, -33)
            $0.bloom(29, 35, 33, 31, 0.82, 20)
            $0.bloom(20, 52, 15, 50, 0.63, -61)
            $0.bloom(50, 34, 50, 29, 0.79, 13)
            $0.bloom(58, 35, 62, 30, 0.65, 16)
            $0.bloom(47, 53, 51, 50, 0.75, 15)
            $0.bloom(65, 48, 70, 46, 0.62, 34)
            $0.bloom(80, 47, 83, 42, 0.82, 24)
            $0.bloom(76, 54, 80, 55, 0.64, 174)
        },
    ]
    static let lotus = [
        Ink(0.39) {
            $0.start(0, 53)
            $0.quad(11, 47, 27, 51)
            $0.to(22, 54)
            $0.to(30, 52)
            $0.quad(34, 52, 36, 56)
            $0.quad(22, 62, 0, 58)
            $0.start(49, 60)
            $0.quad(54, 55, 69, 57)
            $0.to(64, 61)
            $0.to(74, 57)
            $0.quad(93, 57, 108, 61)
            $0.quad(82, 69, 49, 60)
            $0.start(83, 49)
            $0.quad(90, 43, 108, 46)
            $0.to(108, 52)
            $0.quad(96, 54, 83, 49)
            $0.start(83, 35)
            $0.quad(76, 31, 85, 20)
            $0.quad(92, 31, 83, 35)
        },
        Ink(0.2) {
            $0.start(41, 44)
            $0.quad(35, 34, 41, 19)
            $0.quad(47, 34, 41, 44)
            $0.start(0, 72)
            $0.quad(8, 64, 35, 66)
            $0.to(31, 69)
            $0.to(40, 67)
            $0.quad(47, 67, 56, 72)
            $0.start(86, 72)
            $0.quad(99, 67, 108, 68)
            $0.to(108, 72)
        },
        Ink(0.62, stroke: 1.08) { path in
            for sign: CGFloat in [-1, 1] {
                path.start(41, 44)
                path.quad(41 + 15 * sign, 37, 41 + 15 * sign, 23)
                path.quad(41 + 5 * sign, 26, 41, 44)
                path.quad(41 + 6 * sign, 34, 41, 19)
                path.start(41 + 8 * sign, 28)
                path.quad(41 + 5 * sign, 23, 41, 19)
                path.start(41 + 14 * sign, 32)
                path.quad(41 + 18 * sign, 30, 41 + 24 * sign, 30)
                path.quad(41 + 18 * sign, 43, 41, 44)
            }
            path.start(41, 44)
            path.quad(38, 52, 39, 61)
            path.start(79, 28)
            path.quad(79, 34, 83, 35)
            path.quad(86, 31, 87, 27)
            path.start(83, 35)
            path.quad(78, 44, 80, 54)
            path.points((1, 64), (16, 64))
            path.points((31, 61), (47, 61))
            path.points((69, 54), (88, 54))
            path.points((41, 65), (64, 65))
            path.points((81, 68), (95, 68))
        },
    ]
}

// MARK: - 织纹
private extension LandscapeArtwork {
    static let waves = Ink(0.53, stroke: 1.16) { path in
        for row in 0..<4 {
            for column in 0..<5 {
                let center = CGPoint(x: column * 24 + (row.isMultiple(of: 2) ? 12 : 0), y: row * 12 + 37)
                for ring in 0..<4 {
                    let radius = 11.6 - CGFloat(ring) * 2.7
                    path.start(center.x - radius, center.y)
                    path.addArc(center: center, radius: radius, startAngle: .pi, endAngle: 2 * .pi, clockwise: false)
                }
            }
        }
    }
    static let fans = Ink(0.52, stroke: 0.88) { path in
        for row in 0..<3 {
            for column in 0...3 {
                let x = column * 36 + (row.isMultiple(of: 2) ? 0 : -18)
                path.place(CGFloat(x), CGFloat(25 + 16 * row), 1) {
                    $0.points((18, 16), (0, 5))
                    $0.quad(18, -4, 36, 5)
                    $0.to(18, 16)
                    $0.start(3, 6)
                    $0.quad(18, -1, 33, 6)
                    for i in -2...2 {
                        $0.points((18, 16), (CGFloat(18 + 6 * i), 0.5 + CGFloat(i * i) / 2))
                    }
                }
            }
        }
    }
    static let lattice = Ink(0.49, stroke: 0.96) { path in
        for row in 0..<2 {
            for column in 0..<5 {
                path.place(CGFloat(24 * column), CGFloat(25 + 24 * row), 1) {
                    $0.rect(0, 0, 24, 24)
                    $0.points((12, 0), (24, 12), (12, 24), (0, 12), (12, 0))
                    $0.points((12, 5), (19, 12), (12, 19), (5, 12), (12, 5))
                    $0.points((0, 5), (5, 0))
                    $0.points((19, 0), (24, 5))
                    $0.points((0, 19), (5, 24))
                    $0.points((19, 24), (24, 19))
                    $0.circle(12, 12, 1.2)
                }
            }
        }
    }
}

private extension CGMutablePath {
    func start(_ x: CGFloat, _ y: CGFloat) { move(to: CGPoint(x: x, y: y)) }
    func to(_ x: CGFloat, _ y: CGFloat) { addLine(to: CGPoint(x: x, y: y)) }
    func quad(_ a: CGFloat, _ b: CGFloat, _ x: CGFloat, _ y: CGFloat) {
        addQuadCurve(to: CGPoint(x: x, y: y), control: CGPoint(x: a, y: b))
    }
    func cubic(_ a: CGFloat, _ b: CGFloat, _ c: CGFloat, _ d: CGFloat, _ x: CGFloat, _ y: CGFloat) {
        addCurve(to: CGPoint(x: x, y: y), control1: CGPoint(x: a, y: b), control2: CGPoint(x: c, y: d))
    }
    func rect(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) {
        addRect(CGRect(x: x, y: y, width: width, height: height))
    }
    func circle(_ x: CGFloat, _ y: CGFloat, _ radius: CGFloat) {
        addEllipse(in: CGRect(x: x - radius, y: y - radius, width: 2 * radius, height: 2 * radius))
    }
    func points(_ first: (CGFloat, CGFloat), _ rest: (CGFloat, CGFloat)...) {
        start(first.0, first.1)
        for (x, y) in rest { to(x, y) }
    }
    func place(
        _ x: CGFloat, _ y: CGFloat, _ scale: CGFloat, _ angle: CGFloat = 0,
        _ draw: (CGMutablePath) -> Void
    ) {
        let local = CGMutablePath()
        draw(local)
        let transform = CGAffineTransform(translationX: x, y: y)
            .rotated(by: angle * .pi / 180).scaledBy(x: scale, y: scale)
        addPath(local, transform: transform)
    }
    func wake() {
        rect(-1, 1, 26, 0.8)
        rect(5, 3.4, 14, 0.8)
    }
    func leaves(_ x: CGFloat, _ y: CGFloat, _ scale: CGFloat, _ angle: CGFloat) {
        place(x, y, scale, angle) {
            $0.start(0, 0)
            $0.quad(3, -13, 16, -18)
            $0.quad(7, -11, 0, 0)
            $0.quad(11, -11, 26, -7)
            $0.quad(13, -7, 0, 0)
            $0.quad(13, -3, 23, 10)
            $0.quad(14, 2, 0, 0)
            $0.quad(9, 5, 9, 17)
            $0.quad(6, 8, 0, 0)
            $0.quad(-4, -8, -1, -14)
            $0.quad(0, -9, 0, 0)
        }
    }
    // 短枝的终点就是花托，缩放和旋转时保持相连。
    func bloom(_ x: CGFloat, _ y: CGFloat, _ baseX: CGFloat, _ baseY: CGFloat, _ scale: CGFloat, _ angle: CGFloat) {
        points((x, y), (baseX, baseY))
        place(baseX, baseY, scale, angle) {
            $0.start(0, 0)
            $0.cubic(-2, 0, -3, -1.7, -2.8, -3.4)
            $0.cubic(-7.5, -3.1, -7.4, -9, -2.8, -8.2)
            $0.cubic(-4.3, -12.4, 0.2, -13.8, 1.4, -9.7)
            $0.cubic(4.7, -13.1, 8, -8.6, 4, -6.4)
            $0.cubic(8.5, -5.1, 5.8, -0.4, 2.6, -3)
            $0.cubic(2.5, -1.2, 1.7, 0, 0, 0)
            $0.circle(0.2, -6, 0.94)
            $0.points((-1.7, -5), (2.3, -7.4))
            $0.points((-0.6, -8), (1.5, -4.2))
        }
    }
}
