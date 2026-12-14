public import Foundation
public import SpamWiseCore

extension AppleMailAdapter {
  /// Reads the read status and flag of one account's Inbox messages received in a window, in one handler call.
  public func inboxStates(accountID: String, receivedSince: Date, receivedBefore: Date?)
    async throws -> [InboxMessageState]?
  {
    guard !accountID.isEmpty,
      let rows = try await invoke(
        .inboxStates(accountID: accountID, since: receivedSince, before: receivedBefore)
      ).list, rows.count <= MailScripts.maximumPageSize
    else { throw IntegrationError.scriptFailed }
    return try rows.map { row in
      guard let fields = row.list, fields.count == 3, let messageID = fields[0].string,
        case .boolean(let isRead) = fields[1], let flagIndex = fields[2].integer
      else { throw IntegrationError.scriptFailed }
      return InboxMessageState(messageID: messageID, isRead: isRead, flagIndex: flagIndex)
    }
  }

  /// Whether SpamWise recorded setting the orange flag on the message and hasn't removed it since.
  public func recordsOrangeFlag(on identity: MessageIdentity) async throws -> Bool {
    try await hasRecordedReview(removedBy: .clearOrangeFlag, on: identity)
  }

  /// Forgets the orange flag SpamWise set on the message, once the user cleared it or deleted the message.
  public func forgetOrangeFlag(on identity: MessageIdentity) async {
    await record(.applied, of: .clearOrangeFlag, on: identity)
  }

  /// Finds the message in its account's Trash by Message-ID and content, and reads that copy.
  public func trashedCopy(of identity: MessageIdentity) async throws -> MailEnvelope? {
    guard let trashed = try await observedIdentity(of: identity, in: .trash) else { return nil }
    return try await resolve(trashed, scope: .recordedMailbox).envelope
  }
}
