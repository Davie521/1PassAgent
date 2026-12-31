import CardLogic
import XCTest
@testable import PassAgentCore

final class RulesTests: XCTestCase {
    // MARK: Purpose and references

    func testPurpose() throws {
        XCTAssertEqual(try Purpose.validate(" 读取部署凭据，用于运行测试环境的构建检查 "), "读取部署凭据，用于运行测试环境的构建检查")
        XCTAssertNoThrow(try Purpose.validate(String(repeating: "测", count: 54)))
        for bad in [nil, "", "   ", "read the token", String(repeating: "测", count: 55), "第一行\n第二行", "反向\u{202E}文字",
                    "读取\u{7}令牌", "读取 ghp_0123456789abcdefghijkl 令牌"] {
            XCTAssertThrowsError(try Purpose.validate(bad), "\(bad ?? "nil")")
        }
    }

    func testReferences() throws {
        let plain = try SecretReference("op://dev/My Item/Section 1/api_key.v2")
        XCTAssertEqual(plain.section, "Section 1")
        XCTAssertEqual(plain.description, "op://dev/My Item/Section 1/api_key.v2")
        XCTAssertTrue(plain.isPlain)
        XCTAssertFalse(try SecretReference("op://工作/条目/密码").isPlain)
        XCTAssertFalse(try SecretReference("op://dev/a$HOME/b").isPlain, "CLI 会展开美元符号")
        for bad in ["dev/item/field", "op://dev/item", "op://a/b/c/d/e", "op:////x", "op://dev/item/code?attribute=otp",
                    "op://dev/--account/x", "op://dev/ item/x", "op://dev/it\nem/x"] {
            XCTAssertThrowsError(try SecretReference(bad), bad)
        }
    }

    func testReadPlanUsesTheFewestCalls() throws {
        let references = try ["op://dev/A/x", "op://dev/B/y", "op://dev/A/x", "op://bots/C/z", "op://工作/后台/密码", "op://工作/后台/恢复码",
                              "op://dev/D/口令", "op://dev/D/plain"].map(SecretReference.init)
        let plan = ReadPlan(references) { $0 == "bots" ? .service("ci") : .personal(account: nil) }
        XCTAssertEqual(plan.steps, [
            .batch(.personal(account: nil), [references[0], references[1]]),
            .batch(.service("ci"), [references[3]]),
            .item(.personal(account: nil), vault: "工作", item: "后台", [references[4], references[5]]),
            .item(.personal(account: nil), vault: "dev", item: "D", [references[6], references[7]]),
        ])
    }

    func testInjectBatchKeepsValuesByteForByte() throws {
        let references = try ["op://v/i/a", "op://v/i/b", "op://v/i/c"].map(SecretReference.init)
        let batch = InjectBatch(references)
        let template = String(decoding: batch.template, as: UTF8.self)
        let values = ["\u{FEFF}-----BEGIN-----\nabc\n-----END-----\n", "ends in a return\r", "\n\nFOO={{ op://v/i/a }}"]
        // Replace from the back, because a value may itself look like a reference.
        var output = template
        for (reference, value) in zip(references, values).reversed() {
            let range = output.range(of: "{{ \(reference) }}")!
            output.replaceSubrange(range, with: value)
        }
        XCTAssertEqual(batch.values(from: Data(output.utf8)), Dictionary(uniqueKeysWithValues: zip(references, values)))
        XCTAssertNil(batch.values(from: Data("garbage".utf8)))
        XCTAssertNil(batch.values(from: Data((output + "extra").utf8)))
        XCTAssertNil(InjectBatch(references).values(from: Data(output.utf8)), "标记每次不同")
    }

    // MARK: Project configuration

    func testProjectConfig() throws {
        let config = try ProjectConfig(toml: """
        # 注释
        default_provider = "team"
        [providers]
        team = { type = "1password", vault = "Development", account = "work" } # 行尾注释
        [providers.other]
        type = 'age'
        recipients = ["age1", "age2"]
        [secrets]
        TOKEN = { value = "Deploy API/credential" }
        PASSWORD = { provider = "team", value = "Database" }
        DEEP = { value = "Item/Section/field" }
        PLAIN = { default = "x" }
        AGE = { provider = "other", value = "abc" }
        [secrets.FULL]
        description = "转义 \\"引号\\" \\u4F60"
        value = "op://Other/Item/field"
        """)
        let selected = try config.select(["TOKEN", "PASSWORD", "DEEP", "FULL"])
        XCTAssertEqual(selected.references.mapValues(\.description), [
            "TOKEN": "op://Development/Deploy API/credential", "PASSWORD": "op://Development/Database/password",
            "DEEP": "op://Development/Item/Section/field", "FULL": "op://Other/Item/field",
        ])
        XCTAssertEqual(selected.account, "work")
        for name in ["PLAIN", "AGE", "MISSING"] { XCTAssertThrowsError(try config.select([name]), name) }
        XCTAssertEqual(config.names, ["AGE", "DEEP", "FULL", "PASSWORD", "PLAIN", "TOKEN"])
    }

