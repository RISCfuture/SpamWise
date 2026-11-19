public import Foundation
public import SpamWiseCore

extension AppleMailAdapter {
  private static let folderListRereads = 5

  private static func isAddressable(_ folder: MailFolder) -> Bool {
    !folder.accountID.isEmpty && !folder.path.isEmpty
      && folder.path.count <= MailScripts.maximumFolderDepth
      && folder.path.allSatisfy {
        !$0.isEmpty && $0.utf8.count <= MailScripts.maximumFolderNameBytes
      }
  }
  private static func uniqueFolders(named leaves: [String], in listed: [MailFolder])
    -> [MailFolder]?
  {
    let resolved = leaves.compactMap { leaf in
      let matches = listed.filter { $0.path.last == leaf }
      return matches.count == 1 ? matches.first : nil
    }
    return resolved.count == leaves.count ? resolved : nil
  }
  /// Lists exact mailbox paths without fetching message content.
  public func folders() async throws -> [MailFolder] {
    guard let rows = try await invoke(.folders).list, rows.count <= MailScripts.maximumFolders
    else { throw IntegrationError.scriptFailed }
    return try rows.map { row in
      guard let fields = row.list, fields.count == 2, let account = fields[0].string,
        let names = fields[1].list, !names.isEmpty,
        names.count <= MailScripts.maximumFolderDepth, names.allSatisfy({ $0.string != nil })
      else { throw IntegrationError.scriptFailed }
      return MailFolder(accountID: account, path: names.compactMap(\.string))
    }
  }
  /// Reads one selected folder page; unresolved or renamed paths remain untouched.
  public func folderPage(_ folder: MailFolder, offset: Int, limit: Int, since: Date? = nil)
    async throws -> MailPage
  {
    guard Self.isAddressable(folder) else { throw IntegrationError.folderUnresolved }
    return try Self.decodePage(
      await invoke(.folderPage(folder, offset: offset, limit: limit, since: since)),
      accountID: folder.accountID,
      mailbox: folder.path.last,
      offset: offset,
      limit: limit
    )
  }

  /**
   Creates `leaves` as mailboxes of `parent` inside one account, keeping those that already exist.

   Nothing is created when a leaf is also the name of the account's Inbox or Junk mailbox, or
   of any of its mailboxes outside `parent`, because a message's identity records only its
   mailbox's own name. Each folder is returned as Mail lists it, which for an account's mailboxes
   is usually the leaf alone. Mail may list new IMAP folders late, so the list is read again,
   with a growing delay, until every folder appears.
   */
  public func createFolders(accountID: String, parent: String, leaves: [String]) async throws
    -> [MailFolder]
  {
    guard Set(leaves).count == leaves.count,
      leaves.allSatisfy({ Self.isAddressable(MailFolder(accountID: accountID, path: [parent, $0])) }
      ),
      !leaves.contains(where: { $0.contains("/") }), !parent.contains("/")
    else { throw IntegrationError.folderUnresolved }
    return try await interactively {
      let reserved = try await destinations(accountID: accountID).specialMailboxNames
      if let leaf = leaves.first(where: { leaf in
        reserved.contains { $0.caseInsensitiveCompare(leaf) == .orderedSame }
      }) {
        throw IntegrationError.folderNameInUse(leaf)
      }
      guard
        let conflicts = try await invoke(
          .createFolders(accountID: accountID, parent: parent, leaves: leaves)
        ).list?.compactMap(\.string)
      else { throw IntegrationError.scriptFailed }
      if let conflict = conflicts.first { throw IntegrationError.folderNameInUse(conflict) }
      var delay = folderListRetryDelay
      for _ in 0..<Self.folderListRereads {
        let listed = try await folders().filter { $0.accountID == accountID }
        if let resolved = Self.uniqueFolders(named: leaves, in: listed) { return resolved }
        try await Task.sleep(for: delay)
        delay *= 2
      }
      throw IntegrationError.folderUnresolved
    }
  }
}
