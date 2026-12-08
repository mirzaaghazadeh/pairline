#if DEBUG
import CloudKit
import UIKit
import UserNotifications

/// Phase 0 of remote mode (D-092), debug builds only: proves that a record written through CloudKit Web Services by
/// a non-Apple client wakes a suspended iPhone. `-PairlineRemoteSpike public` picks a random mailbox ID (written to
/// `Library/Caches/remote-spike-mailbox.txt`), saves a query subscription on it in the public database (record
/// creation only, the sealed text inside the push), registers for remote notifications, and writes two web auth
/// tokens, fetched one after the other, to `remote-spike-token.txt` and `remote-spike-token-spare.txt` for
/// `protocol/tools/cloudkit_mailbox.py`, which a Mac copies off with `xcrun devicectl device copy from`. The tokens are
/// never logged. `-PairlineRemoteSpike report` writes when each delivered notification arrived (and the record it
/// names) to `remote-spike-deliveries.json`, then clears them, so a Mac without the iPhone's system log can time the
/// pushes. `-PairlineRemoteSpike clear` removes the subscription and the files. `-PairlineRemoteSpikeAPIToken <token>`
/// mints the tokens with another API token (a build signed for iCloud Production needs the Production one). Each step
/// is also written to `remote-spike-status.txt`, without secrets. The private database's variants are gone: Apple
/// refuses it to these tokens (D-108).
enum RemoteSpike {
    private static func cacheFile(_ name: String) -> URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent(name)
    }

    static var tokenFile: URL { cacheFile("remote-spike-token.txt") }
    static var spareTokenFile: URL { cacheFile("remote-spike-token-spare.txt") }
    static var deliveriesFile: URL { cacheFile("remote-spike-deliveries.json") }
    static var statusFile: URL { cacheFile("remote-spike-status.txt") }

    private static var apiToken = RemoteCloud.developmentAPIToken

    static func runIfRequested() {
        let args = ProcessInfo.processInfo.arguments
        guard let index = args.firstIndex(of: "-PairlineRemoteSpike"), index + 1 < args.count else { return }
        let step = args[index + 1]
        if let i = args.firstIndex(of: "-PairlineRemoteSpikeAPIToken"), i + 1 < args.count {
            apiToken = args[i + 1]
        }
        try? FileManager.default.removeItem(at: statusFile)
        Task.detached { await run(step) }
    }

    private static func note(_ text: String) {
        log.info("remote", "Spike: \(text)")
        let line = Data("\(Date().timeIntervalSince1970) \(text)\n".utf8)
        if let handle = try? FileHandle(forWritingTo: statusFile) {
            handle.seekToEndOfFile()
            handle.write(line)
            try? handle.close()
        } else {
            try? line.write(to: statusFile)
        }
    }

    private static func run(_ step: String) async {
        note("step \(step), \(apiToken == RemoteCloud.developmentAPIToken ? "Development" : "other") API token")
        do {
            let status = try await RemoteCloud.container.accountStatus()
            guard status == .available else { throw RemoteCloudError.accountUnavailable(status) }
            if step == "clear" {
                try await clear()
                return
            }
            if step == "report" {
                try await report()
                return
            }
            let granted = try await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound, .badge])
            note("notifications allowed: \(granted)")
            await MainActor.run { UIApplication.shared.registerForRemoteNotifications() }
            guard step == "public" else { throw CKError(.invalidArguments) }
            try await savePublicSubscription()
            note("subscription \(step) saved")
            for file in [tokenFile, spareTokenFile] {
                let started = Date()
                let token = try await RemoteCloud.fetchWebAuthToken(apiToken: apiToken)
                try Data(token.utf8).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                note("web auth token fetched in \(Int(Date().timeIntervalSince(started) * 1000)) ms (\(token.count) characters)")
            }
        } catch {
            note("failed: \(error)")
        }
    }

    /// When each delivered notification arrived, what kind of CloudKit notification it was and which record it names
    /// (query subscriptions only), and whether the payload field rode along. Never the payload itself.
    private static func report() async throws {
        let center = UNUserNotificationCenter.current()
        let delivered = await center.deliveredNotifications()
        var rows: [[String: Any]] = []
        for item in delivered {
            let userInfo = item.request.content.userInfo
            var row: [String: Any] = ["delivered": item.date.timeIntervalSince1970]
            if let ck = CKNotification(fromRemoteNotificationDictionary: userInfo) {
                row["type"] = ck.notificationType.rawValue
                row["subscription"] = ck.subscriptionID ?? ""
                if let query = ck as? CKQueryNotification {
                    row["record"] = query.recordID?.recordName ?? ""
                    row["reason"] = query.queryNotificationReason.rawValue
                    row["payloadInPush"] = query.recordFields?[sealedField] != nil
                }
            } else {
                row["type"] = -1
            }
            rows.append(row)
        }
        rows.sort { ($0["delivered"] as? Double ?? 0) < ($1["delivered"] as? Double ?? 0) }
        let json = try JSONSerialization.data(withJSONObject: ["reportedAt": Date().timeIntervalSince1970,
                                                               "deliveries": rows], options: [.prettyPrinted])
        try json.write(to: deliveriesFile, options: .atomic)
        center.removeAllDeliveredNotifications()
        note("reported \(rows.count) delivered notifications")
    }

    private static func notificationInfo(desiredKeys: [String]? = nil) -> CKSubscription.NotificationInfo {
        let info = CKSubscription.NotificationInfo()
        info.title = "Pairline"
        info.alertBody = "Remote mode test"
        info.soundName = "default"
        info.shouldSendMutableContent = true
        info.desiredKeys = desiredKeys
        return info
    }

    /// A fresh random mailbox ID (written to `remote-spike-mailbox.txt` for the Mac) and a
    /// query subscription that fires only for new `Mail` records with that mailbox written by this same iCloud user.
    private static func savePublicSubscription() async throws {
        let container = RemoteCloud.container
        let user = try await container.userRecordID()
        let mailbox = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
        let predicate = NSPredicate(format: "mailbox == %@ AND creatorUserRecordID == %@",
                                    mailbox, CKRecord.Reference(recordID: user, action: .none))
        let sub = CKQuerySubscription(recordType: RemoteCloud.mailRecordType, predicate: predicate,
                                      subscriptionID: publicSubscriptionID, options: [.firesOnRecordCreation])
        // A push can't carry a BYTES field ("unsupported field type in notification"), so the sealed payload rides
        // along as base64 text in `sealed`.
        sub.notificationInfo = notificationInfo(desiredKeys: [sealedField])
        let (saved, _) = try await container.publicCloudDatabase.modifySubscriptions(saving: [sub], deleting: [])
        for (_, result) in saved { if case .failure(let error) = result { throw error } }
        try Data(mailbox.utf8).write(to: mailboxFile, options: .atomic)
    }

    static let publicSubscriptionID = "to-phone-public"
    static let sealedField = "sealed"
    static var mailboxFile: URL { cacheFile("remote-spike-mailbox.txt") }

    private static func clear() async throws {
        _ = try? await RemoteCloud.container.publicCloudDatabase.modifySubscriptions(
            saving: [], deleting: [publicSubscriptionID])
        for file in [tokenFile, spareTokenFile, deliveriesFile, statusFile, mailboxFile] {
            try? FileManager.default.removeItem(at: file)
        }
        note("cleared")
    }
}
#endif
