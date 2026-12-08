import ARKit
import Combine
import Foundation
import simd

/// 足ひとつ
struct Foot {
    var screen: SIMD2<Float>   // 投影画面の 0〜1 座標
    var radius: Float          // 画面の幅に対する大きさ（0〜1）
    var image: SIMD2<Float>    // カメラ画像の 0〜1 座標（プレビュー用）
}

enum TrackerMode: Equatable {
    case running
    case calibrating(step: Int)    // 0〜3：つぎにタップする目印
    case recordingBackground(left: Int)
}

/// LiDAR の深度から床の上の足を見つけて、WebSocket で送る
final class FootTracker: NSObject, ObservableObject, ARSessionDelegate {
    // ---- 画面に出すもの（メインスレッド）----
    @Published var feet: [Foot] = []
    @Published var pointCount = 0
    @Published var fps: Double = 0
    @Published var mode: TrackerMode = .running { didSet { updateFlags() } }
    @Published var calibration: Calibration? { didSet { updateFlags() } }
    @Published var hasBackground = false
    @Published var message = ""
    @Published var clients = 0
    @Published var serverStatus = "準備中"
    @Published var addresses: [String] = []
    @Published var depthAvailable = true
    @Published var tapPoints: [SIMD2<Float>] = []   // 位置合わせ中にタップした点（画像座標）
    /// カメラ画像(0〜1) → 画面(0〜1) の変換。プレビューの重ね描きとタップに使う
    @Published var displayTransform: CGAffineTransform = .identity

    // ---- 調整（保存する）----
    @Published var minHeightCm: Double { didSet { saveParams() } }
    @Published var maxHeightCm: Double { didSet { saveParams() } }
    @Published var minCells: Double { didSet { saveParams() } }

    let session = ARSession()
    let server = WebSocketServer()
    var viewportSize: CGSize = .zero

    // ---- 計算用（procQueue だけでさわる）----
    private let procQueue = DispatchQueue(label: "foot.proc")
    private var pCalib: Calibration?
    private var pMask = [Bool](repeating: false, count: Grid.n * Grid.n)
    private var pMinH: Float = 0.03, pMaxH: Float = 0.25, pMinCells = 3
    private var pBgLeft = 0
    private var pBgFreq = [Int](repeating: 0, count: Grid.n * Grid.n)
    private var lastSnap: DepthSnap?
    private var lastProc: TimeInterval = 0
    private var fpsCount = 0, fpsStart: TimeInterval = 0

    enum Grid { static let n = 64; static let minPts = 2 }

    override init() {
        let d = UserDefaults.standard
        minHeightCm = d.object(forKey: "minH") as? Double ?? 3
        maxHeightCm = d.object(forKey: "maxH") as? Double ?? 25
        minCells = d.object(forKey: "minCells") as? Double ?? 3
        super.init()
        if let data = d.data(forKey: "calib"), let c = try? JSONDecoder().decode(Calibration.self, from: data) {
            calibration = c; pCalib = c
        }
        updateFlags()
        if let data = d.data(forKey: "bgMask"), data.count == Grid.n * Grid.n {
            pMask = data.map { $0 != 0 }; hasBackground = pMask.contains(true)
        }
        applyParams()
        session.delegate = self
        session.delegateQueue = procQueue
        server.helloMessage = { [weak self] in self?.helloJSON() ?? "{}" }
        server.onChange = { [weak self] n, s in self?.clients = n; self?.serverStatus = s }
    }

    // MARK: - はじめる

