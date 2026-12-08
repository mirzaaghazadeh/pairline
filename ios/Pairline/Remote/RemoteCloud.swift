import CloudKit
import Foundation

/// Remote mode's doorbell and mailbox: Pairline's public CloudKit database, each record readable only by the iCloud
/// user who wrote it (D-092, D-108). Records hold only sealed payloads; the bridge phone reaches the same records
/// through CloudKit Web Services with a web auth token that this iPhone fetches and sends it over the encrypted link.
enum RemoteCloud {
    static let containerIdentifier = "iCloud.app.pairline.ios"

    /// CloudKit API tokens for web services, one per environment. API tokens are made to be embedded in clients
    /// (CloudKit JS web pages ship theirs); one alone reads nothing: CloudKit also wants the user's web auth token,
    /// which only a signed-in device running Pairline can fetch. Development serves debug builds; Production
    /// (schema deployed 2026-11-26) serves TestFlight builds now (D-092).
    static let developmentAPIToken = "88f1d920f369a9d3976a70aa7d7ddb5ac7faca8b1545f01fc9c2aef5ce435a1b"
    static let productionAPIToken = "77a377504d64d4de8978f7d16bdae9b7758a00ee1c0bdc513e62cf0a087edb0a"

    /// The API token for the environment this build reaches (RemoteFeature.environment).
    static func apiToken(for environment: RemoteInvitation.Environment) -> String {
        environment == .production ? productionAPIToken : developmentAPIToken
    }

    static let mailRecordType = "Mail"

    static var container: CKContainer { CKContainer(identifier: containerIdentifier) }

    /// Fetches a web auth token for the bridge (`CKFetchWebAuthTokenOperation`). The operation runs on the private
    /// database, as it always has; the token it returns serves the public one, never the private one (D-108).
    static func fetchWebAuthToken(apiToken: String = apiToken(for: RemoteFeature.environment)) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            let operation = CKFetchWebAuthTokenOperation(apiToken: apiToken)
            operation.fetchWebAuthTokenResultBlock = { continuation.resume(with: $0) }
            container.privateCloudDatabase.add(operation)
        }
    }
}

enum RemoteCloudError: Error, CustomStringConvertible {
    case accountUnavailable(CKAccountStatus)

    var description: String {
        switch self {
        case .accountUnavailable(let status): return "iCloud account status \(status.rawValue)"
        }
    }
}