    func testProjectConfigRefusesWhatItDoesNotUnderstand() throws {
        for bad in ["[secrets", "a = ", "a 1", "[[list]]", "a = \"\"\"x\"\"\"", "a = \"x", "a = 1\na = 2", "a = \"\\q\"", "a = { b = 1"] {
            XCTAssertThrowsError(try ProjectConfig(toml: bad), bad)
        }
        let token = try ProjectConfig(toml: "[providers.p]\ntype=\"1password\"\nvault=\"v\"\ntoken={ provider=\"x\", value=\"y\" }\n[secrets]\nA={ value=\"i/f\" }")
        XCTAssertThrowsError(try token.select(["A"])) { XCTAssertTrue(($0 as! Failure).message.contains("自带令牌")) }
        XCTAssertEqual(try ProjectConfig(toml: "[secrets]\r\nA = { value = \"op://v/i/f\" }\r\n").select(["A"]).references["A"]?.vault, "v")
    }

    // MARK: Origins

    func testOrigins() throws {
        XCTAssertEqual(try WebOrigin("https://Shop.Example.com/login?x=1").description, "https://shop.example.com")
        XCTAssertEqual(try WebOrigin("https://a.test:443"), try WebOrigin("https://a.test"))
        XCTAssertNotEqual(try WebOrigin("https://a.test:8443"), try WebOrigin("https://a.test"))
        XCTAssertEqual(try WebOrigin("shop.example.com/login", assumingHTTPS: true).description, "https://shop.example.com")
        XCTAssertEqual(try WebOrigin("http://localhost:8080").description, "http://localhost:8080")
        XCTAssertEqual(try WebOrigin("http://[::1]:8080").description, "http://[::1]:8080")
        for bad in ["shop.example.com", "http://shop.example.com", "https://", "https://user:pass@a.test", "ftp://a.test",
                    "https://例子.test", "https://аpple.com", "javascript:alert(1)", "https://a%2eb.test"] {
            XCTAssertThrowsError(try WebOrigin(bad), bad)
        }
    }

    func testPrivateHTTPOrigins() throws {
        for host in ["10.10.10.245", "172.16.0.1", "172.31.255.254", "192.168.1.1"] {
            let address = "http://\(host):8080"
            XCTAssertEqual(try WebOrigin(address).description, address)
        }
        XCTAssertNotEqual(try WebOrigin("http://10.10.10.245"), try WebOrigin("https://10.10.10.245"))
        XCTAssertNotEqual(try WebOrigin("http://10.10.10.245"), try WebOrigin("http://10.10.10.245:8080"))
        for host in ["8.8.8.8", "100.64.0.1", "172.15.0.1", "172.32.0.1", "192.169.1.1",
                     "10.10.10.256", "10.010.10.245", "10.10.245", "10.10.10.245.example.com"] {
            XCTAssertThrowsError(try WebOrigin("http://\(host)"), host)
        }
    }

    // MARK: Passwords

    func testPasswordRecipe() throws {
        let recipe = try PasswordRecipe(length: 12, symbols: "-_", avoidsLookalikes: true)
        var seen = Set<String>()
        for _ in 0..<500 {
            let password = recipe.generate()
            seen.insert(password)
            XCTAssertEqual(password.count, 12)
            XCTAssertTrue(password.contains(where: \.isLowercase) && password.contains(where: \.isUppercase) && password.contains(where: \.isNumber))
            XCTAssertTrue(password.contains { "-_".contains($0) })
            XCTAssertFalse(password.contains { "0O1lI".contains($0) })
        }
        XCTAssertEqual(seen.count, 500)
        XCTAssertTrue(try PasswordRecipe(symbols: "", digits: false, uppercase: false).generate().allSatisfy(\.isLowercase))
        for length in [7, 129] { XCTAssertThrowsError(try PasswordRecipe(length: length)) }
        for symbols in ["a", " ", "，", "1"] { XCTAssertThrowsError(try PasswordRecipe(symbols: symbols)) }
    }

