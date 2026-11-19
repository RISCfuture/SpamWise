# Changelog

Release notes for SpamWise. The version headings are what
`Scripts/release-notes.sh` reads, and what the Release workflow attaches to a
GitHub release — so a heading is `## <version>`, matching the tag exactly.

## 1.0

### New

- SpamWise filters junk mail in Apple Mail. Your sender and domain rules,
  your contacts and your own mail history decide first; a language model you
  choose classifies the rest.
- Unwanted mail moves to each account’s own Junk mailbox. Uncertain mail
  stays in your Inbox, flagged for review. SpamWise never deletes mail.
- SpamWise starts in dry run, recording what it would do without changing
  any mail, until you turn mail actions on.
- Correct a decision from the menu bar or the Activity window, and SpamWise
  restores the message and remembers the sender.
- The downloadable edition checks GitHub for new releases on the schedule you
  choose in Settings.
- Corrections say what you want: Good, Unwanted Sender, Unwanted Marketing,
  Spam or Phishing. Unwanted Marketing junks only that kind of mail from a
  sender, such as promotions, and keeps order confirmations. Phishing never
  blocks a sender, and Spam blocks only senders SpamWise verified.
- SpamWise can create four “Train as …” folders in each Apple Mail account.
  Drag mail into one on your iPhone, iPad or Mac to correct it from any
  device, or drag mail SpamWise junked back to your Inbox to mark it Good.
- SpamWise also learns from mail you treat as good: clearing an orange Review
  flag, replying, or reading and keeping a message for 14 days.
- Settings → Rules has a Category Rules tab, and Statistics counts the sender
  preferences you set apart from decisions you changed.
