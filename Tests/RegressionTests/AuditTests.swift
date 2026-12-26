import XCTest
@testable import PassAgentCore

final class AuditTests: XCTestCase {
    func testOnlyLabelsLeaveTheBroker() throws {
        let box = try Sandbox()
        try box.useServiceAccount("audit",vaults:["Team"])
        try box.setVault([Sandbox.item("sample","企业财务-OnlyLocal",vault:"Team",url:"https://github.com/privateName?other=hidden",[])])
        let result = try box.run("audit","--vault","Team","--unattended","--reason","盘点风险用于调整分类","--json")
        XCTAssertEqual(result.status,0,result.errors)
        XCTAssertTrue(result.output.contains("财务与人事"))
        XCTAssertTrue(result.output.contains("GitHub"))
        for value in ["OnlyLocal","privateName","hidden","sample","https:","privateName","other="] { XCTAssertFalse(result.output.contains(value)) }
        XCTAssertEqual(box.calls.map(\.arguments),[["item","list","--vault","Team","--format","json"]])
        XCTAssertEqual(box.records.first?.tally.reads,0)
        XCTAssertEqual(box.records.first?.tally.lookups,1)
        XCTAssertTrue(box.cards.isEmpty)
    }
    func testBlockedBeforeAnyDirectoryQuery() throws {
        let box = try Sandbox()
        try box.useServiceAccount("audit", vaults:["Team"])
        XCTAssertEqual(try box.run("audit","--vault","Team","--vault","Other","--unattended","--reason","确认不可访问的库").status,76)
        XCTAssertEqual(try box.run("audit","--vault","Team","--reason","确认不允许转个人库").status,76)
        XCTAssertTrue(box.calls.isEmpty)
    }
    func testAuditReducesHostAndExcludesEmailInTitle() throws {
        let sample = [Sandbox.item("demo","账号 tester@outlook.com",vault:"Team",url:"https://private.example.com.cn/hidden?secret=masked",[])]
        let rows = try DirectoryAudit.summarize(JSONSerialization.data(withJSONObject:sample), vault:"Team")
        XCTAssertEqual(rows[0]["site"],"example.com.cn")
        XCTAssertFalse(rows[0]["signals"]!.contains("Microsoft"))
    }
    func testIndexChecksVaultAndOmitsTitlesAndFields() throws {
        let v = String(repeating: "a", count:26), i = String(repeating:"b",count:26)
        let bytes = try JSONSerialization.data(withJSONObject:[["id":i,"vault":["id":v],"title":"omitted","urls":[["href":"omitted"]]]])
        XCTAssertEqual(try LinkMetadata.entries(bytes,name:"Test",vaultID:v),[["vault":"Test","v":v,"i":i]])
        let mixed = String(repeating:"Ab",count:13)
        let original = try JSONSerialization.data(withJSONObject:[["id":i,"vault":["id":mixed]]])
        XCTAssertEqual(try LinkMetadata.entries(original,name:"Test",vaultID:mixed.lowercased()).first?["v"],mixed)
        XCTAssertThrowsError(try LinkMetadata.entries(bytes,name:"Test",vaultID:i))
    }
    func testNumericAndPublicSuffixRecognition() throws {
        for (host,result) in [("kyfw.12306.cn","12306.cn"),("www.1688.com","1688.com"),("www.163.com","163.com"),
          ("a.example.or.jp","example.or.jp"),("id.college.on.ca","college.on.ca"),("a.site.museum","site.museum"),
          ("www.city.kobe.jp","city.kobe.jp"),("a.user.github.io","github.io"),("m.example.com.cn.","example.com.cn")] {
            XCTAssertEqual(AuditSuffixes.displaySite(host),result)
        }
        for host in ["or.jp","10.20.1.1","router.local","foo.lan","127.0.0.1","private.12345678901.cn","local","bad..com","a:8080"] {
            XCTAssertNil(AuditSuffixes.displaySite(host))
        }
        let data = try JSONSerialization.data(withJSONObject:[Sandbox.item("test","示例",vault:"Test",url:"https://kyfw.12306.cn/otn/login",[])])
        let record=try DirectoryAudit.summarize(data,vault:"Test")[0]
        XCTAssertEqual(record["site"],"12306.cn")
        XCTAssertTrue(record["signals"]!.contains("铁路客运"))
        XCTAssertFalse(record["signals"]!.contains("政务身份"))
    }
    func testLocalCluesDoNotIncludePrivateAddressOrPath() {
        let hints = DirectoryAudit.localCues(["https://192.168.1.1:8123/hidden?admin=secret","ssh://localhost"],title:"private")
        XCTAssertEqual(Set(hints),["用途·SSH","用途·本机服务","用途·智能家居","用途·局域网"])
    }
}
