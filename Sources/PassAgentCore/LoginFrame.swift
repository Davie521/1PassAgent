import Foundation

/// The two browser origins are pinned independently. Saved URLs are search keys
/// only; they never select the destination of a fill.
struct LoginFrameTarget: Equatable {
    let outer: WebOrigin
    let receiver: WebOrigin
    var isAliyun: Bool { outer.description == "https://account.aliyun.com" }

    init(outer: WebOrigin, receiver: WebOrigin) throws {
        guard outer.scheme == "https", receiver.scheme == "https", outer != receiver,
              try WebOrigin(outer.description) == outer, try WebOrigin(receiver.description) == receiver else {
            throw Failure(.scope, "嵌入登录需要两个不同的 HTTPS 来源。")
        }
        self.outer = outer
        self.receiver = receiver
        guard isAliyun == (receiver.description == "https://passport.aliyun.com") else {
            throw Failure(.scope, "阿里云账密登录页和组件来源不匹配。")
        }
    }

    /// A saved apex URL can identify this site. A sibling host, a public suffix
    /// or another customer of a hosting platform cannot.
    var outerDomain: WebOrigin? {
        guard outer.port == 443, !outer.host.hasSuffix("."),
              let domain = AuditSuffixes.registrableDomain(outer.host, includePrivate: true) else { return nil }
        return try? WebOrigin("https://" + domain)
    }

    var savedOrigins: Set<WebOrigin> {
        var origins: Set<WebOrigin> = [outer, receiver]
        if sameSite, let outerDomain { origins.insert(outerDomain) }
        return origins
    }

    var sameSite: Bool {
        guard let outerDomain, receiver.port == 443, !receiver.host.hasSuffix(".") else { return false }
        return outerDomain.host == AuditSuffixes.registrableDomain(receiver.host, includePrivate: true)
    }
}

/// No query strings travel in the job or its history. The broker rechecks the
/// original page and frame before it looks up any item.
public struct LoginFrameBinding: Codable, Equatable {
    public let receiver: WebOrigin
    let session: String
    let profile: String
    let fingerprint: String
}

struct LoginFrame: Equatable {
    let target: LoginFrameTarget

    let index: Int
    private let id: String
    private let parent: String
    private let widget: String

    func binding(session: String, profile: String, page: String) -> LoginFrameBinding {
        let identity = [profile, session, page, parent, widget, id, String(index)].joined(separator: "\n")
        return LoginFrameBinding(receiver: target.receiver, session: session, profile: profile,
                                 fingerprint: Conversation.digest(identity))
    }

    private static func isAliyunPasswordWidget(_ address: String) -> Bool {
        guard let url = URLComponents(string: address), url.percentEncodedPath == "/havanaone/login/login.htm",
              let items = url.queryItems else { return false }
        func matches(_ key: String, _ value: String) -> Bool {
            items.filter { $0.name == key }.map(\.value) == [value]
        }
        return matches("appName", "aliyun") && matches("appEntrance", "aliyun_pc_pwd") &&
            matches("targetId", "alibaba-login-iframe")
    }

    static func select(_ frames: [[String: Any]], parent: String, target: LoginFrameTarget,
                       checkParent: (String) throws -> [String: Any]) throws -> Self {
        let invalid = Failure(.page, "无法在指定外层网页唯一确定该来源的登录框。")
        guard (try? WebOrigin(parent)) == target.outer,
              !target.isAliyun || URLComponents(string: parent)?.percentEncodedPath == "/login/login.htm"
        else { throw invalid }

        // Keep Chrome's original indices even when some frames are ineligible. Duplicate
        // addresses cannot be bound to a particular iframe by inspecting the parent's DOM.
        var candidates: [Self] = []
        var addresses = Set<String>()
        var identifiers = Set<String>()
        for (index, frame) in frames.enumerated() {
            guard let widget = frame["url"] as? String,
                  (try? WebOrigin(widget)) == target.receiver else { continue }
            if target.isAliyun && !isAliyunPasswordWidget(widget) { continue }
            guard frame["index"] as? Int == index, let id = frame["frameId"] as? String, !id.isEmpty,
                  identifiers.insert(id).inserted, addresses.insert(widget).inserted else { throw invalid }
            candidates.append(Self(target: target, index: index, id: id, parent: parent, widget: widget))
        }
        guard !candidates.isEmpty, !target.isAliyun || candidates.count == 1 else { throw invalid }
        let script = try parentCheck(parent: parent, widgets: candidates.map(\.widget), aliyun: target.isAliyun)
        let result = try checkParent(script)
        guard let ordinal = result["selected"] as? String, let i = Int(ordinal),
              candidates.indices.contains(i), String(i) == ordinal else {
            throw Failure(.page, "无法确认唯一、可见的账密登录框，请核对登录方式和页面。")
        }
        return candidates[i]
    }

    /// Probe every candidate in the same snapshot so a tab switch cannot combine
    /// stale visibility results. Only return an ordinal, never an address.
    private static func parentCheck(parent: String, widgets: [String], aliyun: Bool) throws -> String {
        let inputs = String(decoding: try JSONEncoder().encode([parent] + widgets), as: UTF8.self)
        return #"""
        (() => {
          const [page, ...widgets] = \#(inputs);
          if (top !== window || location.href !== page || !isSecureContext) return '{}';
          const positions = new Map(widgets.map((url, i) => [url, i]));
          const seen = new Set();
          let selected = null;
          for (const f of document.querySelectorAll('iframe')) {
            const position = positions.get(f.src);
            if (position === undefined) continue;
            if (seen.has(position)) return '{}';
            seen.add(position);
            if (!f.checkVisibility({checkOpacity:true,checkVisibilityCSS:true})) continue;
            const r = f.getBoundingClientRect();
            if (r.width <= 0 || r.height <= 0) continue;
            if (selected !== null || (\#(aliyun) && f.id !== 'alibaba-login-box') ||
                f.hasAttribute('sandbox') || f.hasAttribute('srcdoc') ||
                document.elementFromPoint(r.x + r.width / 2, r.y + r.height / 2) !== f) return '{}';
            selected = String(position);
          }
          return seen.size === widgets.length ? JSON.stringify({ selected }) : '{}';
        })()
        """#
    }

    /// OpenCLI dispatches by index. Recheck *inside* the selected document before
    /// evaluating the probe or the expression containing values, even if indices shifted.
    func guarded(_ script: String) throws -> String {
        let addresses = String(decoding: try JSONEncoder().encode([target.outer.description, target.receiver.description, widget]), as: UTF8.self)
        return #"""
        (() => {
          const [outer, receiver, address] = \#(addresses);
          if (location.origin !== receiver || window.origin !== location.origin ||
              location.href !== address || !isSecureContext || parent === window || parent !== top ||
              location.ancestorOrigins?.length !== 1 || location.ancestorOrigins[0] !== outer) {
            return '{"state":"wrong-frame"}';
          }
          return \#(script);
        })()
        """#
    }
}
