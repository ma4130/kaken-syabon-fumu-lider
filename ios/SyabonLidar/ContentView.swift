import ARKit
import RealityKit
import SwiftUI

/// カメラ映像（RealityKit の ARView に、こちらの ARSession を使わせる）
struct CameraView: UIViewRepresentable {
    let session: ARSession
    func makeUIView(context: Context) -> ARView {
        let v = ARView(frame: .zero, cameraMode: .ar, automaticallyConfigureSession: false)
        v.session = session
        v.renderOptions = [.disableMotionBlur, .disableDepthOfField, .disablePersonOcclusion,
                           .disableGroundingShadows, .disableFaceMesh, .disableHDR, .disableCameraGrain]
        return v
    }
    func updateUIView(_ uiView: ARView, context: Context) {}
}

struct ContentView: View {
    @EnvironmentObject var t: FootTracker
    @State private var showSettings = false
    @State private var dark = false
    /// ドラッグ中の点と、ドラッグを始めたときのその点の位置（画面の座標）
    @State private var dragIndex: Int?
    @State private var dragStart: CGPoint = .zero

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.ignoresSafeArea()
            VStack(spacing: 0) {
                if !dark { topBar }
                // カメラ映像は切らずに全体を見せる（LiDAR は映像の全体を測っているので）。
                // 縦持ちのカメラ画像は 3:4 なので、同じ比のわくに入れると左右が切れない
                GeometryReader { geo in
                    ZStack {
                        CameraView(session: t.session)
                            .opacity(dark ? 0 : 1)
                        overlay(size: geo.size)
                            .contentShape(Rectangle())
                            .gesture(handleDrag(size: geo.size))
                    }
                    .onAppear { t.viewportSize = geo.size }
                    .onChange(of: geo.size) { _, s in t.viewportSize = s }
                }
                .aspectRatio(3.0 / 4.0, contentMode: .fit)
                .clipped()
                Spacer(minLength: 0)
            }
            if dark {
                Color.black.ignoresSafeArea()
                    .onTapGesture { dark = false }
                Text("省電力表示中（タップでもどる）\n足 \(t.feet.count) ／ つながっているパソコン \(t.clients)")
                    .multilineTextAlignment(.center).foregroundStyle(.gray)
                    .frame(maxHeight: .infinity)
            } else {
                bottomPanel
            }
        }
        .ignoresSafeArea(.keyboard)
        .statusBarHidden()
    }

    // MARK: 重ね描き（足・位置合わせの点・投影のわく）

    private func overlay(size: CGSize) -> some View {
        Canvas { ctx, sz in
            let T = t.displayTransform
            func toView(_ p: SIMD2<Float>) -> CGPoint {
                let q = CGPoint(x: CGFloat(p.x), y: CGFloat(p.y)).applying(T)
                return CGPoint(x: q.x * sz.width, y: q.y * sz.height)
            }
            // 投影のわく
            if let c = t.calibration, case .running = t.mode {
                var path = Path()
                for (i, p) in c.imagePoints.enumerated() {
                    i == 0 ? path.move(to: toView(p)) : path.addLine(to: toView(p))
                }
                path.closeSubpath()
                ctx.stroke(path, with: .color(.yellow.opacity(0.8)), lineWidth: 2)
            }
            // 位置合わせの枠と 4 つの点
            if case .calibrating = t.mode, t.handles.count == 4 {
                let vs = t.handles.map(toView)
                var quad = Path()
                quad.addLines(vs); quad.closeSubpath()
                ctx.fill(quad, with: .color(.yellow.opacity(0.12)))
                ctx.stroke(quad, with: .color(.yellow), lineWidth: 2)
                for (i, v) in vs.enumerated() {
                    let ok = t.handleDistance[i] != nil
                    let col: Color = ok ? .yellow : .red
                    let r: CGFloat = dragIndex == i ? 30 : 22
                    let ring = Path(ellipseIn: CGRect(x: v.x - r, y: v.y - r, width: r * 2, height: r * 2))
                    ctx.fill(ring, with: .color(col.opacity(dragIndex == i ? 0.25 : 0.12)))
                    ctx.stroke(ring, with: .color(col), lineWidth: 2)
                    // 真ん中の十字（ここを白い円の真ん中に合わせる）
                    var cross = Path()
                    cross.move(to: CGPoint(x: v.x - r, y: v.y)); cross.addLine(to: CGPoint(x: v.x + r, y: v.y))
                    cross.move(to: CGPoint(x: v.x, y: v.y - r)); cross.addLine(to: CGPoint(x: v.x, y: v.y + r))
                    ctx.stroke(cross, with: .color(col), lineWidth: 1)
                    // 番号は枠の外側に、距離はその下に
                    let c = CGPoint(x: vs.map(\.x).reduce(0, +) / 4, y: vs.map(\.y).reduce(0, +) / 4)
                    let dx = v.x - c.x, dy = v.y - c.y, len = max(1, (dx * dx + dy * dy).squareRoot())
                    let lp = CGPoint(x: v.x + dx / len * (r + 18), y: v.y + dy / len * (r + 18))
                    ctx.draw(Text("\(i + 1)").font(.title2.bold()).foregroundColor(col), at: lp)
                    let dist = t.handleDistance[i].map { String(format: "%.1fm", $0) } ?? "測れない"
                    ctx.draw(Text(dist).font(.caption.bold()).foregroundColor(col), at: CGPoint(x: lp.x, y: lp.y + 20))
                }
            }
            // 足
            for f in t.feet {
                let v = toView(f.image)
                let r: CGFloat = 18
                ctx.fill(Path(ellipseIn: CGRect(x: v.x - r, y: v.y - r, width: r * 2, height: r * 2)),
                         with: .color(.cyan.opacity(0.55)))
                ctx.stroke(Path(ellipseIn: CGRect(x: v.x - r, y: v.y - r, width: r * 2, height: r * 2)),
                           with: .color(.white), lineWidth: 2)
            }
        }
    }

    /// 点のドラッグ。指の下に点を飛ばさず、動かした分だけ動かす（指で白い円が隠れないように）
    private func handleDrag(size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { g in
                guard case .calibrating = t.mode, t.handles.count == 4, size.width > 0 else { return }
                let T = t.displayTransform
                func toView(_ p: SIMD2<Float>) -> CGPoint {
                    let q = CGPoint(x: CGFloat(p.x), y: CGFloat(p.y)).applying(T)
                    return CGPoint(x: q.x * size.width, y: q.y * size.height)
                }
                if dragIndex == nil {
                    // いちばん近い点をつかむ（遠すぎたらつかまない）
                    let vs = t.handles.map(toView)
                    let d = vs.map { hypot($0.x - g.startLocation.x, $0.y - g.startLocation.y) }
                    guard let i = d.indices.min(by: { d[$0] < d[$1] }), d[i] < 80 else { return }
                    dragIndex = i
                    dragStart = vs[i]
                }
                guard let i = dragIndex else { return }
                let v = CGPoint(x: dragStart.x + g.translation.width, y: dragStart.y + g.translation.height)
                let q = CGPoint(x: v.x / size.width, y: v.y / size.height).applying(T.inverted())
                t.moveHandle(i, to: SIMD2(Float(q.x), Float(q.y)))
            }
            .onEnded { _ in dragIndex = nil }
    }

    // MARK: 上：つなぎ先

    private var topBar: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Circle().fill(t.clients > 0 ? .green : .orange).frame(width: 10, height: 10)
                Text(t.clients > 0 ? "パソコンとつながっています（\(t.clients)）" : "パソコンを待っています")
                    .font(.subheadline.bold())
                Spacer()
                Text(String(format: "%.0f fps", t.fps)).font(.caption.monospacedDigit())
            }
            if t.addresses.isEmpty {
                Text("Wi-Fi につながっていません").font(.caption)
            } else {
                ForEach(t.addresses, id: \.self) { a in
                    Text("ページに入れるアドレス： \(a)").font(.system(.body, design: .monospaced).bold())
                }
            }
        }
        .padding(10)
        .foregroundStyle(.white)
        .background(.black.opacity(0.6))
        .onTapGesture { t.refreshAddresses() }
    }

    // MARK: 下：操作

    private var bottomPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            // 位置合わせ中はカメラ映像をなるべく隠さないよう 1 行だけ
            if case .running = t.mode {
                if !t.message.isEmpty {
                    Text(t.message).font(.callout.bold()).foregroundStyle(.yellow)
                }
                miniMap
            }
            if case .calibrating = t.mode {
                Text(t.message).font(.subheadline.bold()).foregroundStyle(.yellow).lineLimit(3)
                HStack {
                    Button("決定") { t.finishCalibration() }.buttonStyle(.borderedProminent)
                    Button("やめる") { t.cancelCalibration() }.buttonStyle(.bordered)
                    Spacer()
                    Text("点は動かした分だけ動きます").font(.caption2).foregroundStyle(.white.opacity(0.7))
                }
            } else if case .recordingBackground(let left) = t.mode {
                Text("背景を記録中… あと \(left)").font(.headline)
            } else {
                HStack {
                    Button("位置合わせ") { t.beginCalibration() }.buttonStyle(.borderedProminent)
                    Button("背景を記録") { t.recordBackground() }.buttonStyle(.bordered)
                    Spacer()
                    Button { showSettings.toggle() } label: { Image(systemName: "slider.horizontal.3") }
                        .buttonStyle(.bordered)
                    Button { dark = true } label: { Image(systemName: "moon.fill") }
                        .buttonStyle(.bordered)
                }
            }
            if showSettings { settings }
        }
        .padding(12)
        .foregroundStyle(.white)
        .background(.black.opacity(0.6))
    }

    /// 投影画面から見た足の位置（パソコンなしでも確かめられる）
    private var miniMap: some View {
        HStack(alignment: .bottom) {
            Canvas { ctx, sz in
                ctx.stroke(Path(CGRect(origin: .zero, size: sz)), with: .color(.white.opacity(0.6)), lineWidth: 1)
                for f in t.feet {
                    let p = CGPoint(x: CGFloat(f.screen.x) * sz.width, y: CGFloat(f.screen.y) * sz.height)
                    let r = max(4, CGFloat(f.radius) * sz.width)
                    ctx.fill(Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2)),
                             with: .color(.cyan))
                }
            }
            .frame(width: 160, height: 90)
            VStack(alignment: .leading, spacing: 2) {
                Text("足 \(t.feet.count)")
                Text("点 \(t.pointCount)")
                Text(t.calibration == nil ? "位置合わせ：まだ" : "位置合わせ：済み")
                Text(t.hasBackground ? "背景：記録済み" : "背景：なし")
            }
            .font(.caption.monospacedDigit())
        }
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("床からの高さ（下）\(Int(t.minHeightCm))cm").frame(width: 170, alignment: .leading)
                Slider(value: $t.minHeightCm, in: 1...15, step: 1)
            }
            HStack {
                Text("床からの高さ（上）\(Int(t.maxHeightCm))cm").frame(width: 170, alignment: .leading)
                Slider(value: $t.maxHeightCm, in: 10...80, step: 1)
            }
            HStack {
                Text("足の大きさ（最小）\(Int(t.minCells))").frame(width: 170, alignment: .leading)
                Slider(value: $t.minCells, in: 1...20, step: 1)
            }
            Text("勝手に反応する → 「下」を上げる・「最小」を上げる・背景を記録。\n反応がにぶい → 「下」を下げる・「最小」を下げる。")
                .font(.caption2).foregroundStyle(.white.opacity(0.75))
            HStack {
                Button("位置合わせを消す", role: .destructive) { t.resetCalibration() }
                Button("背景を消す") { t.clearBackground() }
            }
            .buttonStyle(.bordered).font(.caption)
        }
        .font(.caption)
    }
}
