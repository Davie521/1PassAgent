import Darwin
import XCTest
@testable import PassAgentCore

/// Interruptions and hostile input around the twenty acceptance cases.
final class FailureTests: XCTestCase {
    private let token = "op://Development/Deploy API/credential"

    private func exec(_ box: Sandbox, _ extra: [String] = [], program: [String] = ["/usr/bin/true"]) -> [String] {
        ["exec", "--reason", "读取部署令牌，用于检查测试环境", "--env", "TOKEN=" + token] + extra + ["--"] + program
    }

    func testTimeoutStopsTheTaskAndTheCLI() throws {
        let box = try Sandbox()
        try box.set("plan", "hang")
        box.environment["ONEPASSAGENT_TEST_CALL_LIMIT"] = "0.5"
        XCTAssertEqual(try box.start(exec(box)).finish().status, 77)
        XCTAssertEqual(box.records.first?.stop?.cause, .timedOut)
        XCTAssertNotEqual(kill(box.calls[0].pid, 0), 0, "没有留下等待中的 CLI")
    }

    func testAQuestionFromTheCLIEndsTheCallAtOnce() throws {
        for (plan, expected) in [("ask-account", "还没有可用的账户"), ("ask-password", "手动输入主密码")] {
            let box = try Sandbox(), started = Date()
            try box.set("plan", plan)
            let result = try box.start(exec(box)).finish()
            XCTAssertEqual(result.status, 69, result.text)
            XCTAssertTrue(result.errors.contains(expected), result.errors)
            XCTAssertFalse(result.errors.contains("ops@example.com"), "不转述 CLI 的原文")
            XCTAssertLessThan(Date().timeIntervalSince(started), 10, "没有等到超时")
            box.wait("CLI 退出") { kill(box.calls[0].pid, 0) != 0 }
        }
    }

    func testLostCallerStopsTheTask() throws {
        let box = try Sandbox()
        try box.set("plan", "hold-allow")
        let task = try box.begin("--vault", "Development", "--program", "/usr/bin/true")
        let command = try box.start(["exec", "--task", task, "--env", "TOKEN=" + token, "--", "/usr/bin/true"])
        box.wait("读取开始") { box.calls.count == 1 }
        command.process.terminate()
        try box.wait("任务停止") { try box.record(task).state == .stopped }
        XCTAssertEqual(try box.record(task).stop?.cause, .disconnected)
        box.wait("CLI 退出") { kill(box.calls[0].pid, 0) != 0 }
        box.wait("任务进程退出") { box.brokers(task).isEmpty }
        _ = command.finish()
    }

