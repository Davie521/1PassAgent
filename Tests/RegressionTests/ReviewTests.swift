import XCTest
@testable import PassAgentCore

final class ReviewTests: XCTestCase {
    private let origin = "https://shop.example.com"
    private var login: [String] {
        ["fill", "--session", "shop", "--site", origin, "--vault", "工作", "--item", "订单后台", "--reason", "登录模拟商店以验证授权边界", "--json"]
    }

    private func site(_ box: Sandbox, _ html: String = Pages.login) -> FakeBrowser {
        let browser = FakeBrowser()
        browser.address = origin
        box.environment["ONEPASSAGENT_TEST_PORT"] = String(browser.port)
        browser.load(html)
        return browser
    }

    func testStopBeforeDelivery() throws {
        let box = try Sandbox(), browser = site(box)
        var stopped = false
        browser.beforeSessions = { count in
            guard count == 2, let task = box.records.first else { return }
            let result = try? box.run("task","stop","--task",task.id,"--json")
            stopped = result?.status == 0
            XCTAssertEqual(task.state, .active)
        }
        let result = try box.start(login).finish()
        XCTAssertTrue(stopped)
        XCTAssertEqual(result.status, 77)
        XCTAssertEqual(box.records.first?.state, .stopped)
        XCTAssertEqual(browser.read("document.querySelector('#pass').value.length > 0"), "false")
    }

    func testEndedCannotReportStopped() throws {
        let box = try Sandbox(), id = try box.begin("--vault", "工作", "--site", origin)
        XCTAssertEqual(try box.run("task", "end", "--task", id).status, 0)
        let stopped = try box.run("task", "stop", "--task", id, "--json")
        XCTAssertFalse(stopped.status == 0 && stopped.output.contains("stopped") && box.records.first?.state == .ended)
    }

    func testExplicitLoginCrossOriginRefusesBeforeRead() throws {
        let box = try Sandbox(), browser = site(box, Pages.login.replacingOccurrences(of: "/session", with: "https://sso.example.org/check"))
        let result = try box.start(login).finish()
        XCTAssertNotEqual(result.status, 0)
        XCTAssertEqual(box.calls.count, 0)
        XCTAssertEqual(browser.read("document.querySelector('#pass').value.length > 0"), "false")
        XCTAssertEqual(browser.read("window.submits"), "0")
    }

    func testAccountLabelWithPendingChallenge() throws {
        let box = try Sandbox(), browser = site(box)
        let args = ["fill","--session","shop","--site",origin,"--check","--account-selector","#who","--account-text","tester","--json"]
        for extra in ["", "readonly", "disabled", "value=filled", "type=number", "maxlength=1"] {
            browser.load("<span id=who>tester</span><input autocomplete=one-time-code \(extra)>")
            let check = try box.start(args).finish()
            XCTAssertEqual(check.status, 0)
            XCTAssertTrue(check.output.contains("challenge"))
            XCTAssertFalse(check.output.contains("signed-in"))
        }
        XCTAssertTrue(box.calls.isEmpty)
    }

    func testUnicodeMaskingPreservesByteVariants() {
        let a = "fixture-" + "\u{00e9}", b = "fixture-" + "e\u{0301}"
        XCTAssertEqual(a,b)
        XCTAssertNotEqual(Data(a.utf8),Data(b.utf8))
        for pair in [[a,b],[b,a]] {
            var stream = StreamMasker(pair)
            var output = Data()
            for byte in (a + " " + b).utf8 { output += stream.push(Data([byte])) }
            output += stream.finish()
            XCTAssertTrue(output == Data("[已隐藏] [已隐藏]".utf8))
        }
    }

    func testPolicyChangedBeforeFirstRead() throws {
        let box = try Sandbox()
        try box.useServiceAccount("first", vaults: ["Robots"])
        let id = try box.begin("--vault","Robots","--program","/usr/bin/true","--unattended")
        try box.useServiceAccount("second", vaults: ["Robots"])
        let result = try box.run("exec","--task",id,"--env","X=op://Robots/CI/credential","--","/usr/bin/true")
        XCTAssertEqual(result.status, 76)
        XCTAssertFalse(box.calls.contains { $0.service == "second" })
    }