    /// Chi-squared over the whole alphabet. The limit is far beyond what an unbiased generator reaches.
    func testPasswordCharactersAreEvenlySpread() throws {
        let recipe = try PasswordRecipe(length: 128, symbols: "", digits: false, uppercase: false)
        var counts: [Character: Int] = [:]
        for _ in 0..<800 { for character in recipe.generate() { counts[character, default: 0] += 1 } }
        let expected = Double(800 * 128) / 26
        let distance = counts.values.reduce(0) { $0 + pow(Double($1) - expected, 2) / expected }
        XCTAssertEqual(counts.count, 26)
        XCTAssertLessThan(distance, 80, "25 个自由度时，80 对应的概率约为千万分之一")
    }

    // MARK: Output masking

    private func mask(_ values: [String], _ text: String, chunk: Int) -> String {
        var masker = StreamMasker(values), output = Data(), rest = Data(text.utf8)
        while !rest.isEmpty {
            output += masker.push(Data(rest.prefix(chunk)))
            rest = Data(rest.dropFirst(chunk))
        }
        return String(decoding: output + masker.finish(), as: UTF8.self)
    }

    func testMaskingDoesNotDependOnChunks() {
        let text = "a=secret-value b=secret-valu c=密码在此 secret-value-long secretsecret-value end secret-val"
        for chunk in 1...text.utf8.count {
            XCTAssertEqual(mask(["secret-value", "密码在此", "secret-value-long"], text, chunk: chunk),
                           "a=[已隐藏] b=secret-valu c=[已隐藏] [已隐藏] secret[已隐藏] end secret-val", "每块 \(chunk) 字节")
        }
    }

