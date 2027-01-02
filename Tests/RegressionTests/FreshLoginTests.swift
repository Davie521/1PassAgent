import XCTest
@testable import PassAgentCore

final class FreshLoginTests: XCTestCase {
    private let site = "https://shop.example.com"
    private var args: [String] {
        ["fill", "--auto", "--unattended", "--reason", "模拟重新匹配移动后的账号",
         "--session", "shop", "--site", site, "--expected-username", "ops@example.com"]
    }

    private func prepare(_ vaults: [String], box: Sandbox, browser: FakeBrowser) throws {
        try box.useServiceAccount("fixture", vaults: vaults)
        let path = try TaskStore(home: box.home.path).settings
        var settings = try Settings.load(path)
        settings.allowedVaults = vaults
        settings.loginVaults = vaults
        settings.protectedVaults = ["Work Important"]
        try JSONEncoder().encode(settings).write(to: path)
        chmod(path.path, 0o600)
        try box.set("require-fresh", "")
        box.environment["OP_CACHE"] = "true"
        box.environment["ONEPASSAGENT_TEST_PORT"] = String(browser.port)
        browser.address = site
        browser.load(Pages.login, at: site)
    }

    private func entry(_ vault: String, _ id: String, user: String = "ops@example.com") -> [String: Any] {
        var row = Sandbox.login(id, "示例", url: site, password: "fresh-fixture")
        row["vault"] = ["name": vault, "id": "id-" + vault]
        var fields = row["fields"] as! [[String: Any]]
        fields[0]["value"] = user
        row["fields"] = fields
        return row
    }

