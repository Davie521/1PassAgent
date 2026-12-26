import XCTest
@testable import PassAgentCore

final class TeamTests: XCTestCase {
    private let program = "/usr/bin/true"
    private let token = "T=op://Development/Deploy API/credential"
    private let reason = "读取测试凭据，用于并发检查"

    private func team(_ box: Sandbox) throws -> String {
        try box.begin("--vault", "Development", "--program", program,
                      "--agent-thread", "chat-b", "--agent-thread", "chat-c")
    }

    private func read(_ id: String) -> [String] {
        ["exec", "--task", id, "--env", token, "--", program]
    }

    func testConcurrentThreadsUseOneTerminalAndOneRead() throws {
        let box = try Sandbox(), task = try team(box)
        try box.set("plan", "hold-allow allow")
        let agents = ["chat-a", "chat-b", "chat-c"]
        let pending = try (0..<12).map { try box.start(read(task), chat: agents[$0 % 3]) }
        try box.wait("所有参与者加入同一请求") { try box.record(task).tally.requestsMerged == 11 }
        try box.set("release", "")
        for call in pending { XCTAssertEqual(call.finish().status, 0) }
        XCTAssertEqual(box.calls.count, 1)
        XCTAssertEqual(box.cards.count, 1)
        XCTAssertEqual(try box.start(read(task), chat: "chat-c").finish().status, 0)
        XCTAssertEqual(box.calls.count, 2)
        XCTAssertEqual(Set(box.calls.map(\.terminal)).count, 1)
        XCTAssertNotEqual(box.calls.first?.terminal, "none")
        XCTAssertEqual(Set(box.calls.map(\.session)).count, 1)
        XCTAssertEqual(try box.run("task", "end", "--task", task).status, 0)
        box.wait("共享终端退出") { box.brokers(task).isEmpty }
        XCTAssertEqual(try box.start(read(task), chat: "chat-b").finish().status, 76)
    }

    func testDenialBlocksEveryParticipantEvenInANewTask() throws {
        let box = try Sandbox(), task = try team(box)
        try box.set("plan", "hold-deny allow")
        let first = try box.start(read(task), chat: "chat-b")
        let second = try box.start(read(task), chat: "chat-c")
        try box.wait("合并两次请求") { try box.record(task).tally.requestsMerged == 1 }
        try box.set("release", "")
        XCTAssertEqual(first.finish().status, 77)
        XCTAssertEqual(second.finish().status, 77)
        for chat in ["chat-a", "chat-b", "chat-c"] {
            XCTAssertEqual(try box.start(read(task), chat: chat).finish().status, 77)
            XCTAssertEqual(try box.run("exec", "--reason", reason, "--env", token, "--", program, chat: chat).status, 77)
        }
        XCTAssertEqual(box.calls.count, 1)
        XCTAssertEqual(try box.run("exec", "--reason", reason, "--env", token, "--", program, chat: "chat-other").status, 0)
    }

    func testScopeAndLifecycle() throws {
        let box = try Sandbox(), task = try team(box)
        XCTAssertTrue(try box.run("status", chat: "chat-b").output.contains(task))
        XCTAssertFalse(try box.run("status", chat: "outsider").output.contains(task))
        XCTAssertEqual(try box.start(read(task), chat: "outsider").finish().status, 76)
        XCTAssertEqual(try box.run("task", "stop", "--task", task, chat: "outsider").status, 76)
        XCTAssertEqual(try box.run("task", "end", "--task", task, chat: "chat-c").status, 76)
        XCTAssertEqual(try box.run("exec", "--task", task, "--env", token, "--", "/usr/bin/false", chat: "chat-b").status, 76)
        XCTAssertEqual(try box.run("exec", "--reason", reason, "--env", token, "--", program, chat: "chat-c").status, 76)
        XCTAssertEqual(try box.run("task", "stop", "--task", task, chat: "chat-b").status, 0)
        XCTAssertEqual(try box.start(read(task)).finish().status, 77)
        XCTAssertTrue(box.calls.isEmpty)
    }

    func testNoSharedWritesOrWildcardsOrPriorRefusalBypass() throws {
        let box = try Sandbox()
        let args = ["task", "begin", "--reason", reason, "--vault", "Development", "--program", program, "--agent-thread"]
        for extra in [["*"], ["chat-a"], ["chat-b", "--write"]] {
            XCTAssertEqual(try box.start(args + extra).finish().status, 64)
        }
        try box.set("plan", "deny")
        XCTAssertEqual(try box.run("exec", "--reason", reason, "--env", token, "--", program, chat: "chat-b").status, 77)
        XCTAssertEqual(try box.start(args + ["chat-b"]).finish().status, 77)
        XCTAssertEqual(box.calls.count, 1)
    }

    func testSimultaneousBeginsCannotCreateTwoTerminals() throws {
        let box = try Sandbox()
        let calls = try (0..<6).map { _ in
            try box.start(["task", "begin", "--reason", reason, "--vault", "Development",
                           "--program", program, "--agent-thread", "chat-b"])
        }
        XCTAssertEqual(calls.map { $0.finish().status }.sorted(), [0,76,76,76,76,76])
        XCTAssertEqual(box.records.count, 1)
    }

    func testTimeoutStopsOtherThreadsAndQueuedWork() throws {
        let box = try Sandbox(), task = try team(box)
        box.environment["ONEPASSAGENT_TEST_CALL_LIMIT"] = "1"
        try box.set("plan", "hang allow")
        let first = try box.start(read(task), chat: "chat-b")
        box.wait("首个请求开始") { box.calls.count == 1 }
        let queued = try box.start(["exec", "--task", task, "--env",
            "T=op://Development/Database/username", "--", program], chat: "chat-c")
        XCTAssertEqual(first.finish().status, 77)
        XCTAssertEqual(queued.finish().status, 77)
        XCTAssertEqual(try box.record(task).stop?.cause, .timedOut)
        XCTAssertEqual(try box.run("exec", "--reason", reason, "--env", token, "--", program).status, 77)
        XCTAssertEqual(box.calls.count, 1)
    }
}
