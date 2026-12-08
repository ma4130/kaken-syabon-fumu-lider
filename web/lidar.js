// シャボン玉 ふみふみ：iPhone の LiDAR で足を見つける
// iPhone アプリ「ふみふみLiDAR」が ws://iPhoneのIP:8765 で足の位置（画面の 0〜1 座標）を送ってくる。
// ページ本体は update のたびに FumuLidar.feet() を見て、その場所の玉を割る。
(() => {
  "use strict";
  const PORT = 8765;
  const KEY = "syabonFumuLidar";
  const STALE_MS = 300;                 // これより古い足は使わない
  // 位置合わせの目印（0〜1 の画面座標）。iPhone アプリ Geometry.swift の calibMarkers と同じ
  const MARKERS = [[0.1, 0.1], [0.9, 0.1], [0.9, 0.9], [0.1, 0.9]];

  const L = { ip: "", on: "0", show: "0" };
  try { Object.assign(L, JSON.parse(localStorage.getItem(KEY) || "{}")); } catch (e) {}
  const save = () => { try { localStorage.setItem(KEY, JSON.stringify(L)); } catch (e) {} };

  let ws = null, retry = 0, feet = [], feetAt = 0, markers = false, markersByApp = false, connected = false;

  // ---------- 設定パネルに項目を足す ----------
  const panel = document.getElementById("panel");
  const camH3 = [...panel.querySelectorAll("h3")].find((h) => h.textContent.includes("カメラ"));
  const box = document.createElement("div");
  box.innerHTML = `
  <h3>iPhone の LiDAR で足を見つける</h3>
  <p class="note">iPhone（Pro）で「ふみふみLiDAR」アプリを開き、アプリの上に出ているアドレスを入れて「つなぐ」。
  はじめての時はアプリの「位置合わせ」を押すと、ここに 1〜4 の目印が出るので、アプリの点をドラッグして合わせます。パソコンと iPhone は同じ Wi-Fi に。</p>
  <div class="row"><label>iPhone のアドレス</label>
    <input id="lidarIp" type="text" inputmode="decimal" placeholder="192.168.0.10" style="font:inherit;width:150px">
    <button class="btn" id="lidarBtn" type="button">つなぐ</button></div>
  <div class="row"><label>足を表示</label>
    <span class="seg" id="lidarShow"><button data-v="0">しない</button><button data-v="1">する</button></span>
    <button class="btn" id="lidarMarkBtn" type="button">目印を出す</button></div>
  <div id="lidarStatus" style="font-size:13px;color:#ffe08a;min-height:1.2em"></div>`;
  panel.insertBefore(box, camH3 || null);
  const $ = (id) => document.getElementById(id);
  $("lidarIp").value = L.ip;
  const paintBtn = () => { $("lidarBtn").textContent = L.on === "1" ? "切る" : "つなぐ"; };
  const paintShow = () => $("lidarShow").querySelectorAll("button").forEach((b) => b.classList.toggle("on", b.dataset.v === L.show));
  paintBtn(); paintShow();
  $("lidarShow").addEventListener("click", (e) => {
    const b = e.target.closest("button"); if (!b) return;
    L.show = b.dataset.v; save(); paintShow();
  });
  $("lidarBtn").addEventListener("click", () => {
    if (L.on === "1") { L.on = "0"; save(); disconnect(); status("切りました"); }
    else {
      const ip = $("lidarIp").value.trim().replace(/^wss?:\/\//, "").replace(/[:/].*$/, "");
      if (!ip) { status("iPhone のアドレスを入れてください"); return; }
      $("lidarIp").value = ip;
      L.ip = ip; L.on = "1"; save(); connect();
    }
    paintBtn();
  });
  $("lidarIp").addEventListener("keydown", (e) => { if (e.key === "Enter") $("lidarBtn").click(); });
  $("lidarMarkBtn").addEventListener("click", () => setMarkers(!markers, false));

  function status(s) { $("lidarStatus").textContent = s; }

  // ---------- つなぐ ----------
  function connect() {
    disconnect();
    if (L.on !== "1" || !L.ip) return;
    status(`つないでいます… ws://${L.ip}:${PORT}`);
    let sock;
    try { sock = new WebSocket(`ws://${L.ip}:${PORT}`); } catch (e) { status("アドレスがおかしいようです"); return; }
    ws = sock;
    sock.onopen = () => { connected = true; status("iPhone とつながりました"); };
    sock.onmessage = (ev) => {
      let m; try { m = JSON.parse(ev.data); } catch (e) { return; }
      if (m.type === "feet") {
        feet = (m.f || []).map((a) => ({ x: a[0], y: a[1], r: a[2] || 0 }));
        feetAt = performance.now();
      } else if (m.type === "calib") {
        setMarkers(!!m.on, true);
      } else if (m.type === "hello") {
        status(m.calibrated ? "iPhone とつながりました" : "iPhone とつながりました。アプリで「位置合わせ」をしてください");
        if (m.calib) setMarkers(true, true);
      }
    };
    sock.onclose = () => {
      if (ws !== sock) return;
      ws = null; feet = [];
      if (markersByApp) setMarkers(false, true);
      if (L.on === "1") {
        status(connected ? "iPhone との接続が切れました。つなぎなおしています…"
                         : `つながりません（${L.ip}）。アプリが開いているか、同じ Wi-Fi か確かめてください。つなぎなおしています…`);
        connected = false;
        clearTimeout(retry); retry = setTimeout(connect, 2000);
      }
    };
  }
  function disconnect() {
    clearTimeout(retry);
    if (ws) { const s = ws; ws = null; try { s.close(); } catch (e) {} }
    connected = false; feet = [];
  }

  // ---------- 位置合わせの目印・足の表示 ----------
  const cv = document.createElement("canvas");
  cv.id = "lidarOverlay";
  cv.style.cssText = "position:fixed;inset:0;width:100vw;height:100vh;pointer-events:none;z-index:4";
  document.body.appendChild(cv);
  const ctx = cv.getContext("2d");

  function setMarkers(on, byApp) {
    markers = on; markersByApp = on && byApp;
    cv.style.zIndex = on ? "19" : "4";
    $("lidarMarkBtn").textContent = on ? "目印を消す" : "目印を出す";
  }
  addEventListener("keydown", (e) => { if (markers && e.key === "Escape") setMarkers(false, false); });

  function draw() {
    const dpr = devicePixelRatio || 1, W = innerWidth, H = innerHeight;
    if (cv.width !== Math.round(W * dpr) || cv.height !== Math.round(H * dpr)) { cv.width = Math.round(W * dpr); cv.height = Math.round(H * dpr); }
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    ctx.clearRect(0, 0, W, H);
    if (markers) {
      ctx.fillStyle = "#000"; ctx.fillRect(0, 0, W, H);
      const r = Math.min(W, H) * 0.07;
      MARKERS.forEach(([u, v], i) => {
        const x = u * W, y = v * H;
        // 白い円の真ん中に黒い点（ここをタップ）、番号は円の内側（画面の中央より）に
        ctx.fillStyle = "#fff"; ctx.beginPath(); ctx.arc(x, y, r, 0, Math.PI * 2); ctx.fill();
        ctx.fillStyle = "#000"; ctx.beginPath(); ctx.arc(x, y, r * 0.18, 0, Math.PI * 2); ctx.fill();
        const tx = x + Math.sign(0.5 - u) * r * 2, ty = y + Math.sign(0.5 - v) * r * 1.6;
        ctx.fillStyle = "#fff"; ctx.font = `bold ${r * 1.3}px sans-serif`; ctx.textAlign = "center"; ctx.textBaseline = "middle";
        ctx.fillText(String(i + 1), tx, ty);
      });
      const fs = Math.min(Math.min(W, H) * 0.035, W / 34);
      ctx.fillStyle = "#fff"; ctx.font = `bold ${fs}px sans-serif`; ctx.textAlign = "center"; ctx.textBaseline = "middle";
      ctx.fillText("iPhone の画面で、4 つの点をドラッグして", W / 2, H / 2 - fs * 1.4);
      ctx.fillText("白い円の真ん中に、同じ番号の点を合わせて「決定」", W / 2, H / 2);
      ctx.font = `${fs * 0.7}px sans-serif`;
      ctx.fillText(markersByApp ? "（終わると自動で消えます）" : "（Esc で消えます）", W / 2, H / 2 + fs * 1.4);
    }
    if (L.show === "1") {
      for (const f of api.feet()) {
        const x = f.x * W, y = f.y * H, r = Math.max(14, f.r * W);
        ctx.fillStyle = "rgba(90,220,255,0.35)"; ctx.strokeStyle = "#5adcff"; ctx.lineWidth = 3;
        ctx.beginPath(); ctx.arc(x, y, r, 0, Math.PI * 2); ctx.fill(); ctx.stroke();
      }
    }
    requestAnimationFrame(draw);
  }

  // ---------- ページ本体から使う ----------
  const api = {
    /** いまの足（画面の 0〜1 座標、r は画面の幅に対する半径）。位置合わせの目印を出している間はなし */
    feet: () => (markers || performance.now() - feetAt > STALE_MS ? [] : feet),
    get connected() { return connected; },
    /** テスト用：足を入れる */
    inject: (list) => { feet = list; feetAt = performance.now(); },
    setMarkers,
  };
  window.FumuLidar = api;

  requestAnimationFrame(draw);
  if (L.on === "1" && L.ip) connect();
})();
