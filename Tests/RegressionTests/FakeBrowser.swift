import WebKit
import XCTest
@testable import PassAgentCore

/// Answers like OpenCLI's local service, but runs every script in a real WebKit page. Pages are loaded
/// from strings with a chosen address, so nothing goes over the network.
final class FakeBrowser: NSObject {
    let port: UInt16
    var beforeSessions: ((Int) -> Void)?
    private var sessionCalls = 0
    private(set) var requestCount = 0
    var sessions = ["shop"]
    var tab = "tab-1"
    var frames = [[String: Any]]()
    var frameWindow: FakeBrowser?
    /// What Chrome reports for the tab. Nil behaves like an OpenCLI version that does not say.
    var address: String?
    /// Called on the main thread before each script, with the number of scripts so far.
    var beforeScript: ((Int) -> Void)?
    private(set) var scripts: [String] = []

    private let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 1000, height: 800))
    private let server: Descriptor
    private let closed = DispatchSemaphore(value: 0)
    private var isClosing = false

    override init() {
        server = try! Descriptor.adopting(socket(AF_INET, SOCK_STREAM, 0), "")
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        port = withUnsafeMutablePointer(to: &address) { [server] pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                XCTAssertEqual(Darwin.bind(server.raw, $0, size), 0)
                XCTAssertEqual(Darwin.listen(server.raw, 16), 0)
                getsockname(server.raw, $0, &size)
            }
            return UInt16(bigEndian: pointer.pointee.sin_port)
        }
        super.init()
        Thread.detachNewThread { [weak self, server, closed] in
            while let self, !self.isClosing {
                var wait = pollfd(fd: server.raw, events: Int16(POLLIN), revents: 0)
                guard poll(&wait, 1, 20) == 1 else { continue }
                self.answer(Descriptor(accept(server.raw, nil, nil)))
            }
            server.close()
            closed.signal()
        }
    }

    /// Gives up the port, as if OpenCLI had exited.
    func quit() {
        isClosing = true
        closed.wait()
    }

    private func answer(_ connection: Descriptor) {
        var request = Data()
        var block = [UInt8](repeating: 0, count: 65_536)
        while true {
            if let split = request.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: request[..<split.lowerBound], as: UTF8.self)
                let length = head.firstMatch(of: #/Content-Length: (\d+)/#).flatMap { Int($0.1) } ?? 0
                if request.count >= split.upperBound + length {
                    requestCount += 1
                    let reply = head.hasPrefix("GET /status") ? status : command(request[split.upperBound...])
                    let body = try! JSONSerialization.data(withJSONObject: reply)
                    let response = Data("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n".utf8) + body
                    _ = response.withUnsafeBytes { write(connection.raw, $0.baseAddress, $0.count) }
                    return
                }
            }
            let count = Darwin.read(connection.raw, &block, block.count)
            guard count > 0 else { return }
            request.append(contentsOf: block[0..<count])
        }
    }

    private var status: [String: Any] {
        ["ok": true, "pid": Int(getpid()), "daemonVersion": "2.2.0", "extensionConnected": true, "contextId": "work",
         "profiles": [["contextId": "work"]]]
    }

    private func command(_ body: Data) -> [String: Any] {
        let fields = try! JSONSerialization.jsonObject(with: body) as! [String: Any]
        if fields["action"] as? String == "frames" {
            guard fields["page"] as? String == tab else { return ["ok": false] }
            return ["ok": true, "data": frames]
        }
        guard fields["action"] as? String == "exec" else {
            sessionCalls += 1
            if let beforeSessions { DispatchQueue.main.sync { beforeSessions(sessionCalls) } }
            var known = ["page": tab]
            known["url"] = address
            return ["ok": true, "data": ["sessions": sessions.map { ["session": $0, "surface": "browser", "tabs": [known]] as [String: Any] }]]
        }
        let script = fields["code"] as! String
        var reply: [String: Any] = ["ok": false]
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.main.async { [self] in
            beforeScript?(scripts.count)
            scripts.append(script)
            guard fields["page"] == nil || fields["page"] as? String == tab else { done.signal(); return }
            var context = view
            var code = script
            if let index = fields["frameIndex"] as? Int {
                guard let frameWindow, frames.indices.contains(index), let address, let origin = try? WebOrigin(address)
                else { done.signal(); return }
                context = frameWindow.view
                // Each WebKit document is offline. Emulate the direct parent relationship.
                code = """
                    (() => {
                      const top = {}, parent = top, isSecureContext = true;
                      const location = {href: window.location.href, origin: window.location.origin,
                                        ancestorOrigins: ['\(origin)']};
                      return \(script);
                    })()
                    """
            }
            context.evaluateJavaScript(code) { [self] value, _ in
                if let value { reply = ["ok": true, "data": value, "page": tab] }
                done.signal()
            }
        }
        done.wait()
        return reply
    }

    /// Loads a page and waits for it.
    func load(_ html: String, at address: String = "https://shop.example.com/login") {
        view.loadHTMLString(html, baseURL: URL(string: address))
        let deadline = Date().addingTimeInterval(10)
        repeat { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) } while view.isLoading && Date() < deadline
    }

    /// For use inside `beforeScript`, where the run loop is busy. The next script runs in the new page.
    func navigate(_ script: String) { view.evaluateJavaScript(script) }

    func read(_ script: String) -> String {
        var result: String?
        view.evaluateJavaScript("String(\(script))") { value, error in result = value as? String ?? "错误 \(String(describing: error))" }
        while result == nil { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        return result!
    }

    /// Runs blocking code while the page stays responsive.
    func during<T>(_ body: @escaping () throws -> T) throws -> T {
        var result: Swift.Result<T, Error>?
        DispatchQueue.global().async { let value = Swift.Result { try body() }; DispatchQueue.main.async { result = value } }
        while result == nil { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        return try result!.get()
    }
}

enum Pages {
    /// Counts submissions, so a test can prove that filling never submits.
    static let login = """
    <script>window.submits = 0</script>
    <form action="/session" onsubmit="window.submits++; return false">
      <input id="user" name="username" autocomplete="username"><input id="pass" type="password" name="password">
      <button onclick="window.submits++">登录</button></form>
    """
    static let signedIn = "<header>您好，<span class=who>ops@example.com</span></header><h1>待发货订单</h1><input type=search name=q>"
    static let change = """
    <form><input id=old type=password autocomplete=current-password>
    <input id=new type=password autocomplete=new-password><input id=again type=password autocomplete=new-password></form>
    """
}