    func testPolicyChangedAfterBrokerIdles() throws {
        let box = try Sandbox()
        box.environment["ONEPASSAGENT_TEST_IDLE_LIMIT"] = "0.2"
        try box.useServiceAccount("first", vaults: ["Robots"])
        let id = try box.begin("--vault","Robots","--program","/usr/bin/true","--unattended")
        let args = ["exec","--task",id,"--env","X=op://Robots/CI/credential","--","/usr/bin/true"]
        XCTAssertEqual(try box.start(args).finish().status, 0)
        box.wait("模拟 Broker 空闲退出") { box.brokers(id).isEmpty }
        try box.useServiceAccount("second", vaults: ["Robots"])
        XCTAssertEqual(try box.start(args).finish().status, 76)
        XCTAssertEqual(box.calls.count, 1)
    }

    func testNestedUnattendedStaysUnattended() throws {
        let box = try Sandbox()
        try box.useServiceAccount("ci", vaults: ["Robots"])
        let inner = "exec \"$TOOL\" exec --reason 验证嵌套任务身份 --env Y=op://Development/Database/username -- /usr/bin/true"
        let result = try box.run("exec","--unattended","--reason","核对模拟任务的服务身份","--env","X=op://Robots/CI/credential","--","/bin/sh","-c",inner)
        XCTAssertNotEqual(result.status,0)
        XCTAssertEqual(box.calls.count,1)
        XCTAssertTrue(box.cards.isEmpty)
    }

    func testServiceSelectionAlsoConstrainsNestedReads() throws {
        let box = try Sandbox()
        try box.useServiceAccount("ci", vaults: ["Robots"])
        let inner = "exec \"$TOOL\" exec --reason 核对嵌套身份 --env Y=op://Development/Database/username -- /usr/bin/true"
        let result = try box.run("exec", "--reason", "核对自动匹配的服务身份", "--env", "X=op://Robots/CI/credential",
                                 "--", "/bin/sh", "-c", inner)
        XCTAssertEqual(result.status, 76)
        XCTAssertEqual(box.calls.map(\.service), ["ci"])
        XCTAssertTrue(box.cards.isEmpty)
    }

    func testNestedCommandsCannotJoinPersonalTasksOrWrite() throws {
        let box = try Sandbox()
        let personal = try box.begin("--vault", "Development", "--program", "/usr/bin/true")
        box.environment["ONEPASSAGENT_UNATTENDED"] = "1"
        XCTAssertEqual(try box.run("exec", "--task", personal, "--env", "X=op://Development/Database/username",
                                   "--", "/usr/bin/true").status, 76)
        XCTAssertEqual(try box.run("create", "login", "--vault", "工作", "--title", "Synthetic",
                                   "--generate-password", "--reason", "核对免交互写入边界").status, 76)
        XCTAssertEqual(try box.run("link-account", "--json").status, 76)
        let id = try box.begin("--vault", "Development", "--program", "/usr/bin/true")
        XCTAssertTrue(try box.record(id).scope.unattended)
        XCTAssertTrue(box.calls.isEmpty)
        XCTAssertTrue(box.cards.isEmpty)
    }

    func testAliasCannotBeReboundWithinTask() throws {
        let box = try Sandbox()
        let a = String(repeating: "a", count: 26), b = String(repeating: "b", count: 26)
        try box.useServiceAccount("ci", vaults: [a, b])
        let file = try TaskStore(home: box.home.path).settings
        var settings = try Settings.load(file)
        settings.allowedVaults = ["Alias"]
        settings.vaultIDs = ["Alias": a]
        try JSONEncoder().encode(settings).write(to: file)
        let task = try box.begin("--vault", "Alias", "--unattended", "--program", "/usr/bin/true")
        settings.vaultIDs = ["Alias": b]
        try JSONEncoder().encode(settings).write(to: file)
        XCTAssertEqual(try box.run("exec", "--task", task, "--env", "X=op://Alias/CI/credential",
                                   "--", "/usr/bin/true").status, 76)
        XCTAssertTrue(box.calls.isEmpty)
    }

    func testConfigDirectoryChangeIsRefusedWithoutOpeningOp() throws {
        for key in ["OP_CONFIG_DIR", "XDG_CONFIG_HOME"] {
            let box = try Sandbox()
            box.environment[key] = box.home.appendingPathComponent("fixture-a").path
            let task = try box.begin("--vault", "Development", "--program", "/usr/bin/true")
            box.environment[key] = box.home.appendingPathComponent("fixture-b").path
            XCTAssertEqual(try box.run("exec", "--task", task, "--env", "X=op://Development/Database/username",
                                       "--", "/usr/bin/true").status, 76)
            XCTAssertTrue(box.calls.isEmpty)
        }
    }

    func testStoppedTaskCannotBeReportedAsEnded() throws {
        let box = try Sandbox(), id = try box.begin("--vault", "工作", "--site", origin)
        XCTAssertEqual(try box.run("task", "stop", "--task", id).status, 0)
        let stop = try XCTUnwrap(box.record(id).stop)
        XCTAssertEqual(try box.run("task", "end", "--task", id).status, 77)
        XCTAssertEqual(try box.record(id).stop, stop)
        XCTAssertEqual(try box.record(id).state, .stopped)
    }

