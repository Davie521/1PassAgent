import XCTest
@testable import PassAgentCore

final class TypedReadAndCleanupTests: XCTestCase {
    private let vaultID = String(repeating: "a", count: 26)

    private func setUpMappedVault(_ box: Sandbox) throws {
        var item = box.item("Deploy API")
        item["vault"] = ["id": vaultID, "name": "Renamed"]
        var fields = try XCTUnwrap(item["fields"] as? [[String: Any]])
        fields.append(Sandbox.field("factor", "fixture-only", "OTP"))
        item["fields"] = fields
        try box.setVault([item])
        try box.useServiceAccount("ci", vaults: [vaultID])
        let file = try TaskStore(home: box.home.path).settings
        var settings = try Settings.load(file)
        settings.vaultIDs = ["Alias": vaultID]
        settings.allowedVaults = ["Alias"]
        try JSONEncoder().encode(settings).write(to: file)
    }

    func testTypedPlanPreservesOrderAndSeparatesIdentities() throws {
        let refs = try ["op://One/A/x", "op://Two/A/y", "op://One/B/x", "op://Same/A/z", "op://One/A/x"]
            .map(SecretReference.init)
        var checked: [String] = []
        let plan = ReadPlan(refs, requiresFieldTypes: true, resolveVault: { _ in self.vaultID }) { vault in
            checked.append(vault)
            return vault == "Two" ? .personal(account: nil) : .service("ci")
        }
        XCTAssertEqual(checked, ["One", "Two", "Same"])
        XCTAssertEqual(plan.uniqueCount, 4)
        XCTAssertEqual(plan.steps, [
            .item(.service("ci"), vault: vaultID, item: "A", [refs[0], refs[3]]),
            .item(.personal(account: nil), vault: vaultID, item: "A", [refs[1]]),
            .item(.service("ci"), vault: vaultID, item: "B", [refs[2]]),
        ])
    }

    func testAliasAndIDUseOneTypedReadWithOriginalReplyKeys() throws {
        let box = try Sandbox()
        try setUpMappedVault(box)
        let result = try box.run("exec", "--reason", "验证合并查询的字段交付", "--unattended",
                                 "--env", "A=op://Alias/Deploy API/credential",
                                 "--env", "B=op://\(vaultID)/Deploy API/username",
                                 "--env", "C=op://\(vaultID)/Deploy API/credential",
                                 "--", "/bin/sh", "-c", #"test -n "$A" && test -n "$B" && test "$A" = "$C" && test "$A" != "$B""#)
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(box.calls.map(\.service), ["ci"])
        XCTAssertEqual(box.calls.map(\.arguments), [["item", "get", "Deploy API", "--vault", vaultID, "--format", "json"]])
    }

    func testAliasMergePreservesScopeAndRejectsOTP() throws {
        let box = try Sandbox()
        try setUpMappedVault(box)
        let task = try box.begin("--vault", "Alias", "--program", "/usr/bin/true", "--unattended")
        let args = ["--env", "A=op://Alias/Deploy API/credential", "--env", "B=op://\(vaultID)/Deploy API/factor", "--", "/usr/bin/true"]
        let denied = try box.start(["exec", "--task", task] + args).finish()
        XCTAssertEqual(denied.status, 76)
        XCTAssertTrue(box.calls.isEmpty)
        let invalid = try box.start(["exec", "--reason", "验证按库编号查询仍核对字段类型", "--unattended"] + args).finish()
        XCTAssertEqual(invalid.status, 64)
        XCTAssertEqual(box.calls.map(\.service), ["ci"])
        XCTAssertTrue(box.cards.isEmpty)
    }

    private func cleanup(_ box: Sandbox, commit: Bool, outcome: String) throws -> Sandbox.Result {
        let args = ["edit", "--reason", "验证模拟改密的暂存清理", "--vault", "工作", "--item", "订单后台", "--no-passkey"]
        XCTAssertEqual(try box.start(args + ["--stage-password"]).finish().status, 0)
        let before = box.calls.count
        let preceding = commit ? 3 : 2
        try box.set("plan", Array(repeating: "allow", count: before + preceding).joined(separator: " ") + " " + outcome)
        let result = try box.start(args + [commit ? "--commit-password" : "--discard-password"]).finish()
        XCTAssertEqual(box.calls.count, before + preceding + 1, "清理请求不能重放")
        return result
    }

    func testPendingFieldLeftInReceiptIsNotSuccess() throws {
        for commit in [false, true] {
            let box = try Sandbox()
            let result = try cleanup(box, commit: commit, outcome: "ignore-delete")
            XCTAssertEqual(result.status, 74)
            XCTAssertTrue(result.errors.contains("回执仍有待启用字段"))
            XCTAssertEqual(result.errors.contains("新密码已经启用"), commit)
            XCTAssertTrue(box.value("pending-password", of: "订单后台") != nil)
            XCTAssertEqual(box.records.first?.state, .stopped)
        }
    }

    func testStandaloneDiscardWithLostReceiptReportsUnknown() throws {
        let box = try Sandbox()
        let result = try cleanup(box, commit: false, outcome: "late-fail")
        XCTAssertEqual(result.status, 74)
        XCTAssertTrue(result.errors.contains("待启用字段清理结果未知"))
        XCTAssertFalse(result.errors.contains("其他修改已经保存"))
        XCTAssertTrue(box.value("pending-password", of: "订单后台") == nil)
        XCTAssertTrue(box.records.first?.stop?.message.contains("清理结果未知") == true)
    }
}
