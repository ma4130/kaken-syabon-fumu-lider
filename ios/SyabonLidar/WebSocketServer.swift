import Foundation
import Network

/// パソコンのページがつないでくる WebSocket サーバー（ws://iPhoneのIP:8765）。
/// 送るだけ。ページからのメッセージは今は使わない。
final class WebSocketServer {
    static let port: UInt16 = 8765

    private let queue = DispatchQueue(label: "ws.server")
    private var listener: NWListener?
    private var clients: [ObjectIdentifier: Client] = [:]

    /// つながっている数が変わったとき・状態が変わったとき（メインスレッドで呼ぶ）
    var onChange: ((_ clients: Int, _ status: String) -> Void)?
    /// 新しくつながったときに最初に送るメッセージ
    var helloMessage: (() -> String)?

    private final class Client {
        let conn: NWConnection
        var inflight = 0
        init(_ c: NWConnection) { conn = c }
    }

    func start() {
        queue.async { self.startListener() }
    }

    private func startListener() {
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        let params = NWParameters.tcp
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        params.allowLocalEndpointReuse = true
        do {
            let l = try NWListener(using: params, on: NWEndpoint.Port(rawValue: Self.port)!)
            l.newConnectionHandler = { [weak self] c in self?.accept(c) }
            l.stateUpdateHandler = { [weak self] st in
                guard let self else { return }
                switch st {
                case .ready: self.report("待っています")
                case .failed(let e):
                    self.report("サーバーが止まりました（\(e)）。3秒後にやりなおします")
                    l.cancel()
                    self.queue.asyncAfter(deadline: .now() + 3) { self.startListener() }
                default: break
                }
            }
            l.start(queue: queue)
            listener = l
        } catch {
            report("サーバーを始められません（\(error)）")
            queue.asyncAfter(deadline: .now() + 3) { self.startListener() }
        }
    }

    private func accept(_ c: NWConnection) {
        let client = Client(c)
        let id = ObjectIdentifier(client)
        clients[id] = client
        c.stateUpdateHandler = { [weak self] st in
            guard let self else { return }
            switch st {
            case .ready:
                if let hello = self.helloMessage?() { self.send(hello, to: client) }
                self.report(nil)
            case .failed, .cancelled:
                self.clients[id] = nil
                self.report(nil)
            default: break
            }
        }
        c.start(queue: queue)
        receive(client, id: id)
    }

    private func receive(_ client: Client, id: ObjectIdentifier) {
        client.conn.receiveMessage { [weak self] _, ctx, _, err in
            guard let self else { return }
            if err != nil {
                client.conn.cancel(); return
            }
            if let meta = ctx?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata,
               meta.opcode == .close {
                client.conn.cancel(); return
            }
            self.receive(client, id: id)
        }
    }

    private func send(_ text: String, to client: Client) {
        // 遅いパソコンには送りすぎない（たまっていたらその回は飛ばす）
        if client.inflight > 4 { return }
        client.inflight += 1
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        let ctx = NWConnection.ContentContext(identifier: "msg", metadata: [meta])
        client.conn.send(content: Data(text.utf8), contentContext: ctx, isComplete: true,
                         completion: .contentProcessed { [weak self] _ in
            self?.queue.async { client.inflight -= 1 }
        })
    }

    /// 全員に送る（どのスレッドからでもよい）
    func broadcast(_ text: String) {
        queue.async {
            for c in self.clients.values where c.conn.state == .ready { self.send(text, to: c) }
        }
    }

    private var lastStatus = "準備中"
    private func report(_ status: String?) {
        if let status { lastStatus = status }
        let n = clients.values.filter { $0.conn.state == .ready }.count
        let s = lastStatus
        DispatchQueue.main.async { self.onChange?(n, s) }
    }
}

/// iPhone の IP アドレス（Wi-Fi とインターネット共有）
func localIPAddresses() -> [String] {
    var result: [String] = []
    var ifaddr: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
    defer { freeifaddrs(ifaddr) }
    var p: UnsafeMutablePointer<ifaddrs>? = first
    while let cur = p {
        let ifa = cur.pointee
        let name = String(cString: ifa.ifa_name)
        if let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
           name == "en0" || name.hasPrefix("bridge") {
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count),
                           nil, 0, NI_NUMERICHOST) == 0 {
                result.append(String(cString: host))
            }
        }
        p = ifa.ifa_next
    }
    return result
}
