import Foundation

// The fixture never links Security.framework or the networked shared module.
let fixtureDefaults = UserDefaults(suiteName: "auth-test-\(UUID())")!
typealias CFDictionary = [String: Any]
let kSecClass = "class", kSecClassGenericPassword = "generic"
let kSecAttrService = "service", kSecAttrAccount = "account", kSecAttrSynchronizable = "sync"
let kSecReturnData = "returnData", kSecMatchLimit = "limit", kSecMatchLimitOne = "one"
let kSecValueData = "data", kSecAttrAccessible = "accessible"
let kSecAttrAccessibleAfterFirstUnlock = "shared"
let kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly = "local"
let errSecSuccess: Int32 = 0, errSecItemNotFound: Int32 = 1, errSecInteractionNotAllowed: Int32 = 2
let errSecNotAvailable: Int32 = 3, errSecMissingEntitlement: Int32 = 4, errSecDuplicateItem: Int32 = 5

enum SecurityFixture {
    static var items = [String: Data]()
    static var readFailures = [String: Int32]()
    static var deleteFailures = [String: Int32]()
    static var duplicateOnNextAdd = false
    static func key(_ query: CFDictionary) -> String {
        let account = query[kSecAttrAccount] as! String
        precondition((query[kSecAttrSynchronizable] as? Bool ?? false) == (account == "ytmusic.session.shared"))
        return account
    }
}

func SecItemCopyMatching(_ q: CFDictionary, _ result: inout AnyObject?) -> Int32 {
    let key = SecurityFixture.key(q)
    if let failure = SecurityFixture.readFailures[key] { return failure }
    guard let item = SecurityFixture.items[key] else { return errSecItemNotFound }
    result = item as NSData
    return errSecSuccess
}
func SecItemDelete(_ q: CFDictionary) -> Int32 {
    let key = SecurityFixture.key(q)
    if let failure = SecurityFixture.deleteFailures[key] { return failure }
    return SecurityFixture.items.removeValue(forKey: key) == nil ? errSecItemNotFound : errSecSuccess
}
func SecItemUpdate(_ q: CFDictionary, _ attributes: CFDictionary) -> Int32 {
    let key = SecurityFixture.key(q)
    guard SecurityFixture.items[key] != nil else { return errSecItemNotFound }
    SecurityFixture.items[key] = attributes[kSecValueData] as? Data
    return errSecSuccess
}
func SecItemAdd(_ q: CFDictionary, _ result: UnsafeMutablePointer<AnyObject?>?) -> Int32 {
    let key = SecurityFixture.key(q)
    if SecurityFixture.duplicateOnNextAdd {
        SecurityFixture.duplicateOnNextAdd = false
        SecurityFixture.items[key] = Data()
        return errSecDuplicateItem
    }
    SecurityFixture.items[key] = q[kSecValueData] as? Data
    return errSecSuccess
}

struct SecretRead { let value: String?; let available: Bool }
protocol SecretStoreBridgeImpl { func read(key: String) -> SecretRead }
final class SecretStoreBridge {
    static let shared = SecretStoreBridge()
    private(set) var impl: SecretStoreBridgeImpl!
    func setImpl(value: SecretStoreBridgeImpl) { impl = value }
}
struct YouTubeProfile {
    let profileId, name, handle: String
    let avatar, pageId, dataSyncId, authUser: String?
    let isBrandAccount: Bool
}
struct GoogleAccountSession {
    let accountId, cookie, name, email: String
    let profiles: [YouTubeProfile]
}
final class AccountStore {
    static let shared = AccountStore()
    var rows: [GoogleAccountSession] = []
    var refuseRecord = false
    func accounts() -> [GoogleAccountSession] { rows }
    func activeAccount() -> GoogleAccountSession? { rows.last }
    func activeSelection() -> (account: GoogleAccountSession, profile: YouTubeProfile)? {
        guard let last = rows.last, let channel = last.profiles.first else { return nil }
        return (last, channel)
    }
    func restore() -> Bool {
        guard SecretStoreBridge.shared.impl.read(key: "account_sessions").available else { return false }
        Innertube.shared.cookie = rows.last?.cookie
        return true
    }
    func record(accountId: String, cookie: String, name: String, email: String, profiles: [YouTubeProfile]) -> Bool {
        guard !refuseRecord else { return false }
        rows.append(.init(accountId: accountId, cookie: cookie, name: name, email: email, profiles: profiles))
        return restore()
    }
    func forget(accountId: String) -> Bool {
        rows.removeAll { $0.accountId == accountId }
        return restore()
    }
    func selectExisting(accountId: String, profileId: String) -> Bool { false }
    func step(forward: Bool) -> Bool { false }
    func updateProfileAvatar(accountId: String, profileId: String, avatar: String) -> Bool { false }
}
enum AccountSessionsKt {
    static func sessionIdOf(cookie: String, dataSyncId: String?) -> String { "new" }
    static func profileIdOf(pageId: String?, dataSyncId: String?, name: String) -> String { "profile" }
}
final class Innertube {
    static let shared = Innertube()
    var generation: Int64 = 0
    var scope: String?
    var cookie: String? { didSet { if oldValue != cookie { generation += 1; scope = nil } } }
    func adoptPageScope(pageId: String?, dataSyncId: String?, authUser: String?) {}
}
protocol AuthBridgeDoneCallback { func onResult(ok: Bool, message: String?) }
protocol AuthBridgeIdentityCallback {}
protocol AccountBridgeAccountCallback { func onResult(json: String?, message: String?) }
final class AuthBridge {
    static let shared = AuthBridge()
    var valid = false
    func applyCookie(cookieHeader: String?) -> Bool {
        if let cookieHeader, !hasApiSid(cookieHeader: cookieHeader) { return false }
        Innertube.shared.cookie = cookieHeader
        return true
    }
    func hasApiSid(cookieHeader: String) -> Bool { cookieHeader.hasPrefix("SAPISID=") }
    func adoptSessionScope(pageId: String?, dataSyncId: String?, authUser: String?, visitorData: String?,
                           clientVersion: String?, loggedIn: Bool) {
        Innertube.shared.scope = pageId
        Innertube.shared.generation += 1
    }
    func ensureSession(callback: AuthBridgeDoneCallback) { callback.onResult(ok: valid, message: nil) }
    func sessionGeneration() -> Int64 { Innertube.shared.generation }
    func clearChannelOverride() {}
    func isSessionExpired(message: String?) -> Bool { false }
}
final class AccountBridge {
    static let shared = AccountBridge()
    func account(callback: AccountBridgeAccountCallback) {
        callback.onResult(json: #"{"name":"New","email":"new@example.invalid"}"#, message: nil)
    }
}
enum PageSession {
    static func generation() -> Int64 { Innertube.shared.generation }
    static func reset() {}
}
struct LikeStore { static let shared = LikeStore(); func clear() {} }
struct PartyStore { static let shared = PartyStore(); func accountChanged() {} }
enum PartyAccountCache { static func update(name: String?, email: String?, avatarUrl: String?) {} }
actor PageRequestCoordinator { static let shared = PageRequestCoordinator(); func invalidate() {} }
extension Notification.Name { static let sessionExpired = Self("sessionExpired") }
