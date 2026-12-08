import Foundation
import simd

/// 投影画面に映す位置合わせの目印（0〜1 の画面座標）。Web 側 lidar.js と同じ値にすること。
let calibMarkers: [SIMD2<Float>] = [
    SIMD2(0.1, 0.1), SIMD2(0.9, 0.1), SIMD2(0.9, 0.9), SIMD2(0.1, 0.9),
]

/// 2D 射影変換（3x3、h33 = 1）。床の上の座標(m) → 画面座標(0〜1)。
struct Homography: Codable {
    var h: [Float]  // 9 要素、行優先

    func apply(_ p: SIMD2<Float>) -> SIMD2<Float> {
        let w = h[6] * p.x + h[7] * p.y + h[8]
        return SIMD2((h[0] * p.x + h[1] * p.y + h[2]) / w,
                     (h[3] * p.x + h[4] * p.y + h[5]) / w)
    }

    /// 4 組の対応点から求める。解けないときは nil。
    static func solve(from src: [SIMD2<Float>], to dst: [SIMD2<Float>]) -> Homography? {
        guard src.count == 4, dst.count == 4 else { return nil }
        var a = [[Double]](repeating: [Double](repeating: 0, count: 9), count: 8)
        for i in 0..<4 {
            let x = Double(src[i].x), y = Double(src[i].y)
            let u = Double(dst[i].x), v = Double(dst[i].y)
            a[2 * i] = [x, y, 1, 0, 0, 0, -u * x, -u * y, u]
            a[2 * i + 1] = [0, 0, 0, x, y, 1, -v * x, -v * y, v]
        }
        // ガウスの消去法（部分ピボット）
        for col in 0..<8 {
            var piv = col
            for r in col..<8 where abs(a[r][col]) > abs(a[piv][col]) { piv = r }
            if abs(a[piv][col]) < 1e-12 { return nil }
            a.swapAt(col, piv)
            for r in 0..<8 where r != col {
                let f = a[r][col] / a[col][col]
                if f == 0 { continue }
                for c in col..<9 { a[r][c] -= f * a[col][c] }
            }
        }
        var h = [Float](repeating: 0, count: 9)
        for i in 0..<8 { h[i] = Float(a[i][8] / a[i][i]) }
        h[8] = 1
        return Homography(h: h)
    }
}

/// 床の平面と、床の上の 2D 座標系。すべて「カメラ座標」（iPhone に固定）で持つので、
/// iPhone を動かさなければアプリを立ち上げ直しても使える。
struct FloorPlane: Codable {
    var origin: SIMD3<Float>
    var normal: SIMD3<Float>   // 上向き（カメラのある側）
    var e1: SIMD3<Float>
    var e2: SIMD3<Float>

    func height(_ p: SIMD3<Float>) -> Float { simd_dot(normal, p - origin) }
    func planar(_ p: SIMD3<Float>) -> SIMD2<Float> {
        let d = p - origin
        return SIMD2(simd_dot(e1, d), simd_dot(e2, d))
    }

    /// 床の上の 4 点（目印 1〜4 の順）から作る。
    static func fit(_ pts: [SIMD3<Float>]) -> FloorPlane? {
        guard pts.count == 4 else { return nil }
        let c = (pts[0] + pts[1] + pts[2] + pts[3]) / 4
        var n = simd_cross(pts[2] - pts[0], pts[3] - pts[1])
        guard simd_length(n) > 1e-6 else { return nil }
        n = simd_normalize(n)
        // カメラ（原点）が床より上になる向きにそろえる
        if simd_dot(n, -c) < 0 { n = -n }
        let d = pts[1] - pts[0]
        var e1 = d - n * simd_dot(n, d)
        guard simd_length(e1) > 1e-6 else { return nil }
        e1 = simd_normalize(e1)
        let e2 = simd_cross(n, e1)
        return FloorPlane(origin: c, normal: n, e1: e1, e2: e2)
    }
}

/// 位置合わせの結果（保存する）
struct Calibration: Codable {
    var floor: FloorPlane
    var homography: Homography
    var points3D: [SIMD3<Float>]
    /// タップした位置（カメラ画像の 0〜1 座標）。プレビューに線を引くのに使う
    var imagePoints: [SIMD2<Float>]
    /// 4 点が平面からどれだけずれているか（m）。大きいと位置合わせがあやしい
    var maxResidual: Float

    static func make(points: [SIMD3<Float>], imagePoints: [SIMD2<Float>]) -> Calibration? {
        guard let plane = FloorPlane.fit(points) else { return nil }
        let src = points.map { plane.planar($0) }
        guard let hm = Homography.solve(from: src, to: calibMarkers) else { return nil }
        let res = points.map { abs(plane.height($0)) }.max() ?? 0
        return Calibration(floor: plane, homography: hm, points3D: points,
                           imagePoints: imagePoints, maxResidual: res)
    }
}
