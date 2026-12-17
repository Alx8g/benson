import Foundation
import SQLite3

/// Reads the OpenCode CLI's own sign-in on this Mac so Benson can use an
/// OpenCode Go subscription without an API key to paste.
///
/// The OpenCode CLI stores its OAuth credential for the `opencode` integration
/// in `~/.local/share/opencode/opencode.db` (table `credential`, JSON `value`
/// with `access` and `expires`). The store is opened read-only; the token is
/// kept in memory only, sent only to OpenCode's Go inference gateway, and is
/// registered with the privacy redactor so errors never print it.
public enum OpenCodeCredentials {
    public static let baseURL = "https://opencode.ai/inference/go/openai/v1"
    public static let defaultModel = "deepseek-v4.1-flash"
    public static let keyEnv = "OPENCODE_API_KEY"
    public static let dbOverrideEnv = "OPENCODE_DB_PATH"
    public static let userAgent = "Benson-opencode-go/1.0"

    public enum State: Equatable, Sendable {
        case signedIn
        case missing
        case expired
        case unreadable

        public var summary: String {
            switch self {
            case .signedIn: return "Using your OpenCode CLI sign-in (OpenCode Go)"
            case .missing: return "No OpenCode sign-in found. Run `opencode` and sign in to OpenCode Go."
            case .expired: return "OpenCode sign-in expired. Run `opencode` once to refresh it."
            case .unreadable: return "Could not read the OpenCode sign-in. Run `opencode` to sign in again."
            }
        }
    }

    private struct Loaded {
        let state: State
        let token: String?
    }

    /// Where the OpenCode CLI keeps its local credential store.
    public static func databasePath(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        if let override = environment[dbOverrideEnv], !override.isEmpty {
            return (override as NSString).expandingTildeInPath
        }
        let base: String
        if let xdg = environment["XDG_DATA_HOME"], !xdg.isEmpty {
            base = (xdg as NSString).expandingTildeInPath
        } else {
            base = NSHomeDirectory() + "/.local/share"
        }
        return base + "/opencode/opencode.db"
    }

    /// The OAuth access token, or nil when there is no usable sign-in.
    /// `OPENCODE_API_KEY` (a Console personal API key) overrides the store.
    public static func accessToken(environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        if let key = environment[keyEnv], !key.isEmpty { return key }
        return loadFromDatabase(path: databasePath(environment: environment)).token
    }

    public static func credentialState(environment: [String: String] = ProcessInfo.processInfo.environment) -> State {
        if let key = environment[keyEnv], !key.isEmpty { return .signedIn }
        return loadFromDatabase(path: databasePath(environment: environment)).state
    }

    private static func loadFromDatabase(path: String) -> Loaded {
        guard FileManager.default.fileExists(atPath: path) else { return Loaded(state: .missing, token: nil) }
        var handle: OpaquePointer?
        guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db = handle else {
            if let handle { sqlite3_close(handle) }
            return Loaded(state: .unreadable, token: nil)
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 1500)

        let sql = "SELECT value FROM credential WHERE integration_id = 'opencode' AND active = 1 "
            + "ORDER BY time_updated DESC LIMIT 1"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let query = stmt else {
            return Loaded(state: .unreadable, token: nil)
        }
        defer { sqlite3_finalize(query) }
        guard sqlite3_step(query) == SQLITE_ROW, let cString = sqlite3_column_text(query, 0) else {
            return Loaded(state: .missing, token: nil)
        }
        let raw = String(cString: cString)
        guard let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let value = object as? [String: Any] else {
            return Loaded(state: .unreadable, token: nil)
        }
        guard let token = value["access"] as? String, !token.isEmpty else {
            return Loaded(state: .unreadable, token: nil)
        }
        PrivacyRedactor.registerSecret(token)
        if let expires = value["expires"] as? Double, expires / 1000.0 <= Date().timeIntervalSince1970 + 30 {
            return Loaded(state: .expired, token: nil)
        }
        if let expires = value["expires"] as? Int, Double(expires) / 1000.0 <= Date().timeIntervalSince1970 + 30 {
            return Loaded(state: .expired, token: nil)
        }
        return Loaded(state: .signedIn, token: token)
    }
}
