import Darwin
import Foundation

/// Talks to OpenCLI's local service the way its own CLI does. A password travels in the request body over
/// the loopback interface, never as a command-line argument and never through a proxy.
public struct Browser {
    public struct Status: Equatable {
        public let pid: pid_t
        public let version: String
        public let profile: String
    }

    private let port: UInt16

    public init(port: UInt16) { self.port = port }

    // MARK: Transport

    /// With `service`, nothing is sent unless that process still owns the port after connecting. A prompt can
    /// take minutes, and the port may have changed hands since the first look.
    private func request(
        _ method: String, _ path: String, body: Data? = nil, seconds: Int, service: pid_t? = nil
    ) throws -> [String: Any] {
        let connection = try Descriptor.adopting(socket(AF_INET, SOCK_STREAM, 0), "创建套接字")
        var limit = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(connection.raw, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(connection.raw, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else {
            if errno == EPERM { throw AgentSandbox.failure }
            throw Failure(.unavailable, "OpenCLI 的浏览器服务没有运行。请先用 opencli browser open 打开网站。")
        }
        if let service, !Self.ownsListener(service, port: port) {
            throw Failure(.unavailable, "OpenCLI 的浏览器服务中途换了进程，没有发送任何内容。请重新检查页面。")
        }
        var head = "\(method) \(path) HTTP/1.0\r\nHost: 127.0.0.1:\(port)\r\nX-OpenCLI: 1\r\n"
        if let body { head += "Content-Type: application/json\r\nContent-Length: \(body.count)\r\n" }
        let message = Data((head + "\r\n").utf8) + (body ?? Data())
        var offset = 0
        while offset < message.count {
            let sent = message.withUnsafeBytes { Darwin.send(connection.raw, $0.baseAddress! + offset, $0.count - offset, 0) }
            if sent > 0 { offset += sent } else if errno != EINTR { throw Failure(.unavailable, "和 OpenCLI 的连接中断。") }
        }
        var response = Data()
        var block = [UInt8](repeating: 0, count: 65_536)
        while response.count < 4 << 20 {
            let count = recv(connection.raw, &block, block.count, 0)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { break }
            response.append(contentsOf: block[0..<count])
        }
        guard let split = response.range(of: Data("\r\n\r\n".utf8)),
              let json = try? JSONSerialization.jsonObject(with: response[split.upperBound...]) as? [String: Any] else {
            throw Failure(.unavailable, "OpenCLI 没有返回可识别的结果。")
        }
        return json
    }

    /// Checks who is listening before anything else is sent.
    public func status(profile: String?) throws -> Status {
        let query = profile.map { "?contextId=" + ($0.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "") } ?? ""
        let reply = try request("GET", "/status" + query, seconds: 3)
        guard let pid = (reply["pid"] as? Int).flatMap({ pid_t(exactly: $0) }), Self.ownsListener(pid, port: port) else {
            throw Failure(.unavailable, "端口 \(port) 上的服务不属于当前用户，没有发送任何内容。")
        }
        let profiles = (reply["profiles"] as? [[String: Any]] ?? []).compactMap { $0["contextId"] as? String }
        if reply["profileRequired"] as? Bool == true {
            throw Failure(.page, "连接了多个浏览器配置，请用 --profile 指定其中一个：\(profiles.joined(separator: "、"))。")
        }
        guard reply["extensionConnected"] as? Bool == true, let selected = reply["contextId"] as? String else {
            throw Failure(.unavailable, profile == nil
                ? "OpenCLI 的浏览器扩展没有连接。请打开 Chrome，稍等片刻再试。" : "指定的浏览器配置没有连接。")
        }
        guard profile == nil || profile == selected else { throw Failure(.page, "浏览器配置不匹配，已停止。") }
        return Status(pid: pid, version: reply["daemonVersion"] as? String ?? "未知", profile: selected)
    }

    /// Another account on this Mac could take the port first. The kernel only describes sockets of our own
    /// processes, so finding the listener there proves that it is ours.
    static func ownsListener(_ pid: pid_t, port: UInt16) -> Bool {
        let stride = MemoryLayout<proc_fdinfo>.stride
        let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0 else { return false }
        var list = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(needed) / stride + 16)
        let used = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &list, Int32(list.count * stride))
        guard used > 0 else { return false }
        return list.prefix(Int(used) / stride).contains { entry in
            guard entry.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) else { return false }
            var info = socket_fdinfo()
            let size = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, entry.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size,
                  info.psi.soi_kind == Int32(SOCKINFO_TCP) else { return false }
            let tcp = info.psi.soi_proto.pri_tcp, end = tcp.tcpsi_ini
            let address = end.insi_laddr.ina_46.i46a_addr4.s_addr
            return tcp.tcpsi_state == Int32(TSI_S_LISTEN) && Int32(end.insi_vflag) == INI_IPV4
                && (address == inet_addr("127.0.0.1") || address == 0)
                && UInt16(bigEndian: UInt16(truncatingIfNeeded: end.insi_lport)) == port
        }
    }

    /// One attempt only. A lost answer is reported as unknown, never sent again.
    private func command(_ fields: [String: Any], to status: Status) throws -> [String: Any] {
        let now = Int(Date().timeIntervalSince1970 * 1000)
        var body = fields
        body["id"] = "cmd_\(getpid())_\(now)_\(UInt16.random(in: 0...UInt16.max))"
        body["timeout"] = 20
        body["deadlineAt"] = now + 20_000
        body["contextId"] = status.profile
        return try request("POST", "/command", body: JSONSerialization.data(withJSONObject: body), seconds: 25, service: status.pid)
    }

    // MARK: Page

    /// Addresses of the session's tabs as Chrome itself reports them, by tab identity.
    ///
    /// Asking first also matters because OpenCLI opens a blank tab for a session it does not know. Versions
    /// before 2.1 cannot list sessions. There the result is empty and the check inside the page has to do.
    func tabs(of session: String, _ status: Status) throws -> [String: String] {
        let reply = try command(["action": "sessions"], to: status)
        guard let known = (reply["data"] as? [String: Any])?["sessions"] as? [[String: Any]] else { return [:] }
        guard let match = known.first(where: { $0["session"] as? String == session && $0["surface"] as? String == "browser" }) else {
            throw Failure(.page, "浏览器里没有名为“\(session)”的会话。请先用 opencli browser open 打开网站，并带上同一个 --session。")
        }
        var addresses: [String: String] = [:]
        for tab in match["tabs"] as? [[String: Any]] ?? [] {
            if let page = tab["page"] as? String { addresses[page] = tab["url"] as? String }
        }
        return addresses
    }

    func loginFrame(session: String, _ status: Status, page: String, address: String?, target: LoginFrameTarget) throws -> LoginFrame {
        guard let address, (try? WebOrigin(address)) == target.outer else {
            throw Failure(.page, "浏览器顶层地址与指定的登录页不符。")
        }
        let reply = try command(["action": "frames", "session": session, "surface": "browser", "page": page], to: status)
        // OpenCLI 2.2 omits the page ID on 'frames'. Both the following parent
        // check and the widget evaluation use 'exec', which must echo the pinned ID.
        guard reply["ok"] as? Bool == true, reply["page"] == nil || reply["page"] as? String == page,
              let frames = reply["data"] as? [[String: Any]] else {
            throw Failure(.page, "无法核实指定标签的登录框列表。")
        }
        return try LoginFrame.select(frames, parent: address, target: target) { script in
            try evaluate(script, session: session, status, page: page).reply
        }
    }

    /// Runs a script in one tab and returns the JSON it reports, plus the tab's identity.
    func evaluate(_ script: String, session: String, _ status: Status, page: String?,
                  frame: LoginFrame? = nil) throws -> (reply: [String: Any], page: String) {
        var fields: [String: Any] = ["action": "exec", "session": session, "surface": "browser", "code": script]
        fields["page"] = page
        if let frame {
            fields["frameIndex"] = frame.index
            fields["code"] = try frame.guarded(script)
        }
        let reply = try command(fields, to: status)
        guard reply["ok"] as? Bool == true, let id = reply["page"] as? String else {
            throw Failure(.page, "标签页已关闭、被替换或无法访问，没有继续。")
        }
        guard page == nil || id == page else { throw Failure(.page, "标签页已被切换，没有继续。") }
        guard let text = reply["data"] as? String,
              let result = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            throw Failure(.page, "页面没有返回检查结果，没有继续。")
        }
        return (result, id)
    }
}
