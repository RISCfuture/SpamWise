extension MailScripts {
  /// Deepest mailbox nesting listed or addressed by path.
  static let maximumFolderDepth = 16
  /// Largest number of mailboxes listed across all accounts.
  static let maximumFolders = 1000
  /// Longest mailbox name accepted in a configured path.
  static let maximumFolderNameBytes = 1024

  static let folderHandlers = """
    on listBoxes(boxes, accountID, prefixNames, depth)
        set rows to {}
        if (count of boxes) is 0 then return rows
        if depth ≥ \(maximumFolderDepth) then error "Mailbox nesting limit" number \
    \(MailScriptError.folderLimit.rawValue)
        tell application "Mail"
            repeat with b in boxes
                set names to prefixNames & {name of b}
                set end of rows to {accountID, names}
                set rows to rows & my listBoxes(mailboxes of b, accountID, names, depth + 1)
                if (count of rows) > \(maximumFolders) then error "Mailbox count limit" number \
    \(MailScriptError.folderLimit.rawValue)
            end repeat
        end tell
        return rows
    end listBoxes
    on \(MailHandler.folderList.rawValue)()
        with timeout of \(eventTimeoutSeconds) seconds
            tell application "Mail"
                set rows to {}
                repeat with a in accounts
                    set rows to rows & my listBoxes(mailboxes of a, id of a, {}, 0)
                    if (count of rows) > \(maximumFolders) then error "Mailbox count limit" number \
    \(MailScriptError.folderLimit.rawValue)
                end repeat
                return rows
            end tell
        end timeout
    end \(MailHandler.folderList.rawValue)
    on folderBox(accountID, wantedNames)
        tell application "Mail"
            set accountMatches to (every account whose id is accountID)
            if (count of accountMatches) is not 1 then error "Account unresolved" number \
    \(MailScriptError.folderUnresolved.rawValue)
            set boxes to mailboxes of item 1 of accountMatches
            repeat with wantedName in wantedNames
                set foundBoxes to {}
                repeat with b in boxes
                    considering case
                        if (name of b) is (contents of wantedName) then set end of foundBoxes to \
    contents of b
                    end considering
                end repeat
                if (count of foundBoxes) is not 1 then error "Folder unresolved" number \
    \(MailScriptError.folderUnresolved.rawValue)
                set targetBox to item 1 of foundBoxes
                set boxes to mailboxes of targetBox
            end repeat
            return targetBox
        end tell
    end folderBox
    on \(MailHandler.folderPage.rawValue)(accountID, wantedNames, firstIndex, pageLimit, filtered, \
    sinceDate)
        with timeout of \(eventTimeoutSeconds) seconds
            set targetBox to my folderBox(accountID, wantedNames)
            tell application "Mail"
                if filtered then
                    set candidates to (every message of targetBox whose date received ≥ sinceDate)
                else
                    set candidates to messages of targetBox
                end if
            end tell
            return my pageRows(candidates, firstIndex, pageLimit, true, false)
        end timeout
    end \(MailHandler.folderPage.rawValue)
    on \(MailHandler.inboxStates.rawValue)(accountID, hasBefore, sinceDate, beforeDate)
        with timeout of \(eventTimeoutSeconds) seconds
            set targetBox to my roleBox("\(MailboxRole.inbox.rawValue)", accountID)
            set candidates to my receivedBetween(targetBox, true, sinceDate, hasBefore, beforeDate)
            set total to count of candidates
            if total > \(maximumPageSize) then
                set candidates to items 1 thru \(maximumPageSize) of candidates
                set total to \(maximumPageSize)
            end if
            if total is 0 then return {}
            tell application "Mail"
                set messageIDs to message id of candidates
                set readFlags to read status of candidates
                set flagIndexes to flag index of candidates
            end tell
            set rows to {}
            repeat with position from 1 to total
                set end of rows to {item position of messageIDs, item position of readFlags, ¬
                    item position of flagIndexes}
            end repeat
            return rows
        end timeout
    end \(MailHandler.inboxStates.rawValue)
    on boxesNamed(boxes, leafName, depth)
        set found to {}
        if (count of boxes) is 0 then return found
        if depth ≥ \(maximumFolderDepth) then error "Mailbox nesting limit" number \
    \(MailScriptError.folderLimit.rawValue)
        tell application "Mail"
            repeat with b in boxes
                ignoring case
                    if (name of b) is leafName then set end of found to contents of b
                end ignoring
                set found to found & my boxesNamed(mailboxes of b, leafName, depth + 1)
            end repeat
        end tell
        return found
    end boxesNamed
    on isTrainingBox(b, leafName, parentName)
        tell application "Mail"
            considering case
                if (name of b) is not leafName then return false
                try
                    return (name of container of b) is parentName
                on error
                    return false
                end try
            end considering
        end tell
    end isTrainingBox
    on \(MailHandler.folderCreate.rawValue)(accountID, parentName, leafNames)
        with timeout of \(creationTimeoutSeconds) seconds
            set targetAccount to my accountByID(accountID)
            tell application "Mail" to set boxes to mailboxes of targetAccount
            set conflicts to {}
            set missingNames to {}
            repeat with leafName in leafNames
                set leafText to contents of leafName
                set matches to my boxesNamed(boxes, leafText, 0)
                if (count of matches) is 0 then
                    set end of missingNames to leafText
                else if (count of matches) is not 1 or ¬
                    not my isTrainingBox(item 1 of matches, leafText, parentName) then
                    set end of conflicts to leafText
                end if
            end repeat
            if conflicts is not {} then return conflicts
            tell application "Mail"
                tell targetAccount
                    repeat with leafText in missingNames
                        make new mailbox with properties {name:parentName & "/" & (contents of \
    leafText)}
                    end repeat
                end tell
            end tell
            return {}
        end timeout
    end \(MailHandler.folderCreate.rawValue)
    """
}