    func testLostOrMalformedReplyAfterRequestStopsTaskWithoutRetry() throws {
        for malformed in [false, true] {
            let box = try Sandbox(), store = try TaskStore(home: box.home.path)
            let task = try box.begin("--vault", "Development", "--program", "/usr/bin/true")
            let args = ["exec", "--task", task, "--env", "TOKEN=" + token, "--", "/usr/bin/true"]
            let path = store.socketPath(task)
            let listener = try LocalSocket.listen(at: path)
            let inode = try XCTUnwrap(LocalSocket.inode(path))
            defer {
                listener.close()
                if LocalSocket.inode(path) == inode { unlink(path) }
            }
            let command = try box.start(args)
            defer { if command.process.isRunning { command.process.terminate() } }
            var ready = pollfd(fd: listener.raw, events: Int16(POLLIN), revents: 0)
            guard poll(&ready, 1, 5000) == 1, ready.revents & Int16(POLLIN) != 0 else {
                return XCTFail("模拟任务进程未收到连接")
            }
            let peer = try Descriptor.adopting(accept(listener.raw, nil, nil), "接受测试连接")
            defer { peer.close() }
            listener.close()
            var enabled: Int32 = 1
            XCTAssertEqual(setsockopt(peer.raw, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)), 0)
            try Frame.send(Broker.hello, to: peer.raw)
            let data = try XCTUnwrap(Frame.receive(from: peer.raw, within: 5))
            let request = try JSONDecoder().decode(Envelope.self, from: data)
            XCTAssertEqual(request.task, task)
            guard case .values? = request.job else { return XCTFail("没有收到读取请求") }
            if malformed { try Frame.send(Data("{".utf8), to: peer.raw) }
            peer.close()

            let result = command.finish()
            XCTAssertEqual(result.status, 74, result.errors)
            let record = try box.record(task)
            XCTAssertEqual(record.state, .stopped)
            XCTAssertEqual(record.stop?.cause, .disconnected)
            XCTAssertTrue(box.calls.isEmpty)
            guard record.state == .stopped else { continue }
            XCTAssertEqual(try box.start(args).finish().status, 77)
            XCTAssertTrue(box.calls.isEmpty)
        }
    }

    func testCommandsSurviveABrokerThatIsJustLeaving() throws {
        let box = try Sandbox()
        box.environment["ONEPASSAGENT_TEST_IDLE_LIMIT"] = "0.01"
        let task = try box.begin("--vault", "Development", "--program", "/usr/bin/true")
        for wave in 1...8 {
            let commands = try (0..<4).map { index in
                try box.start(["exec", "--task", task, "--env", "V=op://Development/Deploy API/" + ["credential", "username"][index % 2], "--", "/usr/bin/true"])
            }
            for command in commands {
                let result = command.finish()
                XCTAssertEqual(result.status, 0, "第 \(wave) 轮：\(result.text)")
            }
            usleep(UInt32.random(in: 0...90_000))
        }
        XCTAssertEqual(try box.record(task).state, .active)
        box.wait("空闲后没有任务进程") { box.brokers(task).isEmpty }
    }

    func testUserCanStopARunningTask() throws {
        let box = try Sandbox()
        try box.set("plan", "hold-allow")
        let task = try box.begin("--vault", "Development", "--program", "/usr/bin/true")
        let command = try box.start(["exec", "--task", task, "--env", "TOKEN=" + token, "--", "/usr/bin/true"])
        box.wait("读取开始") { box.calls.count == 1 }
        XCTAssertEqual(try box.run("task", "stop", "--task", task).status, 0)
        XCTAssertEqual(command.finish().status, 77)
        XCTAssertEqual(try box.record(task).stop?.cause, .cancelled)
        XCTAssertNotEqual(kill(box.calls[0].pid, 0), 0)
        XCTAssertEqual(try box.start(exec(box)).finish().status, 77, "同一对话里要先得到用户同意")
        XCTAssertEqual(box.calls.count, 1)
    }

    func testWriteWithoutAnAnswerIsReportedAsUnknown() throws {
        for (plan, limit) in [("allow hang", "0.5"), ("allow garbage", "5")] {
            let box = try Sandbox()
            try box.set("plan", plan)
            box.environment["ONEPASSAGENT_TEST_CALL_LIMIT"] = limit
            let create = ["create", "login", "--reason", "新建供应商登录，用于首次注册", "--vault", "工作", "--title", "供应商", "--generate-password"]
            let result = try box.start(create).finish()
            XCTAssertEqual(result.status, 74, "\(plan)：\(result.text)")
            XCTAssertTrue(result.errors.contains("核实"))
            XCTAssertEqual(try box.start(create).finish().status, 77, "不自动重做")
            XCTAssertEqual(box.calls.count, 2)
        }
    }

    func testALateWriteFailureIsReportedAsUnknown() throws {
        let box = try Sandbox()
        try box.set("plan", "allow late-fail")
        let create = ["create", "login", "--reason", "新建供应商登录，用于首次注册", "--vault", "工作", "--title", "供应商", "--generate-password"]
        XCTAssertEqual(try box.start(create).finish().status, 74, "条目其实已经保存，不能说没有写入")
        XCTAssertFalse(box.item("供应商").isEmpty)
        XCTAssertEqual(try box.start(create).finish().status, 77)

        try box.set("plan", "allow allow allow allow late-fail")
        let edit = try box.run("edit", "--reason", "更换后台密码，用于例行轮换", "--vault", "工作", "--item", "订单后台", "--replace-password", "--no-passkey")
        XCTAssertEqual(edit.status, 74, edit.text)
        XCTAssertNotEqual(box.value("password", of: "订单后台"), "shop-pass-7Kq2")
    }

    func testAnEditThatHasNoEffectIsNotReportedAsDone() throws {
        let box = try Sandbox()
        func edit(_ options: String...) throws -> Sandbox.Result {
            try box.start(["edit", "--reason", "更换后台密码，用于例行轮换", "--vault", "工作", "--item", "订单后台"] + options).finish()
        }
        XCTAssertEqual(try edit("--stage-password", "--no-passkey").status, 0)
        let pending = box.value("pending-password", of: "订单后台")
        try box.set("plan", Array(repeating: "allow", count: box.calls.count + 2).joined(separator: " ") + " ignore-input allow")
        let commit = try edit("--commit-password", "--no-passkey")
        XCTAssertEqual(commit.status, 74, commit.text)
        XCTAssertEqual(box.value("password", of: "订单后台"), "shop-pass-7Kq2")
        XCTAssertEqual(box.value("pending-password", of: "订单后台"), pending, "唯一的一份新密码没有被删掉")
    }

    func testFieldsKeepTheirSectionAndBracketsAreRefused() throws {
        let box = try Sandbox()
        func edit(_ options: String...) throws -> Sandbox.Result {
            try box.start(["edit", "--reason", "更新联系人，用于交接", "--vault", "工作", "--item", "订单后台"] + options).finish()
        }
        XCTAssertEqual(try edit("--field", "联系人=乙").status, 0)
        XCTAssertEqual(box.value("联系人", of: "订单后台"), "乙")
        XCTAssertTrue(box.calls.last!.arguments.contains("客服.联系人=乙"), "\(box.calls.last!.arguments)")
        XCTAssertEqual(try edit("--new-field", "--field", "备 注.一=a=b").status, 0)
        XCTAssertEqual(box.value("备 注.一", of: "订单后台"), "a=b", "点号和等号不改变含义")

        func odd(_ field: String) throws -> Int32 {
            try box.run("edit", "--reason", "更新服务器信息，用于续费", "--vault", "工作", "--item", "特殊条目", "--field", field).status
        }
        XCTAssertEqual(try odd("续费日期=2027-01-01"), 0, "日期保存后换了格式")
        XCTAssertEqual(try odd("端口=2222"), 64, "分区名里有方括号")
        XCTAssertEqual(try odd("区域=华南"), 64, "分区名以短横线开头")
        XCTAssertEqual(box.value("端口", of: "特殊条目"), "22")
        XCTAssertEqual(box.value("区域", of: "特殊条目"), "华东")

        let calls = box.calls.count, tasks = box.records.count
        for options in [["--new-field", "--section", "安全", "--field", "恢复码[text]=x"], ["--field", "联系人[delete]="], ["--section", "--archive", "--field", "联系人=x"],
                        ["--section", "a[b", "--field", "联系人=x"], ["--title", "-x"]] {
            XCTAssertEqual(try box.start(["edit", "--reason", "更新联系人，用于交接", "--vault", "工作", "--item", "订单后台"] + options).finish().status, 64, "\(options)")
        }
        XCTAssertEqual(try box.run("fill", "--session", "s", "--site", "https://a.test", "--check", "--account-selector", ".a", "--account-text", " ").status, 64)
        XCTAssertEqual(box.calls.count, calls)
        XCTAssertEqual(box.records.count, tasks, "被拒绝的命令不留下进行中的任务")
        XCTAssertEqual(box.value("恢复码", of: "订单后台"), "recovery-4411-7788")
    }

    func testARefusalAlsoCoversTasksThatWereAlreadyOpen() throws {
        let box = try Sandbox()
        try box.set("plan", "deny allow")
        let first = try box.begin("--vault", "Development", "--program", "/usr/bin/true")
        let second = try box.begin("--vault", "development", "--program", "/usr/bin/true")
        func read(_ task: String, _ reference: String) throws -> Int32 {
            try box.run("exec", "--task", task, "--env", "T=" + reference, "--", "/usr/bin/true").status
        }
        XCTAssertEqual(try read(first, token), 77)
        XCTAssertEqual(try read(second, token), 77, "不能换一个已开的任务重复同一请求")
        XCTAssertEqual(try read(second, token.lowercased()), 77, "换个大小写也不行")
        XCTAssertEqual(box.calls.count, 1)
        XCTAssertEqual(try read(second, "op://Development/Deploy API/username"), 77, "同一条目的其他字段也不行")
        XCTAssertEqual(try read(second, "op://Development/\(Sandbox.deployID)/credential"), 77, "改用条目编号也不行")
        XCTAssertEqual(try read(second, "op://Development/Database/username"), 0, "独立任务的其他条目不受影响")
    }

    func testARefusalEndsTheSamePromptInASiblingCommand() throws {
        let box = try Sandbox()
        try box.set("plan", "hold-deny hang")
        let first = try box.start(exec(box))
        box.wait("第一个请求开始") { box.calls.count == 1 }
        let second = try box.start(exec(box)), started = Date()
        box.wait("第二个请求开始") { box.calls.count == 2 }
        try box.set("release", "")
        let results = [first.finish(), second.finish()]
        XCTAssertEqual(results.map(\.status), [77, 77])
        XCTAssertLessThan(Date().timeIntervalSince(started), 8)
        box.wait("第二个 CLI 退出") { kill(box.calls[1].pid, 0) != 0 }

        // Both commands name the same stop, so agreeing once is enough.
        let named = results.map { $0.errors.firstMatch(of: #/--retry-approved (S-[0-9a-f]+)/#).map { String($0.1) } }
        XCTAssertNotNil(named[0])
        XCTAssertEqual(named[0], named[1])
        try box.set("plan", "allow")
        XCTAssertEqual(try box.start(exec(box, ["--retry-approved", named[0]!])).finish().status, 0)
    }

    func testAgreeingToOneStopDoesNotSettleAnother() throws {
        let box = try Sandbox()
        try box.set("plan", "deny allow")
        let first = try box.begin("--vault", "Development", "--program", "/usr/bin/true")
        let second = try box.begin("--vault", "Development", "--program", "/usr/bin/true")
        XCTAssertEqual(try box.run("exec", "--task", first, "--env", "T=" + token, "--", "/usr/bin/true").status, 77)
        XCTAssertEqual(try box.run("exec", "--task", second, "--env", "T=op://Development/Databse/password", "--", "/usr/bin/true").status, 73)
        let (refused, mistyped) = (try box.record(first).stop!.id, try box.record(second).stop!.id)
        XCTAssertEqual(try box.start(exec(box, ["--retry-approved", mistyped])).finish().status, 77, "同意更正拼写，不等于同意重试被拒的请求")
        XCTAssertEqual(box.calls.count, 2)
        XCTAssertEqual(try box.start(exec(box, ["--retry-approved", refused])).finish().status, 0)
    }

    func testASiblingNeverInterruptsAWriteInProgress() throws {
        let box = try Sandbox()
        try box.set("plan", "allow allow hold-allow allow allow deny")
        let edit = ["edit", "--reason", "更新后台标题，用于迁移", "--vault", "工作", "--item", "订单后台"]
        let write = try box.start(edit + ["--title", "新后台"])
        box.wait("写入开始") { box.calls.count == 3 }
        XCTAssertEqual(try box.start(edit + ["--field", "联系仁=乙"]).finish().status, 73, "字段名写错")
        XCTAssertEqual(try box.start(edit + ["--field", "联系人=乙"]).finish().status, 77, "更正后可以再试，这次用户拒绝")
        XCTAssertEqual(box.calls.count, 6)
        try box.set("release", "")
        let result = write.finish()
        XCTAssertEqual(result.status, 0, result.errors)
        XCTAssertFalse(box.item("新后台").isEmpty)
    }

    func testDiscardKeepsTheOtherChangesOfTheCommand() throws {
        let box = try Sandbox()
        func edit(_ options: [String], input: String? = nil) throws -> Sandbox.Result {
            try box.start(["edit", "--reason", "放弃新密码，用于恢复登录", "--vault", "工作", "--item", "订单后台"] + options, input: input).finish()
        }
        XCTAssertEqual(try edit(["--stage-password", "--no-passkey"]).status, 0)
        let result = try edit(["--discard-password", "--title", "旧后台", "--section", "安全", "--secret-field", "恢复码", "--secret-stdin", "--no-passkey"],
                              input: "recovery-9900-1122")
        XCTAssertEqual(result.status, 0, result.errors)
        XCTAssertEqual(box.value("恢复码", of: "旧后台"), "recovery-9900-1122")
        XCTAssertNil(box.value("pending-password", of: "旧后台"))
        XCTAssertEqual(box.value("password", of: "旧后台"), "shop-pass-7Kq2")
    }

    func testAHalfDoneEditSaysWhatWasSaved() throws {
        for (step, saved) in [("--discard-password", "其他修改已经保存"), ("--commit-password", "新密码已经启用")] {
            for (outcome, status) in [("fail", Int32(69)), ("deny", 77), ("late-fail", 74)] {
                let box = try Sandbox()
                func edit(_ options: String...) throws -> Sandbox.Result {
                    try box.start(["edit", "--reason", "更换后台密码，用于例行轮换", "--vault", "工作", "--item", "订单后台"] + options).finish()
                }
                XCTAssertEqual(try edit("--stage-password", "--no-passkey").status, 0)
                try box.set("plan", Array(repeating: "allow", count: box.calls.count + 3).joined(separator: " ") + " " + outcome)
                let result = try edit(step, "--username", "new@example.com", "--no-passkey")
                XCTAssertEqual(result.status, status, "\(step) \(outcome)：\(result.text)")
                XCTAssertTrue(result.errors.contains(saved), result.errors)
                XCTAssertTrue(box.records.first?.stop?.message.contains(saved) ?? false, "status 也要说明")
                XCTAssertEqual(box.value("username", of: "订单后台"), "new@example.com")
            }
        }
    }

    func testAServiceFailureIsNotAnsweredByThePersonalAccount() throws {
        let box = try Sandbox()
        try box.useServiceAccount("ci", vaults: ["Robots"])
        try box.set("service-plan", "fail")
        for vault in ["Robots", "robots", "ROBOTS"] {
            _ = try box.run("exec", "--reason", "读取机器人凭据，用于夜间检查", "--env", "T=op://\(vault)/CI/credential", "--", "/usr/bin/true")
        }
        XCTAssertEqual(box.calls.map(\.service), ["ci"], "换个大小写不会改用个人账户")
    }

    func testBrokersLeaveWhenTheirCommandNeverArrives() throws {
        let box = try Sandbox()
        box.environment["ONEPASSAGENT_TEST_ARRIVAL_LIMIT"] = "0.3"
        let store = try TaskStore(home: box.home.path), null = try Descriptor.null()
        // The first command died before the broker was ready, the second one right after.
        let gone = try Descriptor.pipe()
        gone.read.close()
        for ready in [gone.write, null] {
            let record = try store.create(reason: "测试", conversation: nil, scope: Scope(), isSingleUse: true)
            let broker = try spawn(Launch(
                path: Sandbox.products.appendingPathComponent("1passagent").path, arguments: ["__broker", record.id], environment: box.environment,
                descriptors: [0: null.raw, 1: null.raw, 2: null.raw, 3: ready.raw], newSession: true))
            var status: Int32?
            box.wait("任务进程自行退出") { status = reap(broker); return status != nil }
            XCTAssertEqual(status, 0)
            XCTAssertNil(try LocalSocket.connect(to: store.socketPath(record.id)))
        }
    }

    func testAllOutputArrivesHoweverSlowlyItIsRead() throws {
        let box = try Sandbox()
        let command = "\"$TOOL\" exec --reason 读取部署令牌，用于检查测试环境 --env 'T=\(token)' --"
        let slow = try box.shell("\(command) /usr/bin/seq 1 25000 | { sleep 2; wc -c; }")
        XCTAssertEqual(slow.output.trimmingCharacters(in: .whitespacesAndNewlines), "138894")
        let started = Date()
        let background = try box.shell("\(command) /bin/sh -c 'sleep 20 & echo 完成'")
        XCTAssertEqual(background.output, "完成\n")
        XCTAssertLessThan(Date().timeIntervalSince(started), 10, "不等后台进程")

        let filtered = try box.shell("\(command) /bin/bash -c 'exec > >(sleep 0.4; cat); /usr/bin/seq 1 300'")
        XCTAssertEqual(filtered.output.split(separator: "\n").count, 300, "经过过滤器、稍晚才到的输出也要收到")
        let closed = Date()
        XCTAssertEqual(try box.shell("\(command) /usr/bin/yes | /usr/bin/head -1").output, "y\n")
        XCTAssertLessThan(Date().timeIntervalSince(closed), 10, "没人再读时，程序随之结束")
    }

    func testCtrlCReachesTheProgramOnce() throws {
        for group in ["", "import os; os.setpgrp()"] {
            XCTAssertEqual(try interrupts(before: group), "count 1", group.isEmpty ? "同一进程组" : "程序自己的进程组")
        }
    }

    /// Presses Ctrl-C once in a terminal of its own and returns what the program counted.
    private func interrupts(before setup: String) throws -> String? {
        let python = "/usr/bin/python3"
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: python))
        let box = try Sandbox()
        let program = box.home.appendingPathComponent("count.py")
        try """
        import signal, time
        \(setup)
        count = 0
        def seen(*_):
            global count
            count += 1
        signal.signal(signal.SIGINT, seen)
        print("ready", flush=True)
        end = time.time() + 1.5
        while time.time() < end: time.sleep(0.05)
        print("count", count, flush=True)
        """.write(to: program, atomically: true, encoding: .utf8)
        let driver = """
        import os, pty, sys
        pid, terminal = pty.fork()
        if pid == 0: os.execv(sys.argv[1], sys.argv[1:])
        text, pressed = b"", False
        while True:
            try: block = os.read(terminal, 1000)
            except OSError: break
            if not block: break
            text += block
            if b"ready" in text and not pressed: os.write(terminal, b"\\x03"); pressed = True
        sys.stdout.write(text.decode())
        """
        let file = box.home.appendingPathComponent("driver.py")
        try driver.write(to: file, atomically: true, encoding: .utf8)
        let result = try box.shell("\(python) -I '\(file.path)' \"$TOOL\" exec --reason 读取部署令牌，用于检查测试环境 --env 'T=\(token)' -- \(python) -I '\(program.path)'")
        return result.output.firstMatch(of: #/count \d+/#).map { String($0.0) }
    }

    func testAFailedReadBlocksOnlyTheSameRequest() throws {
        let box = try Sandbox()
        func read(_ item: String) throws -> Int32 {
            try box.run("exec", "--reason", "读取部署令牌，用于检查测试环境", "--env", "TOKEN=op://Development/\(item)/credential", "--", "/usr/bin/true").status
        }
        XCTAssertEqual(try read("Deploy AP"), 73)
        XCTAssertEqual(try read("Deploy AP"), 77, "原样重试被拦住")
        XCTAssertEqual(box.calls.count, 1)
        XCTAssertEqual(try read("Deploy API"), 0, "更正名称后可以继续")
    }

    func testMissingAndEmptyFieldsNeverStartTheProgram() throws {
        for field in ["empty", "nothing"] {
            let box = try Sandbox(), marker = box.home.appendingPathComponent("started")
            let result = try box.run("exec", "--reason", "读取数据库密码，用于运行迁移", "--env", "PASSWORD=op://Development/Database/" + field,
                                     "--", "/usr/bin/touch", marker.path)
            XCTAssertEqual(result.status, 73, result.text)
            XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        }
    }

    func testChineseNamesAndSeveralFieldsOfOneItemNeedOneRead() throws {
        let box = try Sandbox()
        let result = try box.run(
            "exec", "--reason", "读取后台凭据，用于运行同步脚本", "--env", "CODE=op://工作/订单后台/安全/恢复码",
            "--env", "PASSWORD=op://工作/订单后台/password", "--", "/bin/sh", "-c", "echo ${#CODE} ${#PASSWORD}")
        XCTAssertEqual(result.output, "18 14\n", result.errors)
        XCTAssertEqual(box.calls.count, 1)
        XCTAssertEqual(box.calls[0].arguments.first, "item", "名称含中文时不用 CLI 不支持的引用")
    }

    func testMultilineValuesArriveIntactAndStayHidden() throws {
        let box = try Sandbox()
        let result = try box.run("exec", "--reason", "读取数据库密码，用于运行迁移", "--env", "PASSWORD=op://Development/Database/password",
                                 "--", "/bin/sh", "-c", #"echo "$PASSWORD" | wc -l; echo "$PASSWORD"; echo "$PASSWORD" >&2; exit 7"#)
        XCTAssertEqual(result.status, 7, "返回程序自己的退出码")
        XCTAssertEqual(result.output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }, ["2", "[已隐藏]"])
        XCTAssertEqual(result.errors, "[已隐藏]\n")
    }

    func testSecretsOnTheCommandLineAreRefused() throws {
        let box = try Sandbox()
        for arguments in [["create", "login", "--vault", "工作", "--title", "x", "--password", "abc"],
                          ["edit", "--reason", "修改备注", "--vault", "工作", "--item", "订单后台", "--field", "API Token=abc"],
                          ["exec", "--reason", "token: ghp_0123456789abcdefghijkl 用途", "--env", "T=" + token, "--", "/usr/bin/true"],
                          exec(box, program: ["/usr/bin/env"]), exec(box, ["--env", "DYLD_INSERT_LIBRARIES=" + token])] {
            XCTAssertEqual(try box.start(arguments).finish().status, 64, "\(arguments)")
        }
        XCTAssertEqual(box.calls.count, 0)
    }

    func testTheCLIGetsACleanEnvironment() throws {
        let box = try Sandbox()
        box.environment["OP_SERVICE_ACCOUNT_TOKEN"] = "ops_from_the_caller"
        box.environment["OP_SESSION_abc"] = "session"
        box.environment["AWS_SECRET_ACCESS_KEY"] = "unrelated"
        XCTAssertEqual(try box.start(exec(box)).finish().status, 0)
        let names = Set(box.calls[0].environment.filter { !$0.hasPrefix("ONEPASSAGENT_TEST_") && !$0.hasPrefix("__CF") })
        XCTAssertEqual(names, ["HOME", "PATH", "LANG", "OP_INJECT_NO_WARNING", "OP_CACHE"])
    }

    func testLongHomePaths() throws {
        let box = try Sandbox(folder: "/" + String(repeating: "很长的目录", count: 6))
        XCTAssertEqual(try box.start(exec(box)).finish().status, 0)
        XCTAssertEqual(box.calls.count, 1)
    }

    func testLoosePermissionsAreRefused() throws {
        let box = try Sandbox()
        XCTAssertEqual(try box.start(exec(box)).finish().status, 0)
        let root = box.home.appendingPathComponent(".1passagent").path
        chmod(root, 0o755)
        XCTAssertEqual(try box.start(exec(box)).finish().status, 69)
        chmod(root, 0o700)
        try "{}".write(toFile: root + "/config.json", atomically: true, encoding: .utf8)
        chmod(root + "/config.json", 0o644)
        XCTAssertEqual(try box.start(exec(box)).finish().status, 69)
        XCTAssertEqual(box.calls.count, 1)
    }

    func testStatusCountsAndDoctorStayOffline() throws {
        let box = try Sandbox()
        XCTAssertEqual(try box.start(exec(box, ["--env", "AGAIN=" + token])).finish().status, 0)
        let status = try box.run("status")
        XCTAssertTrue(status.output.contains("字段需求 2 个；同次合并 1 个；并发合并 0 次"), status.output)
        XCTAssertTrue(status.output.contains("读取 1 次，查目录 0 次，写入 0 次"))
        XCTAssertTrue(try box.run("status", chat: "chat-b").output.contains("没有任务"), "默认只看本对话")
        XCTAssertTrue(try box.run("doctor").output.contains("没有访问 1Password"))
        XCTAssertEqual(box.calls.count, 1)
    }

    /// Codex runs commands in a sandbox until the user agrees otherwise. The 1Password app is out of reach there,
    /// even with a sandbox that allows writing and networking.
    func testNothingStartsInsideAnAgentsSandbox() throws {
        let box = try Sandbox()
        let commands = [
            exec(box), ["task", "begin", "--reason", "读取测试凭据，用于回归测试", "--vault", "Development"],
            ["create", "login", "--reason", "新建测试登录，用于回归测试", "--vault", "工作", "--title", "新条目", "--generate-password"],
            ["edit", "--reason", "修改测试条目，用于回归测试", "--vault", "工作", "--item", "订单后台", "--title", "新名称"],
        ]
        for profile in [nil, "(version 1)(allow default)"] {
            for command in commands {
                let result = try box.runConfined(command, profile: profile)
                XCTAssertEqual(result.status, 69, "\(command[0])：\(result.text)")
                XCTAssertTrue(result.errors.contains("沙箱（sandbox）"), result.errors)
            }
        }
        XCTAssertTrue(box.calls.isEmpty)
        XCTAssertTrue(box.records.isEmpty, "没有留下任务或停止记录")
        XCTAssertEqual(try box.start(exec(box)).finish().status, 0, "在沙箱外照常运行")
    }

    func testASandboxIsNotMistakenForAnotherProblem() throws {
        let box = try Sandbox()
        let check = ["fill", "--session", "shop", "--site", "https://shop.example.com", "--check"]
        XCTAssertTrue(try box.runConfined(check).errors.contains("沙箱（sandbox）"), "不能说成浏览器服务没有运行")
        XCTAssertTrue(try box.runConfined(check, profile: "(version 1)(allow default)").errors.contains("没有运行"))
        XCTAssertTrue(try box.start(check).finish().errors.contains("没有运行"))

        let doctor = try box.runConfined(["doctor"])
        XCTAssertEqual(doctor.status, 1)
        XCTAssertTrue(doctor.output.contains("[有问题] 运行环境"), doctor.output)
        XCTAssertFalse(try box.run("doctor").output.contains("运行环境"))
    }

    func testStoppingFromInsideASandboxDoesNotPretendToWork() throws {
        let box = try Sandbox()
        let task = try box.begin("--vault", "Development")
        XCTAssertTrue(try box.runConfined(["status"]).output.contains(task), "查看进度不需要离开沙箱")
        // Codex opened in the home folder: the task file can be changed, but the waiting prompt is out of reach.
        XCTAssertEqual(try box.runConfined(["task", "stop", "--task", task], profile: "(version 1)(allow default)(deny network*)").status, 69)
        XCTAssertEqual(try box.record(task).state, .active)
        XCTAssertEqual(try box.run("task", "stop", "--task", task).status, 0)
        XCTAssertEqual(try box.record(task).state, .stopped)
    }

    func testMissingOrUnreadableServiceAccountTokens() throws {
        for (token, expected) in [(nil, "钥匙串里没有令牌"), ("unreadable", "钥匙串里有令牌，但读不出来")] {
            let box = try Sandbox()
            try box.useServiceAccount("ci", vaults: ["Robots"], hasToken: false)
            if let token { try box.set("tokens/ci", token) }
            let doctor = try box.run("doctor")
            XCTAssertTrue(doctor.output.contains(expected), doctor.output)
            let result = try box.run("exec", "--unattended", "--reason", "读取机器人令牌，用于回归测试",
                                     "--env", "T=op://Robots/CI/credential", "--", "/usr/bin/true")
            XCTAssertEqual(result.status, 69)
            XCTAssertTrue(result.errors.contains("钥匙串没有交出") && result.errors.contains("没有改用个人账户"), result.errors)
            XCTAssertTrue(box.calls.isEmpty, "CLI 没有启动")
        }
    }
}
