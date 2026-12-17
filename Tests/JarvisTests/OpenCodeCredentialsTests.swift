import Foundation
import SQLite3
import XCTest
@testable import JarvisCore

final class OpenCodeCredentialsTests: XCTestCase {

    private func makeCredentialDB(at path: String, access: String, expiresMs: Double) {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        guard let db else { return XCTFail("could not open test db") }
        defer { sqlite3_close(db) }
        let create = "CREATE TABLE credential (id text PRIMARY KEY, integration_id text, label text NOT NULL, "
            + "value text NOT NULL, connector_id text, method_id text, active integer, "
            + "time_created integer NOT NULL, time_updated integer NOT NULL)"
        XCTAssertEqual(sqlite3_exec(db, create, nil, nil, nil), SQLITE_OK)
        let value = "{\"type\":\"oauth\",\"access\":\"\(access)\",\"expires\":\(Int64(expiresMs))}"
        let insert = "INSERT INTO credential VALUES ('cred_1', 'opencode', 'Personal', '\(value)', NULL, NULL, 1, 0, 0)"
        XCTAssertEqual(sqlite3_exec(db, insert, nil, nil, nil), SQLITE_OK)
    }

    func testReadsSignedInOpenCodeCredentialAndRedactsToken() {
        let dir = NSTemporaryDirectory() + "benson-opencode-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/opencode.db"
        let token = "opencode_access_token_test_1234567890"
        makeCredentialDB(at: path, access: token, expiresMs: (Date().timeIntervalSince1970 + 3600) * 1000)
        let env = [OpenCodeCredentials.dbOverrideEnv: path]

        XCTAssertEqual(OpenCodeCredentials.credentialState(environment: env), .signedIn)
        XCTAssertEqual(OpenCodeCredentials.accessToken(environment: env), token)
        XCTAssertFalse(PrivacyRedactor.redactText("token is \(token) here").contains(token))
    }

    func testMissingExpiredAndEnvKeyStates() {
        let dir = NSTemporaryDirectory() + "benson-opencode-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let missing = [OpenCodeCredentials.dbOverrideEnv: dir + "/nope.db"]
        XCTAssertEqual(OpenCodeCredentials.credentialState(environment: missing), .missing)
        XCTAssertNil(OpenCodeCredentials.accessToken(environment: missing))

        let path = dir + "/opencode.db"
        makeCredentialDB(at: path, access: "expired_token_value_1234567890", expiresMs: (Date().timeIntervalSince1970 - 3600) * 1000)
        let expired = [OpenCodeCredentials.dbOverrideEnv: path]
        XCTAssertEqual(OpenCodeCredentials.credentialState(environment: expired), .expired)
        XCTAssertNil(OpenCodeCredentials.accessToken(environment: expired))

        // OPENCODE_API_KEY overrides the store, even when it is missing.
        let envKey = [OpenCodeCredentials.dbOverrideEnv: dir + "/nope.db", OpenCodeCredentials.keyEnv: "oc_sk_test_key_0001"]
        XCTAssertEqual(OpenCodeCredentials.credentialState(environment: envKey), .signedIn)
        XCTAssertEqual(OpenCodeCredentials.accessToken(environment: envKey), "oc_sk_test_key_0001")
    }

    func testOpenCodeRouteRequestCarriesGoModelAndSupportedEffort() {
        let messages = [ConversationMessage(role: .user, text: "open Safari", imageJPEG: nil, imageBase64: nil, imageWidth: nil, imageHeight: nil)]
        func body(_ effort: ReasoningEffortLevel) -> [String: Any] {
            let payload = LLMRequestPayload(
                systemPrompt: "sys", messages: messages, tier: .vision,
                modelID: OpenCodeCredentials.defaultModel, apiKey: "tok",
                customBaseURL: OpenCodeCredentials.baseURL, reasoningEffort: effort,
                extraHeaders: ["User-Agent": OpenCodeCredentials.userAgent, "x-opencode-session": "ses_test"],
                openCodeGo: true
            )
            return CustomOpenAIClient.shared.buildRequestBody(payload, forceToolChoice: false)
        }
        XCTAssertEqual(OpenCodeCredentials.baseURL, "https://opencode.ai/inference/go/openai/v1")
        XCTAssertEqual(OpenCodeCredentials.defaultModel, "deepseek-v4.1-flash")
        XCTAssertEqual(body(.lowest)["model"] as? String, "deepseek-v4.1-flash")
        XCTAssertEqual(body(.lowest)["reasoning_effort"] as? String, "low")
        XCTAssertEqual(body(.medium)["reasoning_effort"] as? String, "high")
        XCTAssertEqual(body(.max)["reasoning_effort"] as? String, "max")
    }
}
