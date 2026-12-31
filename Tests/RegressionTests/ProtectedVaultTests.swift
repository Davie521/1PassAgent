import XCTest
@testable import PassAgentCore

final class ProtectedVaultTests: XCTestCase {
    private let vaultID = String(repeating: "v", count: 26)
    private let firstID = String(repeating: "a", count: 26)

    private func entry(_ id: String, _ name: String) -> [String: Any] {
        var row = Sandbox.item(id, name, vault: "Work Important", [
            Sandbox.field("credential", "synthetic-protected", "CONCEALED")
        ])
        row["vault"] = ["name": "Work Important", "id": vaultID]
        return row
    }

    private func protectedVault(_ box: Sandbox) throws {
        let config = try TaskStore(home: box.home.path).settings
        var settings = Settings()
        settings.allowedVaults = ["Development"]
        settings.protectedVaults = ["Work Important"]
        try JSONEncoder().encode(settings).write(to: config)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: config.path)
        try box.setVault([entry(firstID, "Protected Login")])
    }

    private func protectedTask(_ box: Sandbox) throws -> String {
        try protectedVault(box)
        try box.setVault(box.vault + [entry(String(repeating: "b", count: 26), "Second Login")])
        return try box.begin("--vault", "Work Important", "--program", "/usr/bin/true")
    }

    private func read(_ task: String, item: String) -> [String] {
        ["exec", "--task", task, "--env", "TEST_VALUE=op://Work Important/\(item)/credential", "--", "/usr/bin/true"]
    }

    func testSameProtectedItemCanBeReadAgainInOneTask() throws {
        let box = try Sandbox(), task = try protectedTask(box)
        let args = read(task, item: "Protected Login")
        XCTAssertEqual(try box.start(args).finish().status, 0)
        XCTAssertEqual(try box.start(args).finish().status, 0)
        XCTAssertEqual(try box.record(task).tally.reads, 2)
        XCTAssertEqual(box.calls.last?.arguments[2], firstID)
        XCTAssertEqual(box.calls.last?.arguments[4], vaultID)
        XCTAssertEqual(Set(box.calls.map(\.terminal)).count, 1)
        XCTAssertTrue(box.calls.allSatisfy { $0.service.isEmpty && $0.environment.contains("OP_BIOMETRIC_UNLOCK_ENABLED") })
        XCTAssertEqual(try box.run("task", "end", "--task", task).status, 0)
    }

    func testReplacementWithSameTitleCannotReceiveProtectedGrant() throws {
        let box = try Sandbox(), task = try protectedTask(box)
        let args = read(task, item: "Protected Login")
        XCTAssertEqual(try box.start(args).finish().status, 0)
        try box.setVault([entry(String(repeating: "c", count: 26), "Protected Login")])
        XCTAssertEqual(try box.start(args).finish().status, 73)
        XCTAssertEqual(box.calls.last?.arguments[2], firstID)
        XCTAssertEqual(try box.record(task).state, .stopped)
    }

    func testRestartChecksDurableProtectedIdentityWithoutStoringTitleOrID() throws {
        let box = try Sandbox(), task = try protectedTask(box)
        let args = read(task, item: "Protected Login")
        XCTAssertEqual(try box.start(args).finish().status, 0)
        let record = try box.record(task)
        let bytes = String(decoding: try JSONEncoder().encode(record), as: UTF8.self)
        XCTAssertFalse(bytes.contains(firstID))
        XCTAssertFalse(bytes.contains("Protected Login"))
        let binding = ProtectedBinding(store: try TaskStore(home: box.home.path), record: record)
        XCTAssertFalse(binding.canCreate)
        XCTAssertThrowsError(try binding.readTarget())
        let replacement = entry(String(repeating: "c", count: 26), "Protected Login")
        XCTAssertThrowsError(try binding.confirm(ItemDocument(JSONSerialization.data(withJSONObject: replacement))))
        XCTAssertNil(binding.ids)
        XCTAssertEqual(try box.run("task", "end", "--task", task).status, 0)
    }

    func testIdleWorkerNeverOpensSameTitleReplacement() throws {
        let box = try Sandbox()
        box.environment["ONEPASSAGENT_TEST_IDLE_LIMIT"] = "0.2"
        let task = try protectedTask(box)
        let options = read(task, item: "Protected Login")
        XCTAssertEqual(try box.start(options).finish().status, 0)
        box.wait("原生任务终端已退出") { box.brokers(task).isEmpty }
        try box.setVault([entry(String(repeating: "c", count: 26), "Protected Login")])
        XCTAssertEqual(try box.start(options).finish().status, 76)
        XCTAssertEqual(try box.record(task).stop?.cause, .failed)
        XCTAssertEqual(try box.start(options).finish().status, 77)
        XCTAssertEqual(box.calls.count, 1)
    }

    func testNativeAuthorizationTimeoutIsNotClassifiedAsRefusal() throws {
        let box = try Sandbox(), task = try protectedTask(box)
        try box.set("plan", "auth-timeout allow")
        let options = read(task, item: "Protected Login")
        XCTAssertEqual(try box.start(options).finish().status, 77)
        XCTAssertEqual(try box.record(task).stop?.cause, .timedOut)
        XCTAssertEqual(try box.start(options).finish().status, 77)
        XCTAssertEqual(box.calls.count, 1)
    }

    func testProtectedTaskRejectsAnotherItemBeforeRead() throws {
        let box = try Sandbox(), task = try protectedTask(box)
        XCTAssertEqual(try box.start(read(task, item: "Protected Login")).finish().status, 0)
        XCTAssertEqual(try box.start(read(task, item: "Second Login")).finish().status, 76)
        XCTAssertEqual(box.calls.map { Array($0.arguments.prefix(3)) }, [["item", "get", "Protected Login"]])
        XCTAssertEqual(try box.record(task).tally.reads, 1)
        XCTAssertEqual(try box.run("task", "end", "--task", task).status, 0)
    }

    func testProtectedExecRequiresExactlyMatchingItemReferences() throws {
        let once = try Sandbox()
        try protectedVault(once)
        func oneOffPair(_ second: String) throws -> Int32 {
            try once.run("exec", "--reason", "模拟核对受保护的单次读取",
                         "--env", "FIRST=op://Work Important/Protected Login/credential",
                         "--env", "SECOND=op://Work Important/\(second)/credential",
                         "--", "/usr/bin/true").status
        }
        XCTAssertEqual(try oneOffPair("protected login"), 76)
        XCTAssertTrue(once.calls.isEmpty)
        XCTAssertEqual(try oneOffPair("Protected Login"), 0)
        XCTAssertEqual(once.calls.count, 1)
        let box = try Sandbox(), task = try protectedTask(box)
        func readPair(_ second: String) throws -> Int32 {
            try box.run("exec", "--task", task,
                        "--env", "FIRST=op://Work Important/Protected Login/credential",
                        "--env", "SECOND=op://Work Important/\(second)/credential",
                        "--", "/usr/bin/true").status
        }
        XCTAssertEqual(try readPair("protected login"), 76)
        XCTAssertTrue(box.calls.isEmpty)
        XCTAssertEqual(try box.record(task).tally.reads, 0)
        XCTAssertEqual(try readPair("Protected Login"), 0)
        XCTAssertEqual(box.calls.map { Array($0.arguments.prefix(3)) }, [["item", "get", "Protected Login"]])
        XCTAssertEqual(try box.record(task).tally.reads, 1)
        XCTAssertEqual(try box.run("task", "end", "--task", task).status, 0)
    }

    func testBrokerRevokesChangedOrUnreadablePolicyOnlyForTaskParticipants() throws {
        for alreadyRunning in [false, true] {
            for malformed in [false, true] {
                let label = "alreadyRunning=\(alreadyRunning), malformed=\(malformed)"
                let box = try Sandbox(), store = try TaskStore(home: box.home.path)
                try box.useServiceAccount("original", vaults: ["AI"])
                let task = try box.begin("--vault", "AI", "--program", "/usr/bin/true", "--unattended")
                let record = try store.load(task)
                let client = TaskClient(store: store, record: record, environment: box.environment)
                let reference = try SecretReference("op://AI/Demo/credential")
                let job = Job.values(ValuesJob(references: [reference], program: "/usr/bin/true"))
                let original = try Data(contentsOf: store.settings)
                let existing = alreadyRunning ? try Broker(store: store, id: task, environment: box.environment) : nil
                let checked = try client.checkedSettings()
                if malformed {
                    try Data("{".utf8).write(to: store.settings)
                    XCTAssertThrowsError(try Settings.load(store.settings), label)
                } else {
                    try box.useServiceAccount("replacement", vaults: ["AI"])
                    XCTAssertNotEqual(try Settings.load(store.settings), checked, label)
                }
                let broker = try existing ?? Broker(store: store, id: task, environment: box.environment)
                XCTAssertThrowsError(try broker.authorize(job, caller: Conversation.digest("CODEX_THREAD_ID=chat-b")), label) {
                    XCTAssertEqual(($0 as? Failure)?.exitCode, 76, label)
                }
                XCTAssertEqual(try store.load(task).state, .active, label)
                // A cold broker must remember its bad startup snapshot even after the file is restored.
                if !alreadyRunning { try original.write(to: store.settings) }
                XCTAssertThrowsError(try broker.authorize(job, caller: record.conversation), label) {
                    XCTAssertEqual(($0 as? Failure)?.exitCode, 76, label)
                }
                let stopped = try store.load(task)
                XCTAssertEqual(stopped.state, .stopped, label)
                XCTAssertEqual(stopped.stop?.cause, .failed, label)
                if alreadyRunning { try original.write(to: store.settings) }
                XCTAssertEqual(try Settings.load(store.settings), checked, label)
                XCTAssertEqual(try box.run("exec", "--task", task, "--env", "X=\(reference)",
                                           "--", "/usr/bin/true").status, 77, label)
                XCTAssertEqual(try store.load(task).tally.reads, 0, label)
                XCTAssertTrue(box.calls.isEmpty, label)
            }
        }
    }

    func testConcurrentFirstProtectedReadsBindExactlyOneItem() throws {
        let box = try Sandbox(), task = try protectedTask(box)
        let names = ["Protected Login", "Second Login"]
        let pending = try names.map { try box.start(read(task, item: $0)) }
        let statuses = pending.map { $0.finish().status }
        XCTAssertEqual(statuses.sorted(), [0, 76])
        let winner = try XCTUnwrap(statuses.firstIndex(of: 0))
        XCTAssertEqual(box.calls.map { Array($0.arguments.prefix(3)) }, [["item", "get", names[winner]]])
        XCTAssertEqual(try box.record(task).tally.reads, 1)
        XCTAssertEqual(try box.run("task", "end", "--task", task).status, 0)
    }

    func testNativeAuthorizationForProtectedCreationAndRead() throws {
        let write = try Sandbox()
        try protectedVault(write)
        XCTAssertEqual(try write.run("create", "api", "--vault", "Work Important", "--title", "New entry",
                                     "--generate-password", "--reason", "保存模拟条目用于验收").status, 0)
        XCTAssertEqual(write.calls.map { Array($0.arguments.prefix(2)) }, [["item", "create"]])
        XCTAssertTrue(write.calls[0].environment.contains("OP_BIOMETRIC_UNLOCK_ENABLED"))

        let args = ["exec", "--reason", "读取指定模拟条目用于验收",
                    "--env", "TEST_VALUE=op://Work Important/Protected Login/credential", "--", "/usr/bin/true"]
        let denied = try Sandbox()
        try protectedVault(denied)
        try denied.set("plan", "deny")
        XCTAssertEqual(try denied.start(args).finish().status, 77)
        XCTAssertEqual(denied.calls.count, 1)
        XCTAssertEqual(denied.calls.first?.service, "")
        XCTAssertEqual(denied.records.first?.stop?.cause, .denied)
        XCTAssertEqual(try denied.start(args).finish().status, 77)
        XCTAssertEqual(denied.calls.count, 1)

        let allowed = try Sandbox()
        try protectedVault(allowed)
        try allowed.set("card", "prompt")
        XCTAssertEqual(try allowed.start(args).finish().status, 0)
        XCTAssertEqual(allowed.calls.map { Array($0.arguments.prefix(2)) }, [["item", "get"]])
        XCTAssertTrue(allowed.calls[0].environment.contains("OP_BIOMETRIC_UNLOCK_ENABLED"))
        XCTAssertEqual(allowed.records.first?.tally.promptsSeen, 1)
        XCTAssertNil(allowed.records.first?.tally.biometricRequests)
    }

    func testProtectedVaultRejectsDirectoryUnattendedAndEdit() throws {
        let box = try Sandbox()
        try protectedVault(box)
        XCTAssertEqual(try box.run("audit", "--vault", "Work Important", "--reason", "模拟目录访问应被拒绝").status, 76)
        XCTAssertEqual(try box.run("edit", "--vault", "Work Important", "--item", "Protected Login",
                                   "--title", "Changed", "--reason", "模拟编辑操作应被拒绝").status, 76)
        XCTAssertEqual(try box.run("exec", "--unattended", "--reason", "模拟免交互读取应被拒绝",
                                   "--env", "TEST_VALUE=op://Work Important/Protected Login/credential",
                                   "--", "/usr/bin/true").status, 76)
        XCTAssertTrue(box.calls.isEmpty)
    }

    func testProtectedVaultCannotOverlapOrdinaryScope() throws {
        let box = try Sandbox()
        let path = try TaskStore(home: box.home.path).settings
        var policy = Settings()
        policy.allowedVaults = ["work important"]
        policy.protectedVaults = ["Work Important"]
        try JSONEncoder().encode(policy).write(to: path)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
        XCTAssertThrowsError(try Settings.load(path))
    }
}
