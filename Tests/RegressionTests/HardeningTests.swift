import XCTest
@testable import PassAgentCore

final class HardeningTests: XCTestCase {
    private let run = ["exec", "--reason", "读取测试变量用于核对权限", "--env", "T=op://Development/Deploy API/credential", "--"]

    func testTypedExecRejectsOTPByArbitraryLabelAndID() throws {
        for type in ["OTP", "TOTP", "ONE_TIME_PASSWORD", ""] {
            let box = try Sandbox()
            try box.setVault([Sandbox.item("demo", "Deploy API", vault: "Development", [
                Sandbox.field("credential", "synthetic-only", type)
            ])])
            let denied = try box.start(run + ["/usr/bin/touch", "started"]).finish()
            XCTAssertNotEqual(denied.status, 0)
            XCTAssertFalse(FileManager.default.fileExists(atPath: box.home.appendingPathComponent("started").path))
            XCTAssertFalse(denied.text.contains("synthetic-only"))
            XCTAssertEqual(box.calls.count, 1)
        }
    }

    func testEnvironmentDropsAmbient1PasswordAuthentication() throws {
        let box = try Sandbox()
        for key in ["OP_CONNECT_HOST", "OP_CONNECT_TOKEN", "OP_SESSION_TEST", "OP_SERVICE_ACCOUNT_TOKEN"] {
            box.environment[key] = "synthetic-only"
        }
        let result = try box.start(run + ["/bin/sh", "-c",
            #"test -n "$T" && test -z "$OP_CONNECT_HOST$OP_CONNECT_TOKEN$OP_SESSION_TEST$OP_SERVICE_ACCOUNT_TOKEN""#]).finish()
        XCTAssertEqual(result.status, 0)
    }

    func testPolicyChangeDuringReadPreventsDelivery() throws {
        let box = try Sandbox()
        try box.set("plan", "hold-allow")
        let command = try box.start(run + ["/usr/bin/touch", "started"])
        box.wait("模拟读取开始") { box.calls.count == 1 }
        try box.useServiceAccount("ci", vaults: ["Development"])
        try box.set("release", "")
        XCTAssertEqual(command.finish().status, 76)
        XCTAssertFalse(FileManager.default.fileExists(atPath: box.home.appendingPathComponent("started").path))
        XCTAssertEqual(box.calls.count, 1)
        XCTAssertEqual(box.records.first?.state, .stopped)
    }

    func testExpiredTaskWhileWaitingCancelsRead() throws {
        let box = try Sandbox()
        let task = try box.begin("--vault", "Development", "--program", "/usr/bin/true")
        let path = box.home.appendingPathComponent(".1passagent/tasks/" + task + ".json")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: path)) as? [String: Any])
        json["expiresAt"] = Date().addingTimeInterval(2).timeIntervalSince1970
        try JSONSerialization.data(withJSONObject: json).write(to: path)
        try box.set("plan", "hold-allow")
        let pending = try box.start(["exec", "--task", task, "--env", "T=op://Development/Deploy API/credential", "--", "/usr/bin/true"])
        XCTAssertEqual(pending.finish().status, 77)
        XCTAssertEqual(box.calls.count, 1)
        XCTAssertEqual(try box.record(task).stop?.cause, .timedOut)
    }

    func testNativeServiceBindingCannotBeOverriddenUnderVaultPolicy() throws {
        let box = try Sandbox()
        try box.useServiceAccount("ci", vaults: ["Development"])
        let file = try TaskStore(home: box.home.path).settings
        var settings = try Settings.load(file)
        settings.allowedVaults = ["Development"]
        try JSONEncoder().encode(settings).write(to: file)
        let result = try box.start(["exec", "--account", "different"] + Array(run.dropFirst()) + ["/usr/bin/true"]).finish()
        XCTAssertEqual(result.status, 76)
        XCTAssertTrue(box.calls.isEmpty)
        settings.otpVaults = ["Development"]
        settings.serviceAccounts[0].opWhyKeychain = true
        try JSONEncoder().encode(settings).write(to: file)
        XCTAssertThrowsError(try Settings.load(file))
    }

    func testNoUnknownOrMalformedFieldOrArgumentEcho() throws {
        let box = try Sandbox()
        for args in [["unrecognized-marker"], ["fill", "unrecognized-marker"], ["exec", "--unrecognized-marker"]] {
            let result = try box.start(args).finish()
            XCTAssertEqual(result.status, 64)
            XCTAssertFalse(result.text.contains("unrecognized-marker"))
        }
        XCTAssertThrowsError(try SecretReference(parts: ["Development", "Demo", "other?attribute=otp"]))
        XCTAssertTrue(box.calls.isEmpty)
    }

    func testIncompleteCreationReturnsUnknownWithoutRepeatingWrite() throws {
        let box = try Sandbox()
        try box.set("plan", "allow incomplete")
        let result = try box.run("create", "login", "--reason", "新建模拟条目用于验收", "--title", "Demo",
                                 "--vault", "工作", "--generate-password", "--username", "tester")
        XCTAssertEqual(result.status, 74)
        XCTAssertEqual(box.calls.filter { $0.arguments.prefix(2) == ["item", "create"] }.count, 1)
        XCTAssertFalse(box.item("Demo").isEmpty)
    }

    func testSecretCannotBecomeVisibleTextAndOTPCannotBeEdited() throws {
        let box = try Sandbox()
        try box.setVault([Sandbox.item("demo", "Demo", vault: "工作", [
            Sandbox.field("note", "synthetic"), Sandbox.field("factor", "synthetic", "OTP")
        ])])
        for field in ["note", "factor"] {
            let result = try box.run("edit", "--reason", "更新模拟字段用于验收", "--vault", "工作", "--item", "Demo",
                                     "--secret-field", field, "--secret-stdin", "--no-passkey", input: "synthetic-new")
            XCTAssertEqual(result.status, 76)
            XCTAssertFalse(result.text.contains("synthetic-new"))
        }
        XCTAssertFalse(box.calls.contains { $0.arguments.prefix(2) == ["item", "edit"] })
    }

    func testScopeRejectsDuplicateFieldsAfterDecoding() throws {
        let origin = try WebOrigin("https://shop.example.com")
        let job = Job.login(LoginJob(vault: "工作", item: "Demo", site: origin, page: "tab", fields: [.password, .password]))
        let decoded = try JSONDecoder().decode(Job.self, from: JSONEncoder().encode(job))
        XCTAssertThrowsError(try decoded.checkNames())
        let other = Job.login(LoginJob(vault: "工作", item: "Demo", site: origin, page: "tab", fields: [.otp]))
        XCTAssertThrowsError(try Scope(vaults: ["工作"], sites: [origin]).check(other))
    }

    func testRollbackRefusesUnexpectedVersion() throws {
        let box = try Sandbox()
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("scripts/install.sh")
        let base = box.home.appendingPathComponent(".local/share/1passagent")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        try "../unrelated".write(to: base.appendingPathComponent("previous"), atomically: true, encoding: .utf8)
        let result = try Sandbox.Running(box, [script.path, "--rollback"], input: nil, environment: box.environment,
                                         directory: nil, program: "/bin/sh").finish()
        XCTAssertEqual(result.status, 1)
        XCTAssertTrue(result.text.contains("回退版本号无效"))
    }
}
