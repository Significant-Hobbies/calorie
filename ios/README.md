# Calorie for iPhone and iPad

A native SwiftUI nutrition journal for iOS 17 and later. Sign in with Apple opens the journal. Daily logging works offline and the private CloudKit database syncs the journal across the owner’s devices.

## Local checks

```bash
./scripts/check.sh
```

From the repository root, `pnpm quality:native` selects an available iPhone
simulator, runs the same tests and Release build, and enforces the checked-in
production Swift coverage floor. CI runs this command on macOS.

## Personal-team archive

```bash
CALORIE_ARCHIVE_PATH=/private/tmp/Calorie.xcarchive ./scripts/archive.sh
```

The script is locked to personal team `8F7LXHTJZR`, verifies the local signature, and contains no upload step.

## Upgrading a journal

On the same iPhone, sign in with Apple to open the existing journal. Use **You → iCloud → Set up sync** to confirm the Apple Account in iPhone Settings. Use the same iCloud account that held any existing Calorie backups.

Before upgrading, export a JSON backup from **You → Your data → Export journal** on the old iPhone. If the old journal is present only in the previous sync service, first restore it in the previous build and export it there. The new build can import that native JSON backup or merge a version 2 legacy journal backup. It syncs through iCloud after import.

## Device-only checks before submission

- Complete one-handed iPhone logging plus the primary journal, account, and data-transfer flows on physical iPhone and iPad hardware.
- Verify largest Dynamic Type, VoiceOver chart summaries, Light/Dark/System, and Reduce Motion on hardware.
- Verify Sign in with Apple, Keychain persistence, credential revocation, offline logging, and restoration on a second iOS device signed into the same iCloud account. Check that an iCloud account switch leaves the local journal intact and pauses sync.
- Confirm final screenshots, support/privacy URLs, age rating, nutrition/medical disclaimers, and App Privacy answers in App Store Connect before upload.
