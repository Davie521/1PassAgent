import XCTest
@testable import PassAgentCore

final class VaultPolicyTests: XCTestCase {
    private func fixture(_ vaults: [String]) throws -> Sandbox {
        let box = try Sandbox()
        try box.useServiceAccount("fixture", vaults: vaults)
        let url = try TaskStore(home: box.home.path).settings
        var settings = try Settings.load(url)
        settings.allowedVaults = ["AI", "Work", "Share"]
        settings.protectedVaults = ["Work Important"]
        settings.loginVaults = ["AI"]
        try JSONEncoder().encode(settings).write(to: url)
        chmod(url.path, 0o600)
        try box.setVault(["AI", "Work", "Share", "Work Important"].enumerated().map { i, vault in
            Sandbox.item("entry\(i)", "云管理", vault: vault, url: "https://admin.example.com", [
                Sandbox.field("username", "fixture", purpose:"USERNAME"),
                Sandbox.field("password", "simulated-entry", "CONCEALED", purpose:"PASSWORD")
            ]).merging(["tags":["Important"]]) { _,new in new }
        })
        return box
    }

    func testBoundOrdinaryVaultsAlwaysUseServiceForReads() throws {
        let vaults = ["AI", "Work", "Share"]
        let box = try fixture(vaults)
        let browser = FakeBrowser()
        defer { browser.quit() }
        browser.address = "https://admin.example.com"
        box.environment["ONEPASSAGENT_TEST_PORT"] = String(browser.port)
        for vault in vaults {
            browser.load(Pages.login, at: "https://admin.example.com")
            let result = try box.run("fill","--auto","--unattended","--vault",vault,
                                     "--session","shop","--site","https://admin.example.com","--reason","验证按库读取")
            XCTAssertEqual(result.status,0,result.errors)
            XCTAssertEqual(try box.run("exec","--unattended","--reason","验证按库注入",
                                       "--env","EXAMPLE=op://\(vault)/云管理/password","--","/usr/bin/true").status,0)
        }
        XCTAssertEqual(box.calls.count, 9)
        XCTAssertTrue(box.calls.allSatisfy { $0.service == "fixture" && !$0.environment.contains("OP_BIOMETRIC_UNLOCK_ENABLED") })
        XCTAssertTrue(box.cards.isEmpty)
    }

    func testUnboundOrdinaryVaultCannotFallBackToNative() throws {
        let box = try fixture(["AI"])
        for vault in ["Work","Share","Personal"] {
            for options in [[],["--unattended"]] {
                let result = try box.start(["exec","--reason","核实未绑定时停止"] + options +
                    ["--env","EXAMPLE=op://\(vault)/云管理/password","--","/usr/bin/true"]).finish()
                XCTAssertEqual(result.status,76,result.errors)
            }
        }
        XCTAssertTrue(box.calls.isEmpty)
        XCTAssertTrue(box.cards.isEmpty)
    }

    func testProtectedLoginUsesNativeSessionAndNoService() throws {
        let box = try fixture(["AI"])
        let browser = FakeBrowser()
        defer { browser.quit() }
        box.environment["ONEPASSAGENT_TEST_PORT"] = String(browser.port)
        browser.load(Pages.login, at: "https://admin.example.com")
        let result = try box.run("fill","--vault","Work Important","--item","云管理","--site","https://admin.example.com",
                                 "--session","shop","--reason","模拟受保护库原生验证")
        XCTAssertEqual(result.status,0,result.errors)
        XCTAssertEqual(box.calls.count,1)
        XCTAssertEqual(box.calls.first?.service,"")
        XCTAssertTrue(box.calls[0].environment.contains("OP_BIOMETRIC_UNLOCK_ENABLED"))
        XCTAssertEqual(browser.read("window.submits"),"0")
    }
}
