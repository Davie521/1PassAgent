import Darwin
import XCTest
@testable import PassAgentCore

final class RecipientTests: XCTestCase {
    private let variable = "VALUE=op://Development/Deploy API/credential"

    private func fixture(_ home: URL, _ name: String, mode: Int = 0o700) throws -> URL {
        let file = home.appendingPathComponent(name)
        let contents = Data("#!/bin/sh\nexit 0\n".utf8)
        guard FileManager.default.createFile(atPath: file.path, contents: contents,
                                             attributes: [.posixPermissions: NSNumber(value: mode)]) else {
            throw Failure(.unavailable, "无法创建临时测试程序。")
        }
        return file
    }

    func testSnapshotSurvivesSerializationAndDetectsEdits() throws {
        let box = try Sandbox(), file = try fixture(box.home, "recipient")
        let pinned = try ProgramIdentity(path: file.path)
        let restored = try JSONDecoder().decode(ProgramIdentity.self, from: JSONEncoder().encode(pinned))
        try restored.verify(path: file.path)

        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("\n".utf8))
        try handle.close()
        XCTAssertThrowsError(try restored.verify(path: file.path))
    }

    func testRejectsWritableRecipientsAndEnvironmentPrinterAliases() throws {
        let box = try Sandbox()
        for mode in [0o770, 0o707] {
            let file = try fixture(box.home, "recipient-\(mode)", mode: mode)
            XCTAssertThrowsError(try ProgramIdentity(path: file.path))
        }
        let link = box.home.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/usr/bin/env")
        XCTAssertThrowsError(try ProgramRunner.locate(link.path, environment: [:], directory: box.home.path))
    }

    func testTaskRejectsChangedLinkBeforeReading() throws {
        let box = try Sandbox()
        let link = box.home.appendingPathComponent("recipient"), next = box.home.appendingPathComponent("next")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/usr/bin/true")
        let task = try box.begin("--vault", "Development", "--program", link.path)
        try FileManager.default.createSymbolicLink(atPath: next.path, withDestinationPath: "/usr/bin/false")
        XCTAssertEqual(rename(next.path, link.path), 0)
        let result = try box.run("exec", "--task", task, "--env", variable, "--", link.path)
        XCTAssertEqual(result.status, 76)
        XCTAssertTrue(box.calls.isEmpty)
    }

    func testReplacementDuringFakeApprovalPreventsLaunch() throws {
        let box = try Sandbox(), file = try fixture(box.home, "recipient")
        let next = try fixture(box.home, "next")
        try box.set("plan", "hold-allow")
        let command = try box.start(["exec", "--reason", "检查模拟授权等待期间程序变动", "--env", variable, "--", file.path])
        box.wait("模拟读取开始") { box.calls.count == 1 }
        XCTAssertEqual(rename(next.path, file.path), 0)
        try box.set("release", "")
        XCTAssertEqual(command.finish().status, 76)
        XCTAssertEqual(box.calls.count, 1)
    }

    func testRunnerRechecksIdentityImmediatelyBeforeSpawn() throws {
        let box = try Sandbox(), file = try fixture(box.home, "recipient")
        let snapshot = try ProgramIdentity(path: file.path)
        let next = try fixture(box.home, "next")
        XCTAssertEqual(rename(next.path, file.path), 0)
        var launched = false
        XCTAssertThrowsError(try ProgramRunner.run(file.path, name: file.path, arguments: [],
                                                  environment: [:], values: [:], identity: snapshot) {
            launched = true
        })
        XCTAssertFalse(launched)
    }
}
