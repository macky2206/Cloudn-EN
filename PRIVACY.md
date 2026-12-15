# Cloudn Privacy Policy

Effective date: 2026-12-15

---

Cloudn is an open-source iOS app ([source code](https://github.com/mengangs/Cloudn), AGPL-3.0) for resolving and downloading cloud-drive shares, short videos and web videos, and for managing your own cloud drives. This policy explains how Cloudn handles your information.

### Summary

**Cloudn has no servers of its own and does not collect, upload or sell any personal information.** All resolving, downloading and drive operations run on your device, which talks directly to the respective service (for example Baidu Netdisk, OneDrive or Google Drive).

### 1. Data stored on your device

- **Sign-in credentials** (cookies, access tokens and refresh tokens) for accounts you sign in to within Cloudn are stored only in the iOS Keychain and are never sent to the developer or any third party. Signing out removes them.
- **Downloaded files, bookmarks, recent history and settings** stay in the app's sandbox on your device and are deleted with the app.
- **Browsing history** is enabled by default. The built-in browser stores the titles, full URLs (which may contain search terms or private links) and visit times of up to 100 distinct pages locally. Under More → History, you can stop saving new pages, swipe to remove individual entries or clear the list. Clearing this list leaves cookies, website data, bookmarks and Resolve recents intact.
- **Open tabs** are saved locally, including page titles, full addresses and the selected tab, even when browsing history is off. Use the numbered tabs button to close individual tabs or choose Close All. Reopening the browser reloads the selected page.
- **Diagnostic logs** are kept on the device for troubleshooting and leave it only if you explicitly copy and share them. Download addresses may contain private links. Review logs before sharing.

### 2. Communication with third parties

- **The services you use**: Cloudn contacts each service's own servers directly and sends only what is needed to perform the action you requested (such as a share link, its passcode, or your credentials for that service). Those services process data under their own privacy policies.
- **GitHub**: "Check for updates" reads this project's public release information on GitHub, and updates are downloaded from GitHub.
- **"Xinghai" passcode service**: to resolve a Quark/UC text passcode, Cloudn sends **only the passcode text** to this third-party service, and only after you consent; no account information is sent. You can turn this off in Settings › Resolving. This is the only non-platform third-party service Cloudn uses.
- Cloudn contains no advertising, analytics or crash-reporting SDKs.

### 3. Google user data

If you choose to sign in with Google to manage your own Google Drive:

- **Scope**: Cloudn requests `https://www.googleapis.com/auth/drive` solely to provide the user-facing features you initiate in the app: browsing, downloading, uploading, creating folders, renaming, moving and deleting your files, creating or removing sharing permissions, and showing your storage usage.
- **Storage**: access and refresh tokens returned by Google are stored only in your device's Keychain; file contents are saved on your device only when you choose to download them.
- **No sharing or transfer**: Cloudn does not transfer your Google user data to the developer or any third party, does not use it for advertising, does not sell it, and does not use it to train any AI/ML models.
- Cloudn's use and transfer of information received from Google APIs adheres to the [Google API Services User Data Policy](https://developers.google.com/terms/api-services-user-data-policy), including the Limited Use requirements.

### 4. Microsoft user data

If you sign in with a Microsoft account to manage your own OneDrive, Cloudn requests `Files.ReadWrite.All`, `offline_access` and `User.Read` solely to provide the file-management and sharing features you initiate and to show your account name. Tokens are stored only in your device's Keychain and are never sent to the developer or any third party.

### 5. Revoking access and deleting data

- Sign out of the account on Cloudn's "Me" tab to delete the stored credentials from your device.
- You can revoke Cloudn's access at any time:
  - Google: <https://myaccount.google.com/permissions>
  - Microsoft: <https://account.live.com/consent/Manage> (work or school accounts: <https://myapps.microsoft.com>)
- Deleting the app removes all data in its sandbox; sign out first to clear Keychain credentials.

### 6. Children

Cloudn is not directed to children under 13 and does not knowingly collect information from children.

### 7. Changes

Changes to this policy will be made in this file with an updated effective date; the history is visible in the GitHub commit log.

### 8. Contact

Questions: open an issue at <https://github.com/mengangs/Cloudn/issues>