    func start() {
        guard ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) else {
            depthAvailable = false
            message = "この iPhone では LiDAR が使えません（Pro / Pro Max が必要です）"
            return
        }
        let cfg = ARWorldTrackingConfiguration()
        cfg.frameSemantics = [.sceneDepth, .smoothedSceneDepth]
        session.run(cfg)
        server.start()
        refreshAddresses()
        if calibration == nil { message = "はじめに「位置合わせ」をしてください" }
    }

    func refreshAddresses() { addresses = localIPAddresses() }

    // MARK: - 調整

    private func saveParams() {
        let d = UserDefaults.standard
        d.set(minHeightCm, forKey: "minH"); d.set(maxHeightCm, forKey: "maxH"); d.set(minCells, forKey: "minCells")
        applyParams()
    }

    private func applyParams() {
        let a = Float(minHeightCm) / 100, b = Float(max(maxHeightCm, minHeightCm + 1)) / 100, c = Int(minCells)
        procQueue.async { self.pMinH = a; self.pMaxH = b; self.pMinCells = c }
    }

    // MARK: - 位置合わせ

    func beginCalibration() {
        tapPoints = []
        calibPoints3D = []
        mode = .calibrating(step: 0)
        message = "パソコンの画面に 1〜4 の目印が出ます。床に映った「1」の白い円の真ん中（黒い点）をタップ"
        server.broadcast(#"{"type":"calib","on":true}"#)
    }

    func cancelCalibration() {
        mode = .running
        tapPoints = []
        message = calibration == nil ? "位置合わせをしていません" : "位置合わせをやめました（前のまま使います）"
        server.broadcast(#"{"type":"calib","on":false}"#)
    }

    private var calibPoints3D: [SIMD3<Float>] = []

    /// 画面（ビュー）のタップ位置 → カメラ画像の位置 → その場所の 3D 点
    func handleTap(at p: CGPoint) {
        guard case .calibrating(let step) = mode, viewportSize.width > 0 else { return }
        let nv = CGPoint(x: p.x / viewportSize.width, y: p.y / viewportSize.height)
        let ni = nv.applying(displayTransform.inverted())
        let img = SIMD2(Float(ni.x), Float(ni.y))
        guard img.x >= 0, img.x <= 1, img.y >= 0, img.y <= 1 else {
            message = "カメラ映像の外です。映像の中の白い円をタップしてください"
            return
        }
        procQueue.async {
            let r = self.lastSnap?.point(atImage: img) ?? .failure("まだ距離のデータが来ていません。少し待ってからタップ")
            DispatchQueue.main.async { self.acceptTap(step: step, image: img, result: r) }
        }
    }

    private func acceptTap(step: Int, image: SIMD2<Float>, result: TapDepth) {
        guard case .calibrating(let cur) = mode, cur == step else { return }
        guard case .success(let point) = result else {
            if case .failure(let why) = result { message = "「\(step + 1)」の距離が測れませんでした：\(why)" }
            return
        }
        tapPoints.append(image)
        calibPoints3D.append(point)
        if step < 3 {
            mode = .calibrating(step: step + 1)
            message = "つぎは「\(step + 2)」の白い円の真ん中をタップ"
            return
        }
        server.broadcast(#"{"type":"calib","on":false}"#)
        mode = .running
        guard let c = Calibration.make(points: calibPoints3D, imagePoints: tapPoints) else {
            tapPoints = []
            message = "うまく計算できませんでした。もう一度「位置合わせ」をしてください"
            return
        }
        calibration = c
        tapPoints = []
        if let data = try? JSONEncoder().encode(c) { UserDefaults.standard.set(data, forKey: "calib") }
        procQueue.async { self.pCalib = c }
        let res = Int((c.maxResidual * 100).rounded())
        message = res > 8
            ? "位置合わせしました。ただし点が床からずれています（\(res)cm）。やりなおすと良くなるかもしれません"
            : "位置合わせしました。だれもいない状態で「背景を記録」もしておくと安定します"
        server.broadcast(helloJSON())
    }

    func resetCalibration() {
        calibration = nil
        UserDefaults.standard.removeObject(forKey: "calib")
        procQueue.async { self.pCalib = nil }
        message = "位置合わせを消しました"
    }

    // MARK: - 背景（床のでこぼこや置いてある物を足とまちがえないように）

    func recordBackground() {
        guard calibration != nil else { message = "先に位置合わせをしてください"; return }
        let frames = 60
        mode = .recordingBackground(left: frames)
        message = "背景を記録中…床の上に人や物が入らないようにしてください"
        procQueue.async {
            self.pBgFreq = [Int](repeating: 0, count: Grid.n * Grid.n)
            self.pBgLeft = frames
        }
    }

    func clearBackground() {
        procQueue.async {
            self.pMask = [Bool](repeating: false, count: Grid.n * Grid.n)
            DispatchQueue.main.async { self.hasBackground = false }
        }
        UserDefaults.standard.removeObject(forKey: "bgMask")
        message = "背景を消しました"
    }

    private func finishBackground() {
        let n = Grid.n
        let total = 60
        var m = [Bool](repeating: false, count: n * n)
        for i in 0..<(n * n) where pBgFreq[i] * 5 > total { m[i] = true }   // 2割以上いつもある所
        // まわり 1 マスも広げておく
        var dil = m
        for y in 0..<n { for x in 0..<n where m[y * n + x] {
            for dy in -1...1 { for dx in -1...1 {
                let xx = x + dx, yy = y + dy
                if xx >= 0, yy >= 0, xx < n, yy < n { dil[yy * n + xx] = true }
            } }
        } }
        pMask = dil
        let data = Data(dil.map { $0 ? 1 : 0 })
        let count = dil.filter { $0 }.count
        DispatchQueue.main.async {
            UserDefaults.standard.set(data, forKey: "bgMask")
            self.hasBackground = count > 0
            self.mode = .running
            self.message = count > 0
                ? "背景を記録しました（\(count)マスを無視します）"
                : "背景を記録しました（無視する所はありません）"
        }
    }

    // MARK: - フレームごと（procQueue）

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        let vp = viewportSize
        if vp.width > 0 {
            let t = frame.displayTransform(for: .portrait, viewportSize: vp)
            DispatchQueue.main.async { if self.displayTransform != t { self.displayTransform = t } }
        }
        // 30 回/秒くらいに間引く
        let now = frame.timestamp
        if now - lastProc < 0.03 { return }
        lastProc = now
        guard let depth = frame.sceneDepth else { return }
        guard let snap = DepthSnap(depth: depth, camera: frame.camera) else { return }
        flagLock.lock(); let calibrating = flagCalibrating; flagLock.unlock()
        if calibrating, let sm = frame.smoothedSceneDepth, let ss = DepthSnap(depth: sm, camera: frame.camera) {
            lastSnap = ss   // 位置合わせのタップには、なめらかにした深度を使う
        } else {
            lastSnap = snap
        }

        fpsCount += 1
        if now - fpsStart >= 1 {
            let f = Double(fpsCount) / (now - fpsStart)
            fpsCount = 0; fpsStart = now
            DispatchQueue.main.async { self.fps = f }
        }

        guard let calib = pCalib else {
            DispatchQueue.main.async { if !self.feet.isEmpty { self.feet = [] }; self.pointCount = 0 }
            return
        }
        let r = detect(snap: snap, calib: calib)

        if pBgLeft > 0 {
            for i in 0..<r.cells.count where r.cells[i] >= Grid.minPts { pBgFreq[i] += 1 }
            pBgLeft -= 1
            let left = pBgLeft
            DispatchQueue.main.async { self.mode = left > 0 ? .recordingBackground(left: left) : self.mode }
            if left == 0 { finishBackground() }
            DispatchQueue.main.async { self.feet = []; self.pointCount = r.points }
            return
        }

        server.broadcast(feetJSON(r.feet))
        DispatchQueue.main.async { self.feet = r.feet; self.pointCount = r.points }
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        DispatchQueue.main.async { self.message = "LiDAR が止まりました：\(error.localizedDescription)" }
    }

    private struct DetectResult { var feet: [Foot]; var cells: [Int]; var points: Int }

    private func detect(snap: DepthSnap, calib: Calibration) -> DetectResult {
        let n = Grid.n
        var cnt = [Int](repeating: 0, count: n * n)
        var su = [Float](repeating: 0, count: n * n), sv = su, sx = su, sy = su
        let fl = calib.floor, hm = calib.homography.h
        let nrm = fl.normal, e1 = fl.e1, e2 = fl.e2
        let on = simd_dot(nrm, fl.origin), o1 = simd_dot(e1, fl.origin), o2 = simd_dot(e2, fl.origin)
        let minH = pMinH, maxH = pMaxH
        var points = 0
        let w = snap.width, h = snap.height
        for j in 0..<h {
            for i in 0..<w {
                let k = j * w + i
                if snap.conf[k] < 1 { continue }          // 低い信頼度は使わない
                let d = snap.depth[k]
                if !(d > 0.2 && d < 6) { continue }
                let p = SIMD3(snap.rayX[i] * d, snap.rayY[j] * d, -d)
                let ht = simd_dot(nrm, p) - on
                if ht < minH || ht > maxH { continue }
                let qx = simd_dot(e1, p) - o1, qy = simd_dot(e2, p) - o2
                let ww = hm[6] * qx + hm[7] * qy + hm[8]
                if ww <= 1e-6 { continue }
                let u = (hm[0] * qx + hm[1] * qy + hm[2]) / ww
                let v = (hm[3] * qx + hm[4] * qy + hm[5]) / ww
                if u < 0 || u >= 1 || v < 0 || v >= 1 { continue }
                let c = Int(v * Float(n)) * n + Int(u * Float(n))
                cnt[c] += 1; su[c] += u; sv[c] += v
                sx[c] += (Float(i) + 0.5) / Float(w); sy[c] += (Float(j) + 0.5) / Float(h)
                points += 1
            }
        }
        // つながったマスをまとめて 1 つの足にする（8 近傍）
        var occ = [Bool](repeating: false, count: n * n)
        for c in 0..<(n * n) where cnt[c] >= Grid.minPts && !pMask[c] { occ[c] = true }
        var seen = [Bool](repeating: false, count: n * n)
        var feet: [Foot] = []
        var stack: [Int] = []
        for start in 0..<(n * n) where occ[start] && !seen[start] {
            seen[start] = true; stack = [start]
            var cells = 0, tot = 0
            var au: Float = 0, av: Float = 0, ax: Float = 0, ay: Float = 0
            while let c = stack.popLast() {
                cells += 1; tot += cnt[c]
                au += su[c]; av += sv[c]; ax += sx[c]; ay += sy[c]
                let cx = c % n, cy = c / n
                for dy in -1...1 { for dx in -1...1 {
                    let xx = cx + dx, yy = cy + dy
                    guard xx >= 0, yy >= 0, xx < n, yy < n else { continue }
                    let q = yy * n + xx
                    if occ[q] && !seen[q] { seen[q] = true; stack.append(q) }
                } }
            }
            if cells < pMinCells { continue }
            let t = Float(tot)
            feet.append(Foot(screen: SIMD2(au / t, av / t),
                             radius: (Float(cells) / .pi).squareRoot() / Float(n),
                             image: SIMD2(ax / t, ay / t)))
        }
        feet.sort { $0.radius > $1.radius }
        if feet.count > 24 { feet.removeLast(feet.count - 24) }
        return DetectResult(feet: feet, cells: cnt, points: points)
    }

    // MARK: - 送るメッセージ

    private func feetJSON(_ feet: [Foot]) -> String {
        let f = feet.map { String(format: "[%.4f,%.4f,%.4f]", $0.screen.x, $0.screen.y, $0.radius) }
        return #"{"type":"feet","f":["# + f.joined(separator: ",") + "]}"
    }

    // hello 用の状態（どのスレッドからも読むのでロックする）
    private let flagLock = NSLock()
    private var flagCalibrated = false, flagCalibrating = false
    private func updateFlags() {
        var c = false
        if case .calibrating = mode { c = true }
        let k = calibration != nil
        flagLock.lock(); flagCalibrating = c; flagCalibrated = k; flagLock.unlock()
    }

    private func helloJSON() -> String {
        flagLock.lock(); let a = flagCalibrated, b = flagCalibrating; flagLock.unlock()
        return #"{"type":"hello","calibrated":\#(a),"calib":\#(b)}"#
    }
}

enum TapDepth {
    case success(SIMD3<Float>)
    case failure(String)
}

/// 1 フレーム分の深度（コピーして持つ。ARFrame は持ち続けない）
struct DepthSnap {
    let width: Int, height: Int
    let depth: [Float]
    let conf: [UInt8]
    let rayX: [Float]   // 列ごとの (u - cx) / fx
    let rayY: [Float]   // 行ごとの -(v - cy) / fy

    init?(depth sd: ARDepthData, camera: ARCamera) {
        let db = sd.depthMap
        CVPixelBufferLockBaseAddress(db, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(db, .readOnly) }
        let w = CVPixelBufferGetWidth(db), h = CVPixelBufferGetHeight(db)
        guard let base = CVPixelBufferGetBaseAddress(db) else { return nil }
        let rb = CVPixelBufferGetBytesPerRow(db)
        var dd = [Float](repeating: 0, count: w * h)
        for j in 0..<h {
            let row = base.advanced(by: j * rb).assumingMemoryBound(to: Float32.self)
            for i in 0..<w { dd[j * w + i] = row[i] }
        }
        var cc = [UInt8](repeating: 2, count: w * h)
        if let cb = sd.confidenceMap {
            CVPixelBufferLockBaseAddress(cb, .readOnly)
            if let cbase = CVPixelBufferGetBaseAddress(cb) {
                let crb = CVPixelBufferGetBytesPerRow(cb)
                for j in 0..<h {
                    let row = cbase.advanced(by: j * crb).assumingMemoryBound(to: UInt8.self)
                    for i in 0..<w { cc[j * w + i] = row[i] }
                }
            }
            CVPixelBufferUnlockBaseAddress(cb, .readOnly)
        }
        // カメラの内部パラメータはカメラ画像の解像度のもの → 深度の画素に合わせる
        let K = camera.intrinsics
        let res = camera.imageResolution
        let sx = Float(res.width) / Float(w), sy = Float(res.height) / Float(h)
        let fx = K[0][0], fy = K[1][1], cx = K[2][0], cy = K[2][1]
        rayX = (0..<w).map { ((Float($0) + 0.5) * sx - cx) / fx }
        rayY = (0..<h).map { -((Float($0) + 0.5) * sy - cy) / fy }
        width = w; height = h; depth = dd; conf = cc
    }

    /// カメラ画像(0〜1)の位置の 3D 点。まわり 9x9 の中央値を使う。
    /// 遠くの床は信頼度が下がるので、信頼度は問わない（中央値で外れ値をおさえる）
    func point(atImage p: SIMD2<Float>) -> TapDepth {
        let ci = Int(p.x * Float(width)), cj = Int(p.y * Float(height))
        var vals: [Float] = []
        var good = 0
        for dj in -4...4 { for di in -4...4 {
            let i = ci + di, j = cj + dj
            guard i >= 0, j >= 0, i < width, j < height else { continue }
            let k = j * width + i
            let d = depth[k]
            if d.isFinite, d > 0.1 { vals.append(d); if conf[k] >= 1 { good += 1 } }
        } }
        guard vals.count >= 10 else {
            return .failure("距離のデータがありません（\(vals.count)点）。黒い物や光る物の上ではないか確かめてください")
        }
        vals.sort()
        let d = vals[vals.count / 2]
        if d > 6 {
            return .failure(String(format: "遠すぎます（%.1fm）。LiDAR は 5m くらいまでです", d))
        }
        if good == 0 && d > 4.5 {
            return .failure(String(format: "遠くて測れません（%.1fm）。iPhone を近づけてください", d))
        }
        let i = min(max(ci, 0), width - 1), j = min(max(cj, 0), height - 1)
        return .success(SIMD3(rayX[i] * d, rayY[j] * d, -d))
    }
}