    func testLookupAndFillFilterThreeSiteMatchesByExactAccountAcrossTwoVaults() throws {
        let box = try Sandbox(), browser = FakeBrowser()
        defer { browser.quit() }
        try prepare(["AI", "Work"], box: box, browser: browser)
        var elsewhere = entry("AI", "elsewhere")
        elsewhere["urls"] = [["href": "https://other.example.com"]]
        var similar = entry("AI", "similar", user: "xops@example.com")
        similar["title"] = "ops@example.com"
        try box.setVault([similar, entry("AI", "upper", user: "OPS@example.com"),
                          entry("Work", "selected"), entry("Work Important", "restricted"), elsewhere])
        let unfiltered = try box.start(Array(args.dropLast(2)) + ["--lookup-only"]).finish()
        XCTAssertTrue(unfiltered.text.contains("匹配 3 条"), unfiltered.errors)
        let filtered = try box.start(args + ["--lookup-only", "--json"]).finish()
        XCTAssertEqual(filtered.status, 0, filtered.errors)
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(filtered.output.utf8)) as? [String: Any])
        XCTAssertEqual(result["matches"] as? Int, 1)
        XCTAssertEqual(result["usernameFiltered"] as? Bool, true)
        XCTAssertEqual(result["reads"] as? Int, 0)
        XCTAssertFalse(filtered.text.contains("ops@"))
        XCTAssertFalse(filtered.text.contains("selected"))
        XCTAssertEqual(box.calls.count, 4)
        XCTAssertTrue(box.calls.allSatisfy { $0.arguments.starts(with: ["item", "list"]) })
        XCTAssertEqual(browser.read("document.querySelector('#pass').value.length"), "0")
        XCTAssertEqual(try box.start(args).finish().status, 0)
        XCTAssertEqual(box.calls.count, 7)
        XCTAssertEqual(box.calls.last?.arguments[2], "selected")
        XCTAssertEqual(box.calls.last?.arguments[4], "Work")
        XCTAssertFalse(box.calls.contains { $0.arguments.contains("Work Important") })
        XCTAssertEqual(browser.read("window.submits"), "0")
    }

    func testDuplicateOrAbsentAccountNeverOpensItems() throws {
        for count in [0, 2] {
            let box = try Sandbox(), browser = FakeBrowser()
            defer { browser.quit() }
            try prepare(["AI", "Work"], box: box, browser: browser)
            var rows = [entry("Work", "other", user: "another@example.com")]
            if count == 2 { rows += [entry("AI", "one"), entry("Work", "two")] }
            try box.setVault(rows)
            let lookup = try box.start(args + ["--lookup-only"]).finish()
            XCTAssertEqual(lookup.status, 0, lookup.errors)
            XCTAssertTrue(lookup.text.contains("匹配 \(count) 条"))
            XCTAssertEqual(try box.start(args).finish().status, 73)
            XCTAssertEqual(box.calls.count, 4)
            XCTAssertTrue(box.calls.allSatisfy { $0.arguments.starts(with: ["item", "list"]) })
        }
    }

    func testUnknownLoginSubtitleCannotMakeAnotherCandidateUnique() throws {
        let box = try Sandbox(), browser = FakeBrowser()
        defer { browser.quit() }
        try prepare(["AI", "Work"], box: box, browser: browser)
        var unknown = entry("Work", "unknown")
        unknown["additional_information"] = NSNull()
        try box.setVault([entry("AI", "known"), unknown])
        let result = try box.start(args + ["--lookup-only"]).finish()
        XCTAssertEqual(result.status, 73)
        XCTAssertTrue(result.errors.contains("无法确定匹配数"))
        XCTAssertEqual(try box.start(args).finish().status, 73)
        XCTAssertTrue(box.calls.allSatisfy { $0.arguments.starts(with: ["item", "list"]) })
        XCTAssertEqual(browser.read("document.querySelector('#pass').value.length"), "0")
    }

    func testNamedVaultOnlyAndRepeatedLookupTracksCurrentUsername() throws {
        let box = try Sandbox(), browser = FakeBrowser()
        defer { browser.quit() }
        try prepare(["AI", "Work"], box: box, browser: browser)
        let options = args + ["--lookup-only", "--vault", "Work"]
        for (account, count) in [("ops@example.com", 1), ("new@example.com", 0)] {
            try box.setVault([entry("AI", "same"), entry("Work", "target", user: account)])
            let result = try box.start(options).finish()
            XCTAssertTrue(result.text.contains("匹配 \(count) 条"), result.errors)
        }
        XCTAssertEqual(box.calls.map { $0.arguments[3] }, ["Work", "Work"])
    }

    func testMovedEntryResolvedFromLiveDirectoryOnly() throws {
        let box = try Sandbox(), browser = FakeBrowser()
        defer { browser.quit() }
        try prepare(["AI","Work","Share"], box: box, browser: browser)
        for vault in ["AI","Work","Share"] {
            try box.setVault([entry(vault, "fixture-" + vault)])
            browser.load(Pages.login, at: site)
            let start = box.calls.count
            let result = try box.start(args).finish()
            XCTAssertEqual(result.status, 0, result.errors)
            let calls = Array(box.calls.dropFirst(start))
            XCTAssertEqual(calls.count,4)
            XCTAssertEqual(calls.prefix(3).map { $0.arguments[3] }, ["AI","Work","Share"])
            XCTAssertEqual(calls.last?.arguments[2], "fixture-" + vault)
            XCTAssertEqual(calls.last?.arguments[4], vault)
        }
        try box.setVault([entry("Work Important","restricted")])
        browser.load(Pages.login, at: site)
        XCTAssertEqual(try box.start(args).finish().status, 73)
        XCTAssertEqual(box.calls.filter { $0.arguments.contains("get") }.count, 3)
        XCTAssertFalse(box.calls.contains { $0.arguments.contains("Work Important") })
        XCTAssertEqual(browser.read("document.querySelector('#pass').value.length"),"0")
    }

    func testVersionChangedAfterSearchDoesNotFill() throws {
        let box = try Sandbox(), browser = FakeBrowser()
        defer { browser.quit() }
        try prepare(["AI"], box: box, browser: browser)
        var row = entry("AI","fixture")
        try box.setVault([row])
        try box.set("service-plan","allow hold-allow")
        let call = try box.start(args)
        // The simulated browser needs its main run loop while the broker starts.
        let deadline = Date().addingTimeInterval(10)
        while box.calls.count < 2 && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertEqual(box.calls.count, 2)
        row["version"] = 4
        try box.setVault([row])
        try box.set("release","")
        let result = call.finish()
        XCTAssertEqual(result.status,65,result.errors)
        XCTAssertEqual(box.records.first?.state,.stopped)
        XCTAssertEqual(browser.read("document.querySelector('#pass').value.length"),"0")
    }

    func testStaleDirectoryAccountDoesNotOverrideRealFieldAndStopsReusableTask() throws {
        let box = try Sandbox(), browser = FakeBrowser()
        defer { browser.quit() }
        try prepare(["AI"],box:box,browser:browser)
        var stale = entry("AI","fixture")
        stale["additional_information"] = "different@example.com"
        try box.setVault([stale])
        let task = try box.begin("--vault","AI","--site",site,"--unattended")
        let result = try box.run("fill","--task",task,"--auto","--session","shop","--site",site,
                                 "--expected-username","different@example.com")
        XCTAssertEqual(result.status,65)
        XCTAssertEqual(try box.record(task).state,.stopped)
        XCTAssertEqual(browser.read("document.querySelector('#pass').value.length"),"0")
        XCTAssertEqual(box.calls.count,2)
    }

    func testTaskRechecksMovedLoginAcrossAuthorizedVaults() throws {
        let box = try Sandbox(), browser = FakeBrowser()
        defer { browser.quit() }
        try prepare(["AI", "Work", "Share"], box: box, browser: browser)
        let task = try box.begin("--unattended", "--vault", "Work", "--vault", "AI", "--site", site)
        let options = ["fill", "--auto", "--session", "shop", "--site", site, "--task", task]
        for vault in ["AI", "Work"] {
            try box.setVault([entry(vault, "current"), entry("Share", "unrelated")])
            browser.load(Pages.login, at: site)
            let result = try box.start(options).finish()
            XCTAssertEqual(result.status, 0, result.errors)
            let calls = Array(box.calls.suffix(3))
            XCTAssertEqual(calls.prefix(2).map { $0.arguments[3] }, ["AI", "Work"])
            XCTAssertEqual(calls.last?.arguments[4], vault)
        }
        XCTAssertEqual(try box.run("task", "end", "--task", task).status, 0)
    }

    func testSearchIsIntersectionAndUsesAuthorizedAliasOnce() throws {
        let id = String(repeating: "a", count: 26)
        var policy = Settings()
        policy.loginVaults = ["AI", "Work"]
        policy.vaultIDs = ["AI": id]
        XCTAssertEqual(try policy.loginSearch(in: Scope(vaults: ["Share", id, "AI"], unattended: true)), [id])
        XCTAssertThrowsError(try policy.loginSearch(in: Scope(vaults: ["Share", "Other"], unattended: true)))
        XCTAssertThrowsError(try policy.loginSearch(in: Scope(vaults: ["AI", "Work"])))
    }

    func testOnlyRealFillStopsTaskOnMissingOrAmbiguousMatch() throws {
        for count in [0, 2] {
            let box = try Sandbox(), browser = FakeBrowser()
            defer { browser.quit() }
            try prepare(["AI", "Work"], box: box, browser: browser)
            try box.setVault(count == 0 ? [] : [entry("AI", "one"), entry("Work", "two")])
            let task = try box.begin("--unattended", "--vault", "AI", "--vault", "Work", "--site", site)
            let options = ["fill", "--session", "shop", "--task", task, "--site", site, "--auto"]
            let lookup = try box.start(options + ["--lookup-only"]).finish()
            XCTAssertEqual(lookup.status, 0, lookup.errors)
            XCTAssertTrue(lookup.text.contains("匹配 \(count) 条"))
            XCTAssertEqual(try box.record(task).state, .active)
            XCTAssertEqual(try box.start(options).finish().status, 73)
            XCTAssertEqual(try box.record(task).state, .stopped)
            XCTAssertEqual(try box.start(options).finish().status, 77)
            XCTAssertEqual(box.calls.count, 4)
            XCTAssertEqual(try box.record(task).tally.reads, 0)
        }
    }

    func testPasswordOnlyChecksTheSelectedWebAccountBeforeReading() throws {
        for (control, matches) in [
            ("<input readonly autocomplete=username value='other@example.com'>", false),
            ("<input disabled type=email value='other@example.com'>", false),
            ("<input type=hidden name=username value='other@example.com'>", false),
            ("<input hidden autocomplete=username name=username value='other@example.com'>", false),
            ("<input name=elements type=hidden><input hidden name=username value='other@example.com'>", false),
            ("<input type=hidden name=login_hint value='other@example.com'>", false),
            ("<input type=hidden name=selectedUsername value=bob>", false),
            ("<input type=hidden name=用户名 value=bob>", false),
            ("<input type=hidden name=账户 value=bob>", false),
            ("<input type=hidden name=帐号 value=bob>", false),
            ("<input type=hidden name=电子邮件 value='other@example.com'>", false),
            ("<input type=hidden name=profileKey value=bob>", false),
            ("<input type=tel autocomplete=tel name=tel readonly value='5550100'>", false),
            ("<input readonly value='other@example.com'>", false),
            ("<input readonly value='ops@example.com'>", true),
            ("<input type=hidden name=csrf_token value=fixture><input name=username readonly value='ops@example.com'>", true),
            ("<select><option selected value='ops@example.com'>other@example.com</option></select>", false),
            ("<select name=username><option selected value=''>bob</option></select>", false),
            ("<select name=username><option selected label='bob' value='ops@example.com'>ops@example.com</option></select>", false),
            ("<label><input type=radio name=username value='' checked>bob</label>", false),
            ("<label><input type=radio name=username value='ops@example.com' checked>bob</label>", false),
            ("<label><input type=radio name=username value='ops@example.com' checked>ops@example.com</label>", true),
            ("<span id=n>bob</span><input type=radio name=username value='ops@example.com' aria-labelledby=n checked>", false),
            ("<span id=n>ops@example.com</span><input type=radio name=username value='ops@example.com' aria-labelledby=n checked>", true),
            ("<input type=checkbox name=username value='ops@example.com' aria-label=bob checked>", false),
            ("<input type=submit name=username value='ops@example.com' aria-label=bob title=bob>", false),
            ("<input type=submit name=username value='ops@example.com' title='ops@example.com'>", true),
            ("<select name=username><option selected aria-label=bob>ops@example.com</option></select>", false),
            ("<select name=username><option selected data-value=bob>ops@example.com</option></select>", false),
            ("<input type=radio checked name=username value='ops@example.com' data-value=bob>", false),
            ("<input name=username readonly value='ops@example.com' data-current-value=bob>", false),
            ("<button id=selectedUsername type=button data-value=bob>ops@example.com</button>", false),
            ("<button id=selectedUsername type=button data-value='ops@example.com'>ops@example.com</button>", true),
            ("<input readonly name=username value='ops@example.com' aria-labelledby='missing'>", false),
            ("<input type=hidden name=loginToken value=fixture><input name=username readonly value='ops@example.com'>", true),
            ("<input type=hidden name=loginRedirect value='/home'><input name=username readonly value='ops@example.com'>", true),
            ("<label for=pick>账号</label><select id=pick><option selected>other@example.com</option></select>", false),
            ("<select name=username multiple><option selected>ops@example.com</option><option selected>other@example.com</option></select>", false),
            ("<input type=radio name=account checked value='other@example.com'>", false),
            ("<input type=search name=username autocomplete=username readonly value='other@example.com'>", false),
            ("<input type=url autocomplete='section-main USERNAME' readonly value='other@example.com'>", false),
            ("<span id=who>账号</span><input type=search aria-labelledby=who value='other@example.com'>", false),
            ("<input type=search name=username autocomplete=username readonly value='ops@example.com'>", true),
            ("<input type=url name=username readonly value='ops@example.com'>", true),
            ("<input type=search name=q value='not an account'><input name=username readonly value='ops@example.com'>", true),
            ("<input style='display:none' name=username value='other@example.com'>", false),
            ("<input style='visibility:hidden' name=username value='other@example.com'>", false),
            ("<select name=username autocomplete=username><option selected>other@example.com</option></select>", false),
            ("<input name=username readonly value='ops@example.com'>", true),
            ("<select name=username autocomplete=username><option selected>ops@example.com</option></select>", true)
        ] {
            let box = try Sandbox(), browser = FakeBrowser()
            defer { browser.quit() }
            try prepare(["AI", "Work"], box: box, browser: browser)
            try box.setVault([entry("Work", "current")])
            browser.load("<form>\(control)<input type=password></form>", at: site)
            let result = try box.start(args + ["--fields", "password"]).finish()
            XCTAssertEqual(result.status, matches ? 0 : 65, control)
            XCTAssertEqual(browser.read("document.querySelector('[type=password]').value.length"),
                           matches ? "13" : "0", control)
            if matches {
                XCTAssertEqual(box.calls.filter { $0.arguments.contains("get") }.count, 1, control)
            } else {
                XCTAssertTrue(box.calls.isEmpty, control)
            }
        }
    }

    func testContactEmailCannotOverrideLoginNameWithOrWithoutExpectedUsername() throws {
        for (email, explicitTarget) in [
            ("other@example.com", true), ("other@example.com", false), ("ops@example.com", true)
        ] {
            let box = try Sandbox(), browser = FakeBrowser()
            defer { browser.quit() }
            try prepare(["AI", "Work"], box: box, browser: browser)
            var row = entry("Work", "current")
            var fields = try XCTUnwrap(row["fields"] as? [[String: Any]])
            fields.append(Sandbox.field("email", email, "EMAIL"))
            row["fields"] = fields
            try box.setVault([row])
            browser.load("<form><input type=email name=email><input type=password></form>", at: site)
            let options = explicitTarget ? args : Array(args.dropLast(2))
            let result = try box.start(options + ["--fields", "email,password"]).finish()
            let matches = email == "ops@example.com"
            let label = "email=\(email), explicitTarget=\(explicitTarget)"
            XCTAssertEqual(box.calls.filter { $0.arguments.contains("get") }.count, 1, label)
            XCTAssertEqual(result.status, matches ? 0 : 65, label)
            XCTAssertEqual(browser.read("document.querySelector('[type=email]').value"), matches ? email : "", label)
            XCTAssertEqual(browser.read("document.querySelector('[type=password]').value.length"),
                           matches ? "13" : "0", label)
        }
    }

    func testHiddenLoginNameAndMarkerMustAgreeWithTarget() throws {
        let box = try Sandbox(), browser = FakeBrowser()
        defer { browser.quit() }
        try prepare(["AI", "Work"], box: box, browser: browser)
        try box.setVault([entry("Work", "current", user: "alice")])
        let options = Array(args.dropLast(2)) + ["--fields", "password", "--expected-username", "alice",
                                                 "--account-selector", "#who"]
        for marker in ["bob", "alice"] {
            browser.load("<span id=who>bob</span><form><input type=password></form>", at: site)
            let result = try box.start(options + ["--account-text", marker]).finish()
            XCTAssertEqual(result.status, 65)
            XCTAssertTrue(box.calls.isEmpty)
            XCTAssertEqual(browser.read("document.querySelector('[type=password]').value.length"), "0")
        }
        browser.load("<span id=who>alice</span><form><input type=hidden name=selectedUsername value=alice><input type=password></form>", at: site)
        let result = try box.start(options + ["--account-text", "alice"]).finish()
        XCTAssertEqual(result.status, 0, result.errors)
        XCTAssertEqual(browser.read("document.querySelector('[type=password]').value.length"), "13")
    }

    func testRestoredServiceIdentityCannotReviveOldTask() throws {
        for explicit in [false, true] {
            let box = try Sandbox(), browser = FakeBrowser()
            defer { browser.quit() }
            try prepare(["AI"], box: box, browser: browser)
            try box.setVault([entry("AI", "current")])
            let task = try box.begin("--unattended", "--site", site, "--vault", "AI")
            let options = ["fill", "--task", task, "--auto", "--session", "shop", "--site", site]
                + (explicit ? ["--vault", "AI"] : [])
            let path = try TaskStore(home: box.home.path).settings
            let policy = try Settings.load(path)
            var changed = policy
            changed.serviceAccounts[0].name = "replacement"
            try JSONEncoder().encode(changed).write(to: path)
            XCTAssertEqual(try box.start(options, chat: "unrelated").finish().status, 76)
            XCTAssertEqual(try box.record(task).state, .active)
            XCTAssertEqual(try box.start(options).finish().status, 76)
            XCTAssertEqual(try box.record(task).stop?.cause, .failed)
            try JSONEncoder().encode(policy).write(to: path)
            XCTAssertEqual(try box.start(options).finish().status, 77)
            XCTAssertTrue(box.calls.isEmpty)
        }
    }

    func testExplicitHiddenMarkerOverridesMetadataExclusion() throws {
        for name in ["chosen", "loginToken"] {
            let box = try Sandbox(), browser = FakeBrowser()
            defer { browser.quit() }
            try prepare(["AI"], box: box, browser: browser)
            try box.setVault([entry("AI", "current")])
            let options = args + ["--fields", "password", "--account-selector", "#who",
                                  "--account-text", "ops@example.com"]
            browser.load("<form><input name='\(name)' id=who type=hidden value=bob><input type=password></form>", at: site)
            XCTAssertEqual(try box.start(options).finish().status, 65)
            XCTAssertTrue(box.calls.isEmpty)
            browser.load("""
            <form><input name="\(name)" id=who type=hidden value="ops@example.com">
            <input type=password onfocus="document.querySelector('#who').value='bob'"
              oninput="if (this.value) window.received=true"></form>
            """, at: site)
            XCTAssertEqual(try box.start(options).finish().status, 65)
            XCTAssertEqual(browser.read("!!window.received"), "false")
            XCTAssertEqual(box.records.first?.state, .stopped)
        }
    }

    func testInvalidConfigurationDuringLookupOrReadStopsTaskBeforeDelivery() throws {
        for stage in [1, 2] {
            let box = try Sandbox(), browser = FakeBrowser()
            defer { browser.quit() }
            try prepare(["AI"], box: box, browser: browser)
            try box.setVault([entry("AI", "current")])
            let task = try box.begin("--unattended", "--site", site, "--vault", "AI")
            let options = ["fill", "--task", task, "--auto", "--session", "shop", "--site", site]
            let path = try TaskStore(home: box.home.path).settings
            let original = try Data(contentsOf: path)
            try box.set("service-plan", stage == 1 ? "hold-allow" : "allow hold-allow")
            let run = try box.start(options)
            let deadline = Date().addingTimeInterval(10)
            while box.calls.count < stage && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
            XCTAssertEqual(box.calls.count, stage)
            if stage == 1 {
                var invalid = try Settings.load(path)
                invalid.serviceAccounts = []
                try JSONEncoder().encode(invalid).write(to: path)
            } else {
                try Data("{".utf8).write(to: path)
            }
            try box.set("release", "")
            let result = run.finish()
            XCTAssertEqual(result.status, 76, result.errors)
            XCTAssertEqual(try box.record(task).stop?.cause, .failed)
            XCTAssertEqual(browser.read("document.querySelector('#pass').value.length"), "0")
            try original.write(to: path)
            XCTAssertEqual(try box.start(options).finish().status, 77)
            XCTAssertEqual(box.calls.count, stage)
        }
    }

    func testExplicitMarkerRequiresOneConsistentSelectionEvenOutsideForm() throws {
        let box = try Sandbox(), browser = FakeBrowser()
        defer { browser.quit() }
        try prepare(["AI"], box: box, browser: browser)
        try box.setVault([entry("AI", "current")])
        let options = args + ["--fields", "password", "--account-selector", "#who",
                              "--account-text", "ops@example.com"]
        for outside in [
            "",
            "<select id=who><option selected value='ops@example.com'>bob</option></select>",
            "<select id=who><option selected value=''>bob</option></select>",
            "<x-user></x-user><script>document.querySelector('x-user').attachShadow({mode:'open'}).innerHTML='<span id=who>bob</span>'</script>"
        ] {
            browser.load(outside + "<form><input type=password></form>", at: site)
            XCTAssertEqual(try box.start(options).finish().status, 65)
            XCTAssertEqual(browser.read("document.querySelector('[type=password]').value.length"), "0")
            XCTAssertTrue(box.calls.isEmpty)
        }
        browser.load("""
        <select id=who><option selected>ops@example.com</option><option value="">bob</option></select>
        <form><input type=password onfocus="document.querySelector('#who').selectedIndex=1"
              oninput="if (this.value) window.received=true"></form>
        """, at: site)
        XCTAssertEqual(try box.start(options).finish().status, 65)
        XCTAssertEqual(browser.read("!!window.received"), "false")
        XCTAssertEqual(box.records.first?.state, .stopped)
    }

    func testPasswordOnlyRequiresPositiveIdentityIncludingDetachedControlsAndSubmitters() throws {
        for (outside, inside, matches) in [
            ("", "", false),
            ("<footer>ops@example.com</footer>", "", false),
            ("", "<input type=hidden name=username value='ops@example.com'>", false),
            ("<footer>ops@example.com</footer>", "<input type=hidden name=username value='ops@example.com'>", false),
            ("", "<input type=hidden name=loginToken value=fixture>", false),
            ("<select name=username autocomplete=username><option selected>bob</option></select>", "", false),
            ("<select name=username><option selected>ops@example.com</option></select>", "", true),
            ("<input name=username readonly value=bob>", "<input name=username readonly value='ops@example.com'>", false),
            ("<x-name></x-name><script>document.querySelector('x-name').attachShadow({mode:'open'}).innerHTML='<input readonly autocomplete=username value=bob>'</script>", "", false),
            ("<span data-account='bob'>bob</span>", "", false),
            ("<span class=who>ops@example.com</span>", "", true),
            ("", "<button type=submit name=username value=bob>以 bob 登录</button>", false),
            ("", "<input type=submit name=username value=bob>", false),
            ("", "<input readonly name=username value='ops@example.com'><button name=username value=bob>登录</button>", false)
        ] {
            let box = try Sandbox(), browser = FakeBrowser()
            defer { browser.quit() }
            try prepare(["AI"], box: box, browser: browser)
            try box.setVault([entry("AI","fixture")])
            browser.load(outside + "<form method=post><input type=password>" + inside + "</form>", at: site)
            let result = try box.start(args + ["--fields","password"]).finish()
            XCTAssertEqual(result.status, matches ? 0 : 65, outside + inside)
            XCTAssertEqual(box.calls.count, matches ? 2 : 0, outside + inside)
            XCTAssertEqual(browser.read("!!document.querySelector('[type=password]').value"), matches ? "true" : "false")
        }
    }

    func testPasswordOnlyCheckWithAuthentikLocaleSelector() throws {
        let box = try Sandbox(), browser = FakeBrowser()
        defer { browser.quit() }
        box.environment["ONEPASSAGENT_TEST_PORT"] = String(browser.port)
        browser.address = site
        let check = ["fill", "--check", "--site", site, "--session", "shop", "--profile", "work",
                     "--page", browser.tab, "--fields", "password", "--expected-username", "alice"]
        browser.load("""
        <ak-locale-select></ak-locale-select>
        <form><ak-form-static></ak-form-static><input type=password autocomplete=current-password></form>
        <script>
          document.querySelector('ak-locale-select').attachShadow({mode:'open'}).innerHTML =
            '<label for="locale-selector" aria-label="Select language"></label>' +
            '<select id="locale-selector" name="locale">' +
            '<option value="en">English</option><option selected value="zh-Hans">简体中文</option></select>';
          document.querySelector('ak-form-static').attachShadow({mode:'open'}).innerHTML =
            '<div class="username" aria-description="Username">alice</div>';
        </script>
        """, at: site)
        let picker = "document.querySelector('ak-locale-select').shadowRoot.querySelector('select')"
        XCTAssertEqual(browser.read("\(picker).value"), "zh-Hans")
        let result = try box.start(check).finish()
        XCTAssertEqual(result.status, 0, result.errors)
        XCTAssertTrue(result.output.contains("需要登录。找到的输入框：密码"))

        let explicit = check + ["--account-selector", "#locale-selector", "--account-text", "alice"]
        XCTAssertEqual(try box.start(explicit).finish().status, 65)
        _ = browser.read("\(picker).setAttribute('aria-label', 'Choose account')")
        XCTAssertEqual(try box.start(check).finish().status, 65)
        _ = browser.read("\(picker).removeAttribute('aria-label')")

        let marker = "document.querySelector('ak-form-static').shadowRoot.querySelector('.username')"
        _ = browser.read("\(marker).textContent = 'bob'")
        let mismatch = try box.start(check).finish()
        XCTAssertEqual(mismatch.status, 65)
        XCTAssertTrue(mismatch.errors.contains("登录表单的账号与目标不符"))

        _ = browser.read("\(marker).remove()")
        let missing = try box.start(check).finish()
        XCTAssertEqual(missing.status, 65)
        XCTAssertTrue(missing.errors.contains("没有可核实的预选账号"))
        XCTAssertTrue(box.calls.isEmpty)
        XCTAssertEqual(browser.read("document.querySelector('[type=password]').value.length"), "0")
    }

    func testDetachedAccountIsRecheckedOnPasswordFocus() throws {
        let box = try Sandbox(), browser = FakeBrowser()
        defer { browser.quit() }
        try prepare(["AI"], box: box, browser: browser)
        try box.setVault([entry("AI", "fixture")])
        browser.load("""
        <select id=pick autocomplete=username name=username><option selected>ops@example.com</option><option>bob</option></select>
        <form><input type=password onfocus="document.querySelector('#pick').selectedIndex=1"
          oninput="if (this.value) window.receivedValue=true"></form>
        """, at: site)
        let result = try box.start(args + ["--fields", "password"]).finish()
        XCTAssertEqual(result.status,65)
        XCTAssertEqual(box.calls.count,2)
        XCTAssertEqual(browser.read("!!window.receivedValue"), "false")
        XCTAssertEqual(box.records.first?.state,.stopped)
    }

    func testAccountButtonsAndTextMarkersRequireConsistentEvidence() throws {
        for (indicator, matches) in [
            ("<button name=username value='ops@example.com'>bob</button>", false),
            ("<button type=submit name=choice value=bob aria-label='已选账号 bob'>bob</button>", false),
            ("<button name=choice value=bob>bob</button>", false),
            ("<button type=button aria-label='已选账号 bob'>bob</button>", false),
            ("<div role=button aria-label='已选账号 bob'>bob</div>", false),
            ("<div role=status aria-label='当前账号'>bob</div>", false),
            ("<p>您正在登录 bob@example.com</p>", false),
            ("<p>您正在登录 bob</p>", false),
            ("<p>您正在登录 ops@example.com</p>", true),
            ("<div role=status aria-label='登录名'>bob</div>", false),
            ("<div role=status aria-label='登录名'>ops@example.com</div>", true),
            ("<p role=status>当前登录名：bob</p>", false),
            ("<p role=status>当前用户ID：bob</p>", false),
            ("<p role=status>Login name: bob</p>", false),
            ("<p role=status>登录名：ops@example.com</p>", true),
            ("<span id=mark>当前账号</span><div aria-labelledby=mark>bob</div>", false),
            ("<p>当前账号：bob</p>", false),
            ("<p role=status><strong>当前账号：</strong>bob@example.com</p>", false),
            ("<p role=status><strong>当前账号：</strong>ops@example.com</p>", true),
            ("<button type=submit><span>Continue as</span> bob@example.com</button>", false),
            ("<button type=submit>使用 bob@example.com 登录</button>", false),
            ("<button type=submit>使用 ops@example.com 登录</button>", true),
            ("<button type=submit>Sign in with bob</button>", false),
            ("<button type=submit>Sign in with ops@example.com</button>", true),
            ("<button type=submit><span>Continue as</span> ops@example.com</button>", true),
            ("<input type=submit value='Continue as bob@example.com'>", false),
            ("<input type=submit value='Continue as ops@example.com'>", true),
            ("<button type=button data-value=bob>Continue as ops@example.com</button>", false),
            ("<button type=button data-login=bob>Continue as ops@example.com</button>", false),
            ("<button type=button data-logon=bob>Continue as ops@example.com</button>", false),
            ("<button type=button data-current-login=bob>Continue as ops@example.com</button>", false),
            ("<button type=button data-login='ops@example.com'>Continue as ops@example.com</button>", true),
            ("<button type=submit value=bob>Continue as ops@example.com</button>", false),
            ("<button type=submit data-value='ops@example.com'>Continue as ops@example.com</button>", true),
            ("<button type=button title=bob>Continue as ops@example.com</button>", false),
            ("<button type=button><span>Continue as</span> <span data-value=bob>ops@example.com</span></button>", false),
            ("<div data-value=bob><strong>当前账号：</strong>ops@example.com</div>", false),
            ("<input type=submit value='Continue as ops@example.com' data-value=bob>", false),
            ("<p>当前账号：ops@example.com</p>", true),
            ("<div role=status aria-label='当前账号'>ops@example.com</div>", true),
            ("<div role=status aria-label='Current account'>ops@example.com</div>", true),
            ("<button type=submit name=choice value='ops@example.com' aria-label='已选账号 ops@example.com'>ops@example.com</button>", true),
            ("<button name=username value='ops@example.com'>ops@example.com</button>", true),
            ("<button type=button data-username='ops@example.com'>bob</button>", false),
            ("<button type=button data-username='ops@example.com' value=bob>ops@example.com</button>", false),
            ("<button type=button data-username='ops@example.com'>ops@example.com</button>", true),
            ("<div id=username>bob</div>", false),
            ("<output class=selected-user-name>bob</output>", false),
            ("<strong data-account='ops@example.com'>bob</strong>", false),
            ("<div class=current-account>ops@example.com</div>", true)
        ] {
            let box = try Sandbox(), browser = FakeBrowser()
            defer { browser.quit() }
            try prepare(["AI"], box: box, browser: browser)
            try box.setVault([entry("AI", "fixture")])
            browser.load("""
            <form><input type=hidden name=username value='ops@example.com'>\(indicator)<input type=password></form>
            """, at: site)
            let result = try box.start(args + ["--fields","password"]).finish()
            XCTAssertEqual(result.status, matches ? 0 : 65, indicator)
            XCTAssertEqual(box.calls.count, matches ? 2 : 0, indicator)
            XCTAssertEqual(browser.read("!!document.querySelector('[type=password]').value"), matches ? "true" : "false", indicator)
        }
    }

    func testAccountButtonCaptionChangeAfterReadPreventsPasswordDelivery() throws {
        let box = try Sandbox(), browser = FakeBrowser()
        defer { browser.quit() }
        try prepare(["AI"], box: box, browser: browser)
        try box.setVault([entry("AI", "fixture")])
        browser.load("""
        <form><button name=username value="ops@example.com">ops@example.com</button>
        <input type=password onfocus="document.querySelector('button').textContent='bob'"
          oninput="if (this.value) window.receivedValue=true"></form>
        """, at: site)
        let result = try box.start(args + ["--fields", "password"]).finish()
        XCTAssertEqual(result.status, 65)
        XCTAssertEqual(box.calls.count, 2)
        XCTAssertEqual(browser.read("!!window.receivedValue"), "false")
        XCTAssertEqual(box.records.first?.state, .stopped)
    }

    func testStatusChangeDuringFocusCannotBeHiddenByAnOldAccountField() throws {
        let box = try Sandbox(), browser = FakeBrowser()
        defer { browser.quit() }
        try prepare(["AI"], box: box, browser: browser)
        try box.setVault([entry("AI", "fixture")])
        browser.load("""
        <form><input type=hidden name=username value="ops@example.com">
        <div role=status aria-label="当前账号">ops@example.com</div>
        <input type=password onfocus="document.querySelector('[role=status]').textContent='bob'"
          oninput="if (this.value) window.receivedValue=true"></form>
        """, at: site)
        XCTAssertEqual(try box.start(args + ["--fields","password"]).finish().status, 65)
        XCTAssertEqual(box.calls.count, 2)
        XCTAssertEqual(browser.read("!!window.receivedValue"), "false")
        XCTAssertEqual(box.records.first?.state, .stopped)
    }

    func testSwitchRowOnlyVetoesConflictingVisibleUser() throws {
        for (row, matches) in [
            ("bob@example.org <button type=button>Switch account</button>", false),
            ("bob <button type=button>切换账号</button>", false),
            ("ops@example.com <button type=button>Switch account</button>", true),
            ("<span>bob@example.org</span> <a href='#'>Change account</a>", false),
            ("<p>您正在登录 bob@example.com</p>", false),
            ("<p>您正在登录 ops@example.com</p>", true)
        ] {
            let box = try Sandbox(), browser = FakeBrowser()
            defer { browser.quit() }
            try prepare(["AI"], box: box, browser: browser)
            try box.setVault([entry("AI", "current")])
            browser.load("<form><input readonly name=username value='ops@example.com'><div>\(row)</div><input type=password></form>", at:site)
            let result = try box.start(args + ["--fields","password"]).finish()
            XCTAssertEqual(result.status, matches ? 0 : 65, row)
            XCTAssertEqual(box.calls.count, matches ? 2 : 0, row)
            XCTAssertEqual(browser.read("!!document.querySelector('[type=password]').value"), matches ? "true" : "false")
        }
    }

    func testInlineAddressBoundariesOnlyVetoConflicts() throws {
        for (html, allowed) in [
            ("<h1>Welcome, bob@<wbr>example.com</h1>", false),
            ("<h1>Welcome, ops@<wbr>example.com</h1>", true),
            ("<h1>Welcome, <span>bob</span>@example.com</h1>", false),
            ("<button type=button>bob@<wbr>example.com</button>", false),
            ("<div><b>bob</b>@<span>example.com</span></div>", false),
            ("<span id=n>ops@example.com</span><span id=other>bob</span>", true)
        ] {
            let box = try Sandbox(), browser = FakeBrowser()
            defer { browser.quit() }
            try prepare(["AI"], box:box, browser:browser)
            try box.setVault([entry("AI","current")])
            browser.load("<form><input name=username readonly value='ops@example.com'>\(html)<input type=password></form>", at:site)
            let result = try box.start(args + ["--fields","password"]).finish()
            XCTAssertEqual(result.status, allowed ? 0 : 65, html)
            XCTAssertEqual(box.calls.count, allowed ? 2 : 0, html)
            XCTAssertEqual(browser.read("!!document.querySelector('[type=password]').value"), allowed ? "true" : "false")
        }
    }

    func testWordBreakAccountChangesDuringPasswordFocus() throws {
        let box = try Sandbox(), browser = FakeBrowser()
        defer { browser.quit() }
        try prepare(["AI"], box:box, browser:browser)
        try box.setVault([entry("AI","current")])
        browser.load("""
        <form><input name=username readonly value="ops@example.com"><h1>Welcome, ops@<wbr>example.com</h1>
        <input type=password onfocus="document.querySelector('h1').firstChild.textContent='Welcome, bob@'"
          oninput="if(this.value)window.received=true"></form>
        """, at:site)
        XCTAssertEqual(try box.start(args + ["--fields","password"]).finish().status, 65)
        XCTAssertEqual(box.calls.count, 2)
        XCTAssertEqual(browser.read("!!window.received"), "false")
        XCTAssertEqual(box.records.first?.state,.stopped)
    }

    func testPlainAccountBesideSwitchOrInSessionStatus() throws {
        for (row, allowed) in [
            ("bob <button type=button>切换账号</button>", false),
            ("alice <button type=button>切换账号</button>", true),
            ("<span>bob</span><button type=button>Switch account</button>", false),
            ("<p role=status>Authenticated as bob</p>", false),
            ("<p role=status>Connected as bob</p>", false),
            ("<p role=status>Authenticated as alice</p>", true),
            ("<p role=status>Connected as alice</p>", true)
        ] {
            let box = try Sandbox(), browser = FakeBrowser()
            defer { browser.quit() }
            try prepare(["AI"], box:box, browser:browser)
            try box.setVault([entry("AI", "current", user:"alice")])
            browser.load("<form><input readonly name=username value=alice>\(row)<input type=password></form>", at:site)
            let result = try box.start(Array(args.dropLast()) + ["alice","--fields","password"]).finish()
            XCTAssertEqual(result.status, allowed ? 0 : 65, row)
            XCTAssertEqual(box.calls.count, allowed ? 2 : 0, row)
            XCTAssertEqual(browser.read("!!document.querySelector('[type=password]').value"), allowed ? "true" : "false")
        }
    }

    func testNativeSwitchAndStatusRecheckedOnFocus() throws {
        for (row, change) in [
            ("alice <button type=button>切换账号</button>", "document.querySelector('button').previousSibling.textContent='bob '"),
            ("<p role=status>Authenticated as alice</p>", "document.querySelector('p').textContent='Authenticated as bob'")
        ] {
            let box = try Sandbox(), browser = FakeBrowser()
            defer { browser.quit() }
            try prepare(["AI"], box:box, browser:browser)
            try box.setVault([entry("AI", "current", user:"alice")])
            browser.load("""
            <form><input readonly name=username value=alice>\(row)
            <input type=password onfocus="\(change)" oninput="if(this.value)window.received=true"></form>
            """, at:site)
            let result = try box.start(Array(args.dropLast()) + ["alice","--fields","password"]).finish()
            XCTAssertEqual(result.status, 65, row)
            XCTAssertEqual(box.calls.count, 2)
            XCTAssertEqual(browser.read("!!window.received"), "false")
            XCTAssertEqual(box.records.first?.state,.stopped)
        }
    }

    func testBareLoginTextChangeDuringFocusStopsBeforePassword() throws {
        for row in ["ops@example.com <button type=button>Switch account</button>", "您正在登录 ops@example.com"] {
            let box = try Sandbox(), browser = FakeBrowser()
            defer { browser.quit() }
            try prepare(["AI"], box:box, browser:browser)
            try box.setVault([entry("AI","current")])
            browser.load("""
            <form><input readonly name=username value="ops@example.com"><div id=line>\(row)</div>
            <input type=password onfocus="document.querySelector('#line').firstChild.textContent='bob@example.org '"
              oninput="if(this.value)window.received=true"></form>
            """, at:site)
            let result = try box.start(args + ["--fields","password"]).finish()
            XCTAssertEqual(result.status,65)
            XCTAssertEqual(box.calls.count,2)
            XCTAssertEqual(browser.read("!!window.received"),"false")
            XCTAssertEqual(box.records.first?.state,.stopped)
        }
    }

    func testNestedDeclarationIsRecheckedOnFocus() throws {
        let box = try Sandbox(), browser = FakeBrowser()
        defer { browser.quit() }
        try prepare(["AI"], box: box, browser: browser)
        try box.setVault([entry("AI", "fixture")])
        browser.load("""
        <form><input type=hidden name=username value="ops@example.com">
        <p role=status><strong>当前账号：</strong>ops@example.com</p>
        <input type=password onfocus="document.querySelector('p').lastChild.textContent='bob'"
          oninput="if (this.value) window.receivedValue=true"></form>
        """, at: site)
        XCTAssertEqual(try box.start(args + ["--fields","password"]).finish().status, 65)
        XCTAssertEqual(box.calls.count, 2)
        XCTAssertEqual(browser.read("!!window.receivedValue"), "false")
        XCTAssertEqual(box.records.first?.state, .stopped)
    }

    func testPasswordHintsCanVetoButCannotEstablishIdentity() throws {
        for (attr, matches) in [
            ("aria-label='当前账号：bob'", false), ("aria-describedby=hint", false),
            ("aria-placeholder='当前登录名：bob'", false), ("title='登录名：bob'", false),
            ("placeholder='Password for bob@example.com'", false), ("placeholder='请输入 bob 的密码'", false),
            ("placeholder='请为 bob@example.com 输入密码'", false),
            ("placeholder='请为 bob 输入密码'", false),
            ("aria-label='Enter a password to sign in to bob@example.com'", false),
            ("placeholder='请为 ops@example.com 输入密码'", true),
            ("placeholder='未识别的密码提示 bob'", false),
            ("aria-label='Enter your password'", true),
            ("aria-label='请输入 bob 的密码：'", false), ("placeholder='bob 的密码'", false),
            ("title='请输入 bob 的密码。'", false), ("aria-label='请输入您的密码：'", true),
            ("aria-label='请输入 ops@example.com 的密码：'", true),
            ("aria-label='Password for:bob'", false), ("placeholder='Continue as：bob'", false),
            ("aria-label='Password for:ops@example.com'", true),
            ("placeholder='请输入密码' aria-label='密码'", true),
            ("placeholder='Password for ops@example.com'", true)
        ] {
            let box = try Sandbox(), browser = FakeBrowser()
            defer { browser.quit() }
            try prepare(["AI"], box: box, browser: browser)
            try box.setVault([entry("AI", "fixture")])
            let args = self.args + ["--fields", "password"]
            browser.load("<form><input type=password \(attr)></form>", at: site)
            XCTAssertEqual(try box.start(args).finish().status, 65, attr)
            XCTAssertTrue(box.calls.isEmpty)
            browser.load("""
            <form><input name=username readonly value='ops@example.com'><span hidden id=hint>当前账号：bob</span>
            <input type=password \(attr)></form>
            """, at: site)
            let result = try box.start(args).finish()
            XCTAssertEqual(result.status, matches ? 0 : 65, attr)
            XCTAssertEqual(box.calls.count, matches ? 2 : 0, attr)
            XCTAssertEqual(browser.read("!!document.querySelector('[type=password]').value"), matches ? "true" : "false")
        }
    }

    func testPasswordHintChangeOnFocusStopsBeforeWriting() throws {
        for change in ["this.placeholder='当前账号：bob'", "this.setAttribute('aria-label','登录名：bob')",
                       "this.placeholder='请为 bob@example.com 输入密码'",
                       "document.querySelector('h2').textContent='Your selected account: bob'",
                       "this.placeholder='请输入 bob 的密码：'",
                       "this.setAttribute('aria-label','Password for:bob')",
                       "document.querySelector('[role=status]').textContent='bob'"] {
            let box = try Sandbox(), browser = FakeBrowser()
            defer { browser.quit() }
            try prepare(["AI"], box: box, browser: browser)
            try box.setVault([entry("AI", "fixture")])
            browser.load("""
            <form><div role=status aria-label="登录名">ops@example.com</div><h2>Your selected account: ops@example.com</h2>
            <input readonly name=username value="ops@example.com">
            <input type=password onfocus="\(change)" oninput="if(this.value)window.receivedValue=true"></form>
            """, at: site)
            XCTAssertEqual(try box.start(args + ["--fields","password"]).finish().status, 65)
            XCTAssertEqual(box.calls.count, 2)
            XCTAssertEqual(browser.read("!!window.receivedValue"), "false")
            XCTAssertEqual(box.records.first?.state, .stopped)
        }
    }

    func testOrderedAccessibleNamesAndPrefixedStatusCannotConflictWithTheSelectedUser() throws {
        for (text, attr, matches) in [
            ("<span hidden id=lab>当前账号：</span><span hidden id=who>bob</span>", "aria-labelledby='lab who'", false),
            ("<span hidden id=lab>Password for</span><span hidden id=who>bob</span>", "aria-describedby='lab who'", false),
            ("<span hidden id=lab>Password for</span><span hidden id=who>bob</span>", "aria-details='lab who'", false),
            ("<span hidden id=who>alice</span><span hidden id=lab>Password for</span>", "aria-labelledby='lab who'", true),
            ("<p role=status>You are signing in as bob@example.com</p>", "", false),
            ("<p role=status>You are signing in as bob</p>", "", false),
            ("<p>请输入 bob 的密码以继续</p>", "", false),
            ("<p>请输入 bob 的密码后继续操作</p>", "", false),
            ("<p>请输入 alice 的密码以继续</p>", "", true),
            ("<p>请输入您的密码以继续</p>", "", true),
            ("<p>Enter your password to continue</p>", "", true),
            ("<h2>Your selected account: bob@example.com</h2>", "", false),
            ("<h2>Your selected account: bob</h2>", "", false),
            ("<h2>Your selected account: alice</h2>", "", true),
            ("<h2>您当前选择的登录账号为 bob@example.com</h2>", "", false),
            ("<h2>您当前选择的登录账号为 alice</h2>", "", true),
            ("<p role=status>当前登录的账号：bob</p>", "", false),
            ("<p role=status>您当前的账号是 bob</p>", "", false),
            ("<p role=status>当前登录的账号：alice</p>", "", true),
            ("<p role=status>您当前的账号是 alice</p>", "", true),
            ("<p role=status>选中的用户无法确认</p>", "", false),
            ("<p role=status>You are signing in as alice</p>", "", true)
        ] {
            let box = try Sandbox(), browser = FakeBrowser()
            defer { browser.quit() }
            try prepare(["AI"], box: box, browser: browser)
            try box.setVault([entry("AI", "current", user: "alice")])
            browser.load("<form><input readonly name=username value=alice>\(text)<input type=password \(attr)></form>", at: site)
            let options = Array(args.dropLast()) + ["alice", "--fields", "password"]
            let result = try box.start(options).finish()
            XCTAssertEqual(result.status, matches ? 0 : 65, text)
            XCTAssertEqual(box.calls.count, matches ? 2 : 0, text)
            XCTAssertEqual(browser.read("!!document.querySelector('[type=password]').value"), matches ? "true" : "false", text)
        }
    }

    func testOrderedAccountLabelRecheckedAfterFocus() throws {
        let box = try Sandbox(), browser = FakeBrowser()
        defer { browser.quit() }
        try prepare(["AI"], box:box, browser:browser)
        try box.setVault([entry("AI", "current", user: "alice")])
        browser.load("""
        <form><input readonly name=username value=alice><span hidden id=lab>Password for</span><span hidden id=target>alice</span>
        <input type=password aria-labelledby="lab target" onfocus="document.querySelector('#target').textContent='bob'"
          oninput="if(this.value)window.received=true"></form>
        """, at: site)
        XCTAssertEqual(try box.start(Array(args.dropLast()) + ["alice","--fields","password"]).finish().status, 65)
        XCTAssertEqual(box.calls.count, 2)
        XCTAssertEqual(browser.read("!!window.received"), "false")
        XCTAssertEqual(box.records.first?.state, .stopped)
    }

    func testContinuationPromptChangesWhileFocusingPassword() throws {
        let box = try Sandbox(), browser = FakeBrowser()
        defer { browser.quit() }
        try prepare(["AI"], box:box, browser:browser)
        try box.setVault([entry("AI", "current", user: "alice")])
        browser.load("""
        <form><input readonly name=username value=alice>
        <p>请输入 alice 的密码以继续</p>
        <input type=password onfocus="document.querySelector('p').textContent='请输入 bob 的密码以继续'"
          oninput="if(this.value)window.received=true"></form>
        """, at:site)
        let result = try box.start(Array(args.dropLast()) + ["alice","--fields","password"]).finish()
        XCTAssertEqual(result.status, 65)
        XCTAssertEqual(box.calls.count, 2)
        XCTAssertEqual(browser.read("!!window.received"), "false")
        XCTAssertEqual(box.records.first?.state, .stopped)
    }

    func testNativeAndReferencedLabelsVetoBackingValueConflicts() throws {
        for (markup, accepted) in [
            ("<label for=pick data-value=bob>alice</label><input id=pick type=radio checked name=username value=alice>", false),
            ("<label for=pick data-value=alice>alice</label><input id=pick type=radio checked name=username value=alice>", true),
            ("<span id=tag data-value=bob>alice</span><input name=username value=alice readonly aria-labelledby=tag>", false),
            ("<span hidden id=tag><b data-value=bob>alice</b></span><input name=username value=alice readonly aria-labelledby=tag>", false),
            ("<span hidden id=tag data-value=alice>alice</span><input name=username value=alice readonly aria-labelledby=tag>", true)
        ] {
            let box = try Sandbox(), browser = FakeBrowser()
            defer { browser.quit() }
            try prepare(["AI"], box: box, browser: browser)
            try box.setVault([entry("AI", "current", user: "alice")])
            browser.load("<form>" + markup + "<input type=password></form>", at: site)
            let result = try box.start(Array(args.dropLast()) + ["alice", "--fields","password"]).finish()
            XCTAssertEqual(result.status, accepted ? 0 : 65, markup)
            XCTAssertEqual(box.calls.count, accepted ? 2 : 0, markup)
            XCTAssertEqual(browser.read("!!document.querySelector('[type=password]').value"), accepted ? "true" : "false")
        }
    }

    func testLabelDataMutationAfterFocusStopsDelivery() throws {
        let box = try Sandbox(), browser = FakeBrowser()
        defer { browser.quit() }
        try prepare(["AI"], box: box, browser: browser)
        try box.setVault([entry("AI", "current", user: "alice")])
        browser.load("""
        <form><label for=pick data-value=alice>alice</label><input id=pick type=radio checked name=username value=alice>
        <input type=password onfocus="document.querySelector('label').dataset.value='bob'"
          oninput="if(this.value)window.received=true"></form>
        """, at: site)
        let result = try box.start(Array(args.dropLast()) + ["alice", "--fields","password"]).finish()
        XCTAssertEqual(result.status,65)
        XCTAssertEqual(box.calls.count,2)
        XCTAssertEqual(browser.read("!!window.received"),"false")
        XCTAssertEqual(box.records.first?.state,.stopped)
    }

    func testUnnamedButtonCannotChangeOnlyItsBackingValueOnFocus() throws {
        for change in ["button.dataset.value='bob'", "button.value='bob'", "button.setAttribute('aria-label','bob')",
                       "button.dataset.login='bob'", "button.dataset.logon='bob'"] {
            let box = try Sandbox(), browser = FakeBrowser()
            defer { browser.quit() }
            try prepare(["AI"], box: box, browser: browser)
            try box.setVault([entry("AI","current")])
            browser.load("""
            <form><button type=button data-value='ops@example.com'>Continue as ops@example.com</button>
            <input type=password onfocus="const button=document.querySelector('button');\(change)"
             oninput="if(this.value)window.received=true"></form>
            """, at: site)
            let result = try box.start(args + ["--fields","password"]).finish()
            XCTAssertEqual(result.status, 65, change)
            XCTAssertEqual(box.calls.count, 2)
            XCTAssertEqual(browser.read("!!window.received"), "false")
            XCTAssertEqual(box.records.first?.state, .stopped)
        }
    }

    func testUsernameWithoutEmailAndMultilineStatusChecks() throws {
        for (html, matches) in [
            ("<button type=button>Continue as <span data-value=bob>alice</span></button>", false),
            ("<button type=button>Continue as <span data-value=alice>alice</span></button>", true),
            ("<p role=status>登录名：<br>bob</p>", false),
            ("<p role=status>登录名：<br>alice</p>", true),
            ("<button type=submit>Continue as<br>bob</button>", false),
            ("<input type=password aria-label='登录名：&#10;bob'>", false)
        ] {
            let box = try Sandbox(), browser = FakeBrowser()
            defer { browser.quit() }
            try prepare(["AI"], box: box, browser: browser)
            try box.setVault([entry("AI", "current", user: "alice")])
            let password = html.contains("type=password") ? "" : "<input type=password>"
            browser.load("<form><input name=username readonly value=alice>" + html + password + "</form>", at: site)
            let options = Array(args.dropLast()) + ["alice", "--fields", "password"]
            let result = try box.start(options).finish()
            XCTAssertEqual(result.status, matches ? 0 : 65, html)
            XCTAssertEqual(box.calls.count, matches ? 2 : 0, html)
            XCTAssertEqual(browser.read("!!document.querySelector('[type=password]').value"), matches ? "true" : "false")
        }
    }

    func testIdentityParametersCanOnlyVetoAndDoNotLeaveThePage() throws {
        for (action, button, marker, matches) in [
            ("/login?username=bob", "", true, false),
            ("/login?username=alice&username=bob", "", true, false),
            ("/login?user%5Bname%5D=bob", "", true, false),
            ("/login?session%5Blogin%5D=bob", "", true, false),
            ("/login?login%5B%5D=bob", "", true, false),
            ("/login?auth[0][logon]=bob", "", true, false),
            ("/login?session.login=bob", "", true, false),
            ("/login?session[login]=alice&session[login]=bob", "", true, false),
            ("/login?session[login]=alice", "", true, true),
            ("/login?username=alice", "", false, false),
            ("/login", "<button formaction='/login?login_hint=bob'>提交</button>", true, false),
            ("/login?username=alice", "<button formaction='/login?user=alice'>提交</button>", true, true)
        ] {
            let box = try Sandbox(), browser = FakeBrowser()
            defer { browser.quit() }
            try prepare(["AI"], box: box, browser: browser)
            try box.setVault([entry("AI", "current", user: "alice")])
            let display = marker ? "<span id=username>alice</span>" : ""
            browser.load("<form method=post action='\(action)'>\(display)\(button)<input type=password></form>", at: site)
            let result = try box.start(Array(args.dropLast()) + ["alice", "--fields","password"]).finish()
            XCTAssertEqual(result.status, matches ? 0 : 65, action)
            XCTAssertEqual(box.calls.count, matches ? 2 : 0, action)
            XCTAssertFalse(result.text.contains("bob"))
            XCTAssertEqual(browser.read("!!document.querySelector('[type=password]').value"), matches ? "true" : "false")
        }
    }

    func testChangingAccountInActionStatusOrChildDuringFocusStopsDelivery() throws {
        for change in ["this.form.action='/login?username=bob'",
                       "this.form.action='/login?session%5Blogin%5D=bob'",
                       "document.querySelector('p').textContent='您当前的账号是 bob'",
                       "document.querySelector('#choice').dataset.value='bob'",
                       "document.querySelector('p').lastChild.textContent='bob'"] {
            let box = try Sandbox(), browser = FakeBrowser()
            defer { browser.quit() }
            try prepare(["AI"], box: box, browser: browser)
            try box.setVault([entry("AI", "current", user: "alice")])
            browser.load("""
            <form method=post action="/login?username=alice">
            <input readonly name=username value=alice><p role=status>登录名：<br>alice</p>
            <button type=button>Continue as <span id=choice data-value=alice>alice</span></button>
            <input type=password onfocus="\(change)" oninput="if(this.value)window.received=true"></form>
            """, at: site)
            let result = try box.start(Array(args.dropLast()) + ["alice", "--fields", "password"]).finish()
            XCTAssertEqual(result.status, 65, result.errors)
            XCTAssertEqual(box.calls.count, 2, change)
            XCTAssertEqual(browser.read("!!window.received"), "false")
            XCTAssertEqual(box.records.first?.state, .stopped)
        }
    }

    func testChangingAccessibleAccountLabelStopsBeforePasswordInput() throws {
        for change in [
            "document.querySelector('#n').textContent='bob'",
            "document.querySelector('#n').remove()",
            "document.querySelector('#radio').setAttribute('aria-label','bob')",
            "document.querySelector('#radio').setAttribute('aria-labelledby','other')"
        ] {
            let box = try Sandbox(), browser = FakeBrowser()
            defer { browser.quit() }
            try prepare(["AI"], box: box, browser: browser)
            try box.setVault([entry("AI", "fixture")])
            browser.load("""
            <form><span id=n>ops@example.com</span><span id=other>bob</span>
            <input id=radio type=radio name=username checked value="ops@example.com" aria-labelledby=n>
            <input type=password onfocus="\(change)" oninput="if (this.value) window.receivedValue=true"></form>
            """, at: site)
            let result = try box.start(args + ["--fields","password"]).finish()
            XCTAssertEqual(result.status, 65, change)
            XCTAssertEqual(box.calls.count, 2, change)
            XCTAssertEqual(browser.read("!!window.receivedValue"), "false")
            XCTAssertEqual(box.records.first?.state, .stopped)
        }
    }

    func testCustomPickerMustHaveExactlyOneMatchingAccount() throws {
        for (widget, matches) in [
            ("<fieldset aria-label='Choose account'><button type=button aria-pressed=true>bob</button></fieldset>", false),
            ("<fieldset aria-label='Choose account'><button type=button aria-pressed=true>ops@example.com</button><button type=button aria-pressed=false>bob</button></fieldset>", true),
            ("<fieldset><legend>当前账号</legend><button type=button aria-pressed=true>bob</button></fieldset>", false),
            ("<div aria-label='Choose account'><div aria-selected=true>bob</div></div>", false),
            ("<button type=button data-selected=true>bob</button>", false),
            ("<div role=combobox aria-label=账号 aria-activedescendant=a>bob</div><div id=a role=option aria-selected=false>ops@example.com</div>", false),
            ("<div role=combobox aria-label=账号 aria-activedescendant=a>bob</div><div id=a role=option aria-selected=true>ops@example.com</div>", false),
            ("<div role=combobox aria-label=账号 aria-activedescendant=a>ops@example.com</div><div id=a role=option>ops@example.com</div>", false),
            ("<div role=combobox aria-label=账号 aria-activedescendant=a>ops@example.com</div><div id=a role=option aria-selected=true>ops@example.com</div>", true),
            ("<div role=listbox aria-label=账号><div role=option aria-selected=true>bob</div></div>", false),
            ("<div role=radiogroup aria-label=Username><div role=radio aria-checked=true>bob</div></div>", false),
            ("<div role=combobox aria-label=Username aria-activedescendant=choice></div><div id=choice role=option>bob</div>", false),
            ("<div role=combobox aria-label=Username aria-activedescendant=missing></div>", false),
            ("<div role=listbox aria-label=账号><div role=option aria-selected=false>bob</div></div>", false),
            ("<div role=listbox aria-label=账号><div role=option aria-selected=true>ops@example.com</div><div role=option aria-selected=true>bob</div></div>", false),
            ("<div role=listbox aria-label=账号><div role=option data-value=bob aria-selected=true>ops@example.com</div></div>", false),
            ("<div role=listbox aria-label=账号><div role=option aria-selected=true>ops@example.com</div><div role=option aria-selected=false>bob</div></div>", true),
            ("<div role=radiogroup aria-label=Username><div role=radio aria-checked=true>ops@example.com</div></div>", true)
        ] {
            let box = try Sandbox(), browser = FakeBrowser()
            defer { browser.quit() }
            try prepare(["AI"], box: box, browser: browser)
            try box.setVault([entry("AI", "current")])
            browser.load(widget + "<form><input type=hidden name=username value='ops@example.com'><input type=password></form>", at: site)
            let result = try box.start(args + ["--fields","password"]).finish()
            XCTAssertEqual(result.status, matches ? 0 : 65, widget)
            XCTAssertEqual(box.calls.count, matches ? 2 : 0, widget)
            XCTAssertEqual(browser.read("!!document.querySelector('[type=password]').value"), matches ? "true" : "false")
        }
    }

    func testCustomPickerChangesWhileFocusingPassword() throws {
        let box = try Sandbox(), browser = FakeBrowser()
        defer { browser.quit() }
        try prepare(["AI"], box: box, browser: browser)
        try box.setVault([entry("AI", "current")])
        browser.load("""
        <div role=listbox aria-label=Username><span role=option aria-selected=true>ops@example.com</span></div>
        <form><input type=hidden name=username value="ops@example.com">
        <input type=password onfocus="document.querySelector('[role=option]').textContent='bob'"
           oninput="if (this.value) window.receivedValue=true"></form>
        """, at: site)
        XCTAssertEqual(try box.start(args + ["--fields","password"]).finish().status, 65)
        XCTAssertEqual(box.calls.count, 2)
        XCTAssertEqual(browser.read("!!window.receivedValue"), "false")
        XCTAssertEqual(box.records.first?.state, .stopped)
    }

    func testOnlyDataValueOrFocusChangesCannotSwitchAccounts() throws {
        for action in ["document.getElementById('pick').dataset.value='bob'",
                       "document.getElementById('a').setAttribute('aria-selected','false')",
                       "document.getElementById('list').textContent='bob'"] {
            let box = try Sandbox(), browser = FakeBrowser()
            defer { browser.quit() }
            try prepare(["AI"], box: box, browser: browser)
            try box.setVault([entry("AI", "current")])
            browser.load("""
                <div role=combobox aria-label=账号 aria-activedescendant=a id=list>ops@example.com</div>
                <div id=a role=option aria-selected=true>ops@example.com</div>
                <form><button id=pick type=button aria-label=当前账号 data-value="ops@example.com">ops@example.com</button>
                <input type=password onfocus="\(action)" oninput="if (this.value) window.receivedValue=true"></form>
                """, at: site)
            XCTAssertEqual(try box.start(args + ["--fields","password"]).finish().status, 65, action)
            XCTAssertEqual(box.calls.count, 2, action)
            XCTAssertEqual(browser.read("!!window.receivedValue"), "false")
            XCTAssertEqual(box.records.first?.state, .stopped)
        }
    }

    func testActionOrNativePressedAccountChangesOnPasswordFocus() throws {
        for change in [
            "document.querySelector('#choice').textContent='bob'",
            "document.querySelector('#signIn').textContent='使用 bob 登录'",
            "document.querySelector('#signIn').textContent='Sign in with bob@example.com'"
        ] {
            let box = try Sandbox(), browser = FakeBrowser()
            defer { browser.quit() }
            try prepare(["AI"], box: box, browser: browser)
            try box.setVault([entry("AI", "current")])
            browser.load("""
            <form><input readonly name=username value="ops@example.com">
            <fieldset aria-label="Choose account"><button id=choice type=button aria-pressed=true>ops@example.com</button></fieldset>
            <button id=signIn type=submit>Sign in</button>
            <input type=password onfocus="\(change)" oninput="if(this.value)window.received=true"></form>
            """, at: site)
            XCTAssertEqual(try box.start(args + ["--fields","password"]).finish().status, 65, change)
            XCTAssertEqual(box.calls.count, 2)
            XCTAssertEqual(browser.read("!!window.received"), "false")
            XCTAssertEqual(box.records.first?.state, .stopped)
        }
    }

    func testUnspecifiedAccountStillVerifiesLiveDirectoryHintWithoutVersion() throws {
        for unavailable in [false, true] {
            let box = try Sandbox(), browser = FakeBrowser()
            defer { browser.quit() }
            try prepare(["AI","Work"], box: box, browser: browser)
            var row = entry("Work", "current", user: "changed@example.com")
            row["version"] = nil
            if unavailable { row["additional_information"] = NSNull() }
            else { row["additional_information"] = "initial@example.com" }
            try box.setVault([row])
            let task = try box.begin("--unattended", "--site", site, "--vault", "AI", "--vault", "Work")
            let options = ["fill", "--task", task, "--auto", "--session", "shop", "--site", site]
            let result = try box.start(options).finish()
            XCTAssertEqual(result.status, unavailable ? 73 : 65)
            XCTAssertFalse(result.text.contains("@example.com"))
            XCTAssertEqual(try box.record(task).state, .stopped)
            XCTAssertEqual(try box.start(options).finish().status, 77)
            XCTAssertEqual(box.calls.filter { $0.arguments.contains("get") }.count, unavailable ? 0 : 1)
            XCTAssertEqual(browser.read("document.querySelector('#user').value.length"), "0")
            XCTAssertEqual(browser.read("document.querySelector('#pass').value.length"), "0")
        }
    }

    func testChangingSelectedAccountDuringFillStopsBeforePasswordInput() throws {
        let box = try Sandbox(), browser = FakeBrowser()
        defer { browser.quit() }
        try prepare(["AI"], box: box, browser: browser)
        try box.setVault([entry("AI", "fixture")])
        browser.load("""
        <form><input id=user name=username readonly value="ops@example.com">
        <input type=password onfocus="document.querySelector('#user').value='different@example.com'"
          oninput="if (this.value) window.receivedValue=true"></form>
        """, at: site)
        XCTAssertEqual(try box.start(args + ["--fields","password"]).finish().status, 65)
        XCTAssertEqual(browser.read("!!window.receivedValue"), "false")
        XCTAssertEqual(browser.read("document.querySelector('[type=password]').value.length"), "0")
        XCTAssertEqual(box.records.first?.stop?.cause, .failed)
    }

    func testPreselectedMismatchEndsAuthorizedFillTaskBeforeDirectoryAccess() throws {
        let box = try Sandbox(), browser = FakeBrowser()
        defer { browser.quit() }
        try prepare(["AI", "Work"], box: box, browser: browser)
        let task = try box.begin("--unattended", "--site", site, "--vault", "AI", "--vault", "Work")
        let options = ["fill", "--task", task, "--auto", "--session", "shop", "--site", site,
                       "--expected-username", "ops@example.com", "--fields", "password"]
        browser.load("""
        <form id=target><input type=password></form>
        <input hidden name=username form=target value='other@example.com'>
        """, at: site)
        XCTAssertEqual(try box.start(options + ["--check"]).finish().status, 65)
        XCTAssertEqual(try box.record(task).state, .active)
        XCTAssertEqual(try box.start(options).finish().status, 65)
        XCTAssertEqual(try box.record(task).stop?.cause, .failed)
        XCTAssertEqual(try box.start(options).finish().status, 77)
        XCTAssertTrue(box.calls.isEmpty)
    }

    func testAccountSwitchDuringPasswordFocusStopsTaskAndPreventsFurtherReads() throws {
        for control in [
            "<input id=user name=username readonly value='ops@example.com'>",
            "<span class=who>ops@example.com</span><input id=user name=selectedUsername type=hidden value='ops@example.com'>",
            "<select id=user name=username><option selected>ops@example.com</option><option value=''>different@example.com</option></select>",
            "<select id=user name=username autocomplete=username><option selected>ops@example.com</option><option>different@example.com</option></select>"
        ] {
            let box = try Sandbox(), browser = FakeBrowser()
            defer { browser.quit() }
            try prepare(["AI", "Work"], box: box, browser: browser)
            try box.setVault([entry("Work", "current")])
            let task = try box.begin("--unattended", "--site", site, "--vault", "AI", "--vault", "Work")
            let options = ["fill", "--task", task, "--auto", "--session", "shop", "--site", site,
                           "--expected-username", "ops@example.com", "--fields", "password"]
            browser.load("""
            <form>\(control)
            <input type=password onfocus="document.querySelector('#user').value='different@example.com'"
              oninput="if (this.value) window.receivedValue=true"></form>
            """, at: site)
            let result = try box.start(options).finish()
            XCTAssertEqual(result.status, 65, control)
            let expectedValue = control.contains("value=''") ? "" : "different@example.com"
            XCTAssertEqual(browser.read("document.querySelector('#user').value"), expectedValue, control)
            XCTAssertEqual(browser.read("!!window.receivedValue"), "false", control)
            XCTAssertEqual(browser.read("document.querySelector('[type=password]').value.length"), "0", control)
            let state = try box.record(task).state
            XCTAssertEqual(state, .stopped, control)
            XCTAssertEqual(try box.record(task).stop?.cause, .failed, control)
            let reads = box.calls.filter { $0.arguments.contains("get") }.count
            XCTAssertEqual(reads, 1, control)
            browser.load("<form><input name=username readonly value='ops@example.com'><input type=password></form>", at: site)
            XCTAssertEqual(try box.start(options).finish().status, 77, control)
            XCTAssertEqual(try box.start(args + ["--fields", "password"]).finish().status, 77, control)
            XCTAssertEqual(box.calls.filter { $0.arguments.contains("get") }.count, reads, control)
            if state == .active { _ = try box.run("task", "end", "--task", task) }
        }
    }
}