    func testMaskingCoversCommonEncodings() {
        let value = "p@ss \"word\"/1"
        let base64 = Data(value.utf8).base64EncodedString()
        XCTAssertEqual(mask([value], #"\#(value) \#(base64) p%40ss%20%22word%22%2F1 {"k":"p@ss \"word\"\/1"}"#, chunk: 7),
                       #"[已隐藏] [已隐藏]== [已隐藏] {"k":"[已隐藏]"}"#)
        XCTAssertEqual(mask(["-----BEGIN KEY-----\nabcdefghij\n"], "log: abcdefghij", chunk: 5), "log: [已隐藏]")
        XCTAssertEqual(mask([""], "nothing", chunk: 3), "nothing")
    }

    /// What Python, Node and curl print. The expected texts were produced by those programs.
    func testMaskingCoversOtherEncoders() {
        let key = "{\n  \"type\": \"service_account\",\n  \"private_key\": \"-----BEGIN KEY-----\\nMIIE/abc+defghijk==\\n-----END KEY-----\\n\"\n}"
        let python = #"{"k": "{\n  \"type\": \"service_account\",\n  \"private_key\": \"-----BEGIN KEY-----\\nMIIE/abc+defghijk==\\n-----END KEY-----\\n\"\n}"}"#
        XCTAssertEqual(mask([key], python, chunk: 11), #"{"k": "[已隐藏]"}"#)
        XCTAssertEqual(mask([key], "key:\nMIIE/abc+defghijk==\nend", chunk: 4), "key:\n[已隐藏]\nend", "只打印其中的私钥")
        XCTAssertEqual(mask(["密码 a/b"], #"{"k": "\u5bc6\u7801 a/b"} q=%E5%AF%86%E7%A0%81+a%2Fb"#, chunk: 3), #"{"k": "[已隐藏]"} q=[已隐藏]"#)
        XCTAssertEqual(mask(["it's (new)!?"], "it's%20(new)!%3F", chunk: 5), "[已隐藏]", "浏览器的 encodeURIComponent")
        XCTAssertEqual(mask([">>>???~~~"], "Pj4-Pz8_fn5-", chunk: 5), "[已隐藏]", "网址安全的 Base64")
    }

    // MARK: CLI messages

    func testDiagnosisNeverRepeatsTheOriginalText() {
        let samples: [(String, Failure.Kind, StopCause)] = [
            ("[ERROR] authorization prompt dismissed, please try again", .stopped, .denied),
            ("[ERROR] authorization timeout", .stopped, .timedOut),
            ("[ERROR] authorization timed out", .stopped, .timedOut),
            ("connecting to desktop app timed out, make sure it is installed", .unavailable, .failed),
            ("No accounts configured for use with 1Password CLI.\n - Turn on the 1Password desktop app integration", .unavailable, .failed),
            ("\"X\" isn't an item in the \"Y\" vault", .conflict, .failed),
            ("More than one item matches \"X\"", .conflict, .failed),
            ("\"X\" isn't a field in the \"Y\" item", .conflict, .failed),
        ]
        for (text, kind, cause) in samples {
            let failure = JobRunner.diagnose(Data(text.utf8))
            XCTAssertEqual(failure?.kind, kind, text)
            XCTAssertEqual(failure?.cause, cause, text)
            XCTAssertFalse(failure?.message.contains("X") ?? true, text)
        }
        XCTAssertTrue(JobRunner.diagnose(Data("No accounts configured for use with 1Password CLI. Turn on the 1Password desktop app integration".utf8))!.message.contains("账户"))
        XCTAssertNil(JobRunner.diagnose(Data("context deadline exceeded".utf8)), "不认识的错误不能当作“没有写入”")
    }

    // MARK: Items

    private let item = Data(#"""
    {"id":"abc","title":"后台","version":3,"category":"LOGIN","futureKey":{"keep":true},
     "urls":[{"href":"shop.example.com"},{"href":"https://admin.example.com:8443/x"},{"href":"not a url"}],
     "sections":[{"id":"s1","label":"安全"}],
     "fields":[{"id":"username","type":"STRING","purpose":"USERNAME","label":"用户名","value":"ops"},
      {"id":"password","type":"CONCEALED","purpose":"PASSWORD","label":"密码","value":"old","entropy":12.5,"password_details":{"strength":"WEAK"}},
      {"id":"f1","type":"STRING","label":"备注","value":"甲","section":{"id":"s1","label":"安全"}},
      {"id":"f2","type":"STRING","label":"备注","value":"乙","section":{"id":"s2","label":"其他"}},
      {"id":"code","type":"OTP","label":"验证码","value":"otpauth://totp/x"},
      {"id":"hidden","type":"CONCEALED","label":"占位","value":"[use 'op item get abc --reveal' to reveal]"}]}
    """#.utf8)

    func testReadingItems() throws {
        let document = try ItemDocument(item)
        XCTAssertEqual(document.sites, [try WebOrigin("https://shop.example.com"), try WebOrigin("https://admin.example.com:8443")])
        XCTAssertEqual(try document.value(of: .username), "ops")
        XCTAssertEqual(try document.value(of: SecretReference("op://v/i/安全/备注")), "甲")
        XCTAssertEqual(try document.value(of: SecretReference("op://v/i/f2")), "乙")
        for (reference, reason) in [("op://v/i/备注", "多个"), ("op://v/i/没有", "没有"), ("op://v/i/验证码", "动态验证码"), ("op://v/i/占位", "没有返回")] {
            XCTAssertThrowsError(try document.value(of: SecretReference(reference)), reference) {
                XCTAssertTrue(($0 as! Failure).message.contains(reason), ($0 as! Failure).message)
            }
        }
        XCTAssertThrowsError(try document.value(of: .newPassword))
    }

    func testEditingKeepsEverythingElse() throws {
        let before = try ItemDocument(item)
        var document = before
        try document.setPassword("new")
        try document.set("备注", in: "安全", to: "丙", concealed: false, allowsNew: false)
        try document.set(ItemDocument.stagingField, in: ItemDocument.stagingSection, to: "next", concealed: true, allowsNew: true)
        XCTAssertThrowsError(try document.set("密码", in: nil, to: "x", concealed: false, allowsNew: false), "隐藏字段不能用普通方式修改")
        XCTAssertThrowsError(try document.set("新字段", in: nil, to: "x", concealed: false, allowsNew: false), "拼错名称时不新建")

        let after = try ItemDocument(document.encoded())
        XCTAssertEqual(try after.value(of: .password), "new")
        XCTAssertEqual(try after.value(of: .newPassword), "next")
        XCTAssertNotNil(after.root["futureKey"])
        XCTAssertTrue(after.keepsOtherFields(of: before, except: document.touched))
        XCTAssertTrue(after.has(document.touched, as: document))
        XCTAssertFalse(before.has(document.touched, as: document), "没有生效的修改要能看出来")
        XCTAssertFalse(after.keepsOtherFields(of: before, except: []))
        let password = (after.root["fields"] as! [[String: Any]])[1]
        XCTAssertNil(password["entropy"], "旧密码的强度信息不沿用")
    }

    func testAddressesAndDatesAreComparedByMeaning() throws {
        let saved = try ItemDocument(Data(#"{"id":"a","urls":[{"href":"https://shop.example.com/"}],"fields":[{"id":"d","type":"DATE","label":"日期","value":"1798761600"}]}"#.utf8))
        XCTAssertTrue(saved.leads(to: "https://shop.example.com"))
        XCTAssertFalse(saved.leads(to: "https://shop.example.com/login"))
        var wanted = saved
        try wanted.set("日期", in: nil, to: "2027-01-01", concealed: false, allowsNew: false)
        XCTAssertTrue(saved.has(wanted.touched, as: wanted), "日期换了格式不等于没有生效")
    }

    // MARK: Card

    func testCardAttachesOnlyToAClearPrompt() {
        let box = CGRect(x: 400, y: 300, width: 400, height: 170)
        var tracker = PromptTracker(initial: [10])
        XCTAssertEqual(tracker.look(at: [10: box]) { false }, .nothing, "原来就有的窗口不算")
        XCTAssertEqual(tracker.look(at: [11: box]) { false }, .prompt(box))
        XCTAssertEqual(tracker.look(at: [:]) { false }, .nothing)
        XCTAssertEqual(tracker.look(at: [12: box]) { false }, .nothing, "只认第一个新窗口")

        var crowded = PromptTracker(initial: [])
        XCTAssertEqual(crowded.look(at: [1: box, 2: box]) { false }, .unclear)
        XCTAssertEqual(crowded.look(at: [1: box]) { false }, .unclear, "归属不明后不再显示")
        var rivals = PromptTracker(initial: [])
        XCTAssertEqual(rivals.look(at: [1: box]) { true }, .unclear)
        var beside = PromptTracker(initial: [10])
        XCTAssertEqual(beside.look(at: [10: box, 11: box]) { false }, .unclear)
    }

    func testCardNeverCoversThePrompt() {
        let area = CGRect(x: 0, y: 0, width: 1280, height: 800), size = CGSize(width: 406, height: 220)
        for box in [CGRect(x: 400, y: 300, width: 400, height: 170), CGRect(x: 0, y: 0, width: 400, height: 170),
                    CGRect(x: 880, y: 630, width: 400, height: 170), CGRect(x: 20, y: 0, width: 420, height: 800)] {
            let card = placement(near: box, in: area, size: size)
            XCTAssertNotNil(card, "\(box)")
            XCTAssertTrue(card.map { area.contains($0) && !box.intersects($0) } ?? false, "\(box)")
        }
        XCTAssertNil(placement(near: area, in: area, size: size))
    }

    // MARK: Service accounts

    func testIdentityIsChosenOnceAndNeverFallsBack() throws {
        let settings = Settings(serviceAccounts: [.init(name: "ci", vaults: ["Robots", "vault-id"])])
        XCTAssertEqual(try settings.identity(for: "vault-id", in: Scope()), .service("ci"))
        XCTAssertEqual(try settings.identity(for: "robots", in: Scope()), .service("ci"), "换个大小写还是同一个保险库")
        XCTAssertEqual(try settings.identity(for: "Robots 2", in: Scope()), .personal(account: nil))
        XCTAssertEqual(try settings.identity(for: "Robots", in: Scope(account: "work")), .personal(account: "work"))
        XCTAssertThrowsError(try settings.identity(for: "Other", in: Scope(unattended: true)))
        let id = "abcdefghijklmnopqrstuvwx12"
        XCTAssertThrowsError(try settings.identity(for: id, in: Scope()), "编号可能就是 Robots，不能悄悄改用个人账户")
        XCTAssertEqual(try Settings().identity(for: id, in: Scope()), .personal(account: nil))
        XCTAssertEqual(try settings.identity(for: id, in: Scope(account: "work")), .personal(account: "work"))
        XCTAssertThrowsError(try settings.identity(for: "Robots", in: Scope(account: "work", unattended: true)))
    }

    /// In a UTF-8 environment the system's sh takes the first byte of a Chinese character for part of the name.
    func testScriptsSeparateVariablesFromChineseText() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for name in ["install.sh", "package.sh"] {
            let text = try String(contentsOf: root.appendingPathComponent("scripts/" + name), encoding: .utf8)
            for (index, line) in text.components(separatedBy: "\n").enumerated() {
                XCTAssertNil(line.range(of: #"\$[A-Za-z_][A-Za-z0-9_]*[^\x00-\x7F]"#, options: .regularExpression), "\(name) 第 \(index + 1) 行：\(line)")
            }
        }
    }
}
