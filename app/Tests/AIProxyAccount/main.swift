import Foundation

// Tests for Core/AIProxyAccount.swift against the sample answers in Intelligram's contract
// (docs/APP_INTEGRATION.md). Run with scripts/test-aiproxy-account.sh (also part of `make test`).

nonisolated(unsafe) var failures = 0
func check(_ ok: @autoclosure () -> Bool, _ what: String, line: UInt = #line) {
    if ok() { print("ok    \(what)") } else { failures += 1; print("FAIL  \(what) (line \(line))") }
}
func data(_ s: String) -> Data { Data(s.utf8) }

// GET /key, with the device.
struct KeyStatus: Decodable { let email: String?; let key_id: String?; let device: AIProxyDevice? }
struct KeyWrap: Decodable { let data: KeyStatus }
let keyJSON = """
{"data": {"email": "user@x.com", "label": "inky · user@x.com", "usage_today": 0.12, "usage": 0.40,
          "limit": 20, "limit_remaining": 19.88, "billing_status": "active", "test_mode": false,
          "key_id": "key_1", "app": "inky", "created_at": 1766800000000,
          "device": {"name": "Sam's iPhone", "model": "iPhone17,1", "platform": "ios", "os": "iOS 27.0"}}}
"""
let key = try? JSONDecoder().decode(KeyWrap.self, from: data(keyJSON))
let phone = AIProxyDevice(name: "Sam's iPhone", model: "iPhone17,1", platform: "ios", os: "iOS 27.0")
check(key?.data.device == phone, "GET /key decodes the device")
let noDevice = try? JSONDecoder().decode(KeyWrap.self, from: data(#"{"data": {"email": "a@b.c", "device": null}}"#))
check(noDevice != nil && noDevice?.data.device == nil, "GET /key with a null device")
let oldKey = try? JSONDecoder().decode(KeyWrap.self, from: data(#"{"data": {"email": "a@b.c"}}"#))
check(oldKey != nil && oldKey?.data.device == nil, "GET /key from an older server (no device)")

// When the device is sent.
check(AIProxyDevice.needsReport(server: nil, current: phone), "no device on the server: send")
check(!AIProxyDevice.needsReport(server: phone, current: phone), "same device: don't send")
var renamed = phone; renamed.name = "Sam's old iPhone"
check(AIProxyDevice.needsReport(server: renamed, current: phone), "renamed device: send")
var updated = phone; updated.os = "iOS 27.1"
check(AIProxyDevice.needsReport(server: phone, current: updated), "system update: send")
check(!AIProxyDevice.needsReport(server: nil, current: AIProxyDevice(name: " ", model: nil, platform: "", os: nil)), "nothing known: don't send")
let long = AIProxyDevice(name: String(repeating: "n", count: 80), model: nil, platform: "macos", os: " macOS 27.0 ")
check(long.normalized.name?.count == 64 && long.normalized.os == "macOS 27.0", "fields are trimmed and cut to 64 characters")
check(!AIProxyDevice.needsReport(server: long.normalized, current: long), "a cut name matches what the server kept")
check(long.body == ["name": String(repeating: "n", count: 64), "platform": "macos", "os": "macOS 27.0"], "the body leaves out empty fields")
check(phone.detail == "iPhone17,1 · iOS 27.0", "model · os")
let sent = try? JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject: phone.body)) as? [String: String]
check(sent == ["name": "Sam's iPhone", "model": "iPhone17,1", "platform": "ios", "os": "iOS 27.0"], "POST /key/device body")

// GET /account.
let accountJSON = """
{"data": {"email": "user@x.com", "test_mode": false, "billing_status": "active", "is_free_tier": false,
          "card": "Visa ···· 4242",
          "limit": 20, "limit_min": 1, "limit_max": 500, "limit_remaining": 19.88,
          "usage_today": 0.12, "usage": 0.40, "usage_30d": 3.10,
          "usage_by_app": [{"app": "inky", "name": "Inky", "requests": 41, "usage": 2.9}],
          "terms": ["You're charged once a month, …", "Each charge adds …", "…", "…"],
          "keys": [{"id": "key_1", "app": "inky", "name": "Inky", "current": true, "created_at": 0, "last_used_at": 0,
                    "device": {"name": "Sam's iPhone", "model": "iPhone17,1", "platform": "ios", "os": "iOS 27.0"}},
                   {"id": "key_2", "app": "traces", "name": "Traces", "current": false, "created_at": 1766800000000,
                    "last_used_at": null, "device": null}]}}
"""
let account = try? AIProxyAPI.account(status: 200, data: data(accountJSON))
check(account != nil, "GET /account decodes")
if let a = account {
    check(a.email == "user@x.com" && a.card == "Visa ···· 4242" && a.billing == .active, "email, card, billing status")
    check(a.limit == 20 && a.limit_min == 1 && a.limit_max == 500 && a.usage_today == 0.12 && a.usage == 0.40 && a.usage_30d == 3.10, "limit and usage")
    check(a.usage_by_app?.first?.title == "Inky" && a.usage_by_app?.first?.requests == 41, "usage by app")
    check(a.terms?.count == 4, "terms")
    check(a.keys?.count == 2 && a.keys?[0].current == true && a.keys?[0].device == phone, "this app's key and its device")
    check(a.keys?[1].device == nil && a.keys?[1].last_used_at == nil, "a key with no device")
    check(a.limitProblem(25) == nil && a.limitProblem(1) == nil && a.limitProblem(500) == nil, "limits in range")
    check(a.limitProblem(0.5) == "Between $1 and $500 a day." && a.limitProblem(501) != nil && a.limitProblem(nil) != nil, "limits out of range")
}
func billing(_ json: String) -> AIProxyAccountInfo.Billing? { (try? AIProxyAPI.account(status: 200, data: data(json)))?.billing }
check(billing(#"{"data": {"billing_status": "none", "card": null}}"#) == .noCard, "no card")
check(billing(#"{"data": {"billing_status": "past_due"}}"#) == .pastDue, "payment failed")
check(billing(#"{"data": {"billing_status": "none", "is_free_tier": true}}"#) == .free, "admin free tier")

// What a refusal means.
func failure(_ status: Int, _ body: String, _ call: (Int, Data) throws -> Any) -> AIProxyAPIError? {
    do { _ = try call(status, data(body)); return nil } catch { return error as? AIProxyAPIError }
}
check(failure(404, "Not found", AIProxyAPI.account) == .unsupported, "404 from /account: an older server, the web view")
check(failure(404, #"{"error": {"message": "Not found"}}"#, AIProxyAPI.charges) == .unsupported, "404 from /account/charges")
check(AIProxyAPI.failure(status: 404, data: Data()) == .unsupported, "404 from /key/device: skipped")
check(failure(401, #"{"error": {"message": "Invalid key"}}"#, AIProxyAPI.account) == .signedOut, "401: signed out")
let invalid = failure(400, #"{"error": {"code": "invalid_limit", "message": "The daily limit must be between $1 and $500."}}"#, AIProxyAPI.account)
check(invalid == .server(status: 400, message: "The daily limit must be between $1 and $500.") && invalid?.message == "The daily limit must be between $1 and $500.", "400 invalid_limit carries the server's message")
check(failure(500, "oops", AIProxyAPI.account) == .server(status: 500, message: "Traces AI answered 500"), "a refusal with no message")
check(failure(200, "<html>", AIProxyAPI.account) == .unreadable, "an answer that isn't the account")
check(AIProxyAPI.failure(status: 200, data: Data()) == nil && AIProxyAPI.failure(status: 204, data: Data()) == nil, "2xx is no failure")

// GET /account/charges.
let chargesJSON = """
{"data": [{"id": "inv_1", "created_at": 1766800000000, "status": "paid", "requests": 212,
           "period_start": 1764200000000, "period_end": 1766790000000,
           "usage": 12.40, "service_fee": 1.50, "processing_fee": 0.79, "total": 14.69}],
 "has_more": false}
"""
let page = try? AIProxyAPI.charges(status: 200, data: data(chargesJSON))
check(page?.data.count == 1 && page?.has_more == false, "GET /account/charges decodes")
if let c = page?.data.first {
    check(c.id == "inv_1" && c.status == "paid" && c.statusLabel == "Paid" && c.requests == 212, "a charge")
    check(abs((c.usage ?? 0) + (c.service_fee ?? 0) + (c.processing_fee ?? 0) - (c.total ?? 0)) < 0.0001, "total = usage + fees")
    check(c.date == Date(timeIntervalSince1970: 1766800000), "times are milliseconds")
    check(AIProxyMoney.string(c.total) == "$14.69", "money")
    check(AIProxyChargePage.cursor(after: [c], hasMore: true) == "1766800000000", "the next page's before")
    check(AIProxyChargePage.cursor(after: [c], hasMore: false) == nil, "no more pages")
}
check((try? AIProxyAPI.charges(status: 200, data: data(#"{"data": [], "has_more": false}"#)))?.data.isEmpty == true, "no charges")
check(AIProxyAPI.chargesPath(before: nil) == "/account/charges", "first page")
check(AIProxyAPI.chargesPath(before: "1766800000000") == "/account/charges?before=1766800000000", "an older page")
check(AIProxyAPI.chargesPath(before: "5", limit: 50) == "/account/charges?limit=50&before=5", "limit and before")

// Money.
check(AIProxyMoney.string(0) == "$0.00" && AIProxyMoney.string(nil) == "$0.00" && AIProxyMoney.string(0.0012) == "$0.0012" && AIProxyMoney.string(0.4) == "$0.40", "amounts")
check(AIProxyMoney.whole(20) == "$20" && AIProxyMoney.whole(12.5) == "$12.50", "round amounts")
check(AIProxyMoney.parse("25") == 25 && AIProxyMoney.parse(" $25.50 ") == 25.5 && AIProxyMoney.parse("12,5") == 12.5, "a typed limit")
check(AIProxyMoney.parse("") == nil && AIProxyMoney.parse("abc") == nil, "not an amount")
check(AIProxyMoney.field(20) == "20" && AIProxyMoney.field(12.5) == "12.50", "the limit's field")

print(failures == 0 ? "All passed" : "\(failures) failed")
exit(failures == 0 ? 0 : 1)