    func testLegacyTaskInspectableButCannotDeliver() throws {
        let box = try Sandbox()
        let id = try box.begin("--vault", "Development", "--program", "/usr/bin/true")
        let file = box.home.appendingPathComponent(".1passagent/tasks/" + id + ".json")
        var data = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        data["settingsDigest"] = nil
        data["recipients"] = nil
        try JSONSerialization.data(withJSONObject: data).write(to: file)
        XCTAssertEqual(try box.run("status", "--task", id).status, 0)
        XCTAssertEqual(try box.run("exec", "--task", id, "--env", "X=op://Development/Database/username",
                                   "--", "/usr/bin/true").status, 76)
        XCTAssertTrue(box.calls.isEmpty)
        XCTAssertEqual(try box.run("task", "stop", "--task", id).status, 0)
    }

    func testCheckDoesNotRetainFormMarks() throws {
        let box = try Sandbox(), browser = site(box)
        for _ in 0..<3 { XCTAssertEqual(try box.start(login + ["--check"]).finish().status, 0) }
        XCTAssertEqual(browser.read("Object.getOwnPropertyNames(window).filter(k => k.startsWith('__1passagent_')).length"), "0")
        XCTAssertTrue(box.calls.isEmpty)
    }

    func testHistoryPruneKeepsCurrentRecordsAndDropsOnlyExpiredOnes() throws {
        let box = try Sandbox(), id = try box.begin("--vault", "工作", "--site", origin)
        XCTAssertEqual(try box.run("task", "end", "--task", id).status, 0)
        let file = box.home.appendingPathComponent(".1passagent/tasks/" + id + ".json")
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        old["expiresAt"] = Date().addingTimeInterval(-90000).timeIntervalSince1970
        try JSONSerialization.data(withJSONObject: old).write(to: file)
        let current = try box.begin("--vault", "工作", "--site", origin)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(try box.record(current).state, .active)
    }

    func testUnreadableActiveRecordCannotSilentlyPermitOverlap() throws {
        let box = try Sandbox()
        let id = try box.begin("--vault", "工作", "--site", origin, "--agent-thread", "chat-b")
        let file = box.home.appendingPathComponent(".1passagent/tasks/" + id + ".json")
        var data = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        data["scope"] = nil
        try JSONSerialization.data(withJSONObject: data).write(to: file)
        let result = try box.run("task", "begin", "--vault", "工作", "--site", origin, "--reason", "验证损坏记录阻止冲突任务")
        XCTAssertNotEqual(result.status, 0)
        XCTAssertTrue(box.calls.isEmpty)
    }

    func testLargeDirectoryReturnsSmallExplicitFailureFrame() throws {
        let bytes = try Frame.encodeReply(.audit([["site": String(repeating: "x", count: Frame.limit)]]))
        XCTAssertLessThan(bytes.count, Frame.limit)
        guard case .failed(let failure) = try JSONDecoder().decode(Reply.self, from: bytes) else {
            return XCTFail("应当返回容量错误")
        }
        XCTAssertEqual(failure.exitCode, 69)
        XCTAssertTrue(failure.message.contains("上限"))
    }

    func testCaptureDetectsTruncationAndDrainsOutput() throws {
        for blocks in [128, 129] {
            let result = try capture(Launch(path: "/bin/dd", arguments: ["if=/dev/zero", "bs=65536", "count=\(blocks)"],
                                            environment: [:]), input: nil, limit: 10, shouldStop: { false })
            XCTAssertEqual(result.end, .exited(0))
            XCTAssertEqual(result.output.count, 8 << 20)
            XCTAssertEqual(result.outputTruncated, blocks > 128)
        }
    }

    func testLateCleanupAcknowledgement() throws {
        let box = try Sandbox()
        let args = ["edit","--vault","工作","--item","订单后台","--no-passkey","--reason","验证模拟改密收尾状态"]
        XCTAssertEqual(try box.start(args + ["--stage-password"]).finish().status,0)
        try box.set("plan", Array(repeating: "allow", count: box.calls.count + 3).joined(separator:" ") + " late-fail")
        let result = try box.start(args + ["--commit-password"]).finish()
        XCTAssertEqual(result.status,74)
        XCTAssertTrue(box.value("pending-password",of:"订单后台") == nil)
        XCTAssertFalse(result.errors.contains("没有删掉"))
    }
}
