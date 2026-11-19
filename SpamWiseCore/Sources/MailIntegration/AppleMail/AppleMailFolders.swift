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
   of any other of its mailboxes, because a message's identity records only its mailbox's
   own name. Mail may list new IMAP folders late, so the list is read again, with a growing
   delay, until every folder appears.
   */
  public func createFolders(accountID: String, parent: String, leaves: [String]) async throws
    -> [MailFolder]
  {
    let wanted = leaves.map { MailFolder(accountID: accountID, path: [parent, $0]) }
    guard Set(leaves).count == leaves.count, wanted.allSatisfy(Self.isAddressable),
      !leaves.contains(where: { $0.contains("/") }), !parent.contains("/")
    else { throw IntegrationError.folderUnresolved }
    return try await interactively {
      let reserved = try await destinations(accountID: accountID).specialMailboxNames
      var listed = try await folders().filter { $0.accountID == accountID }
      for folder in wanted {
        let leaf = folder.path[1]
        guard !reserved.contains(where: { $0.caseInsensitiveCompare(leaf) == .orderedSame }),
          !listed.contains(where: {
            $0 != folder && $0.path.last?.caseInsensitiveCompare(leaf) == .orderedSame
          })
        else { throw IntegrationError.folderNameInUse(leaf) }
      }
      let missing = wanted.filter { !listed.contains($0) }
      guard !missing.isEmpty else { return wanted }
      _ = try await invoke(
        .createFolders(accountID: accountID, parent: parent, leaves: missing.map { $0.path[1] })
      )
      var delay = folderListRetryDelay
      for _ in 0..<Self.folderListRereads {
        listed = try await folders().filter { $0.accountID == accountID }
        if wanted.allSatisfy(listed.contains) { return wanted }
        try await Task.sleep(for: delay)
        delay *= 2
      }
      throw IntegrationError.folderUnresolved
    }
  }
}
