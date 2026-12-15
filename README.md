<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/icon-dark.png">
  <img src="docs/assets/icon-light.png" width="148" alt="Cloudn app icon">
</picture>

# Cloudn

**Paste a link. It handles the rest.**

Cloud-drive shares, short videos, web videos, GitHub and magnet links: parse, preview and download them fast, all in one app.

> English translation of [mengangs/Cloudn](https://github.com/mengangs/Cloudn). Translation status: [TRANSLATION_PROGRESS.md](TRANSLATION_PROGRESS.md).

[![Latest release](https://img.shields.io/github/v/release/mengangs/Cloudn?label=latest&color=b5532f)](https://github.com/mengangs/Cloudn/releases/latest)
[![iOS 17+](https://img.shields.io/badge/iOS-17%2B-1f1e1c?logo=apple)](#installation)
[![SwiftUI](https://img.shields.io/badge/SwiftUI-native-f05138?logo=swift&logoColor=white)](#contributing)
[![CI](https://github.com/mengangs/Cloudn/actions/workflows/ci.yml/badge.svg)](https://github.com/mengangs/Cloudn/actions/workflows/ci.yml)
[![License](https://img.shields.io/badge/license-AGPL--3.0-4b5d4f)](LICENSE)

Free and open source · No ads · No servers · All parsing happens on your phone

[**Download the latest release**](https://github.com/mengangs/Cloudn/releases/latest) · [Supported platforms](#supported-platforms) · [Features](#features) · [FAQ](#faq)

<br>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/screenshots/showcase-dark.jpg">
  <img src="docs/assets/screenshots/showcase-light.jpg" width="100%" alt="Cloudn screenshots: Resolve, post details, Downloads, Me">
</picture>

<sub>Resolve · Post details · Downloads · Me — follows system light / dark mode, with a customizable accent color</sub>

</div>

---

## Why Cloudn

- **One input box is all you need**: copy a link and open the app; shares on the clipboard are detected automatically. Access codes, passcodes, and whole share messages with surrounding text can all be pasted as-is.
- **Fast**: multi-connection chunked downloads with resume. When the screen locks or the app goes to the background, the system keeps downloading and notifies you when it finishes; progress shows on the Lock Screen and in the Dynamic Island.
- **You pick the quality**: Douyin, Bilibili, YouTube, X and others list every available quality, defaulting to the highest original.
- **Videos on any web page too**: for sites without a dedicated parser, open the page in the built-in browser and the playing video is sniffed automatically; pages that only stream via blob can be recorded while playing.
- **Your data stays on your phone**: apart from the platforms' own APIs, Cloudn calls no third-party service (the one exception is Quark / UC Chinese text passcodes, see below, used only with your consent). Login credentials are stored only in the system Keychain.

<details>
<summary><b>More screenshots: iPad, image viewer, settings</b></summary>
<br>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/screenshots/ipad-dark.jpg">
  <img src="docs/assets/screenshots/ipad-light.jpg" width="100%" alt="Downloads on iPad">
</picture>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/screenshots/extras-dark.jpg">
  <img src="docs/assets/screenshots/extras-light.jpg" width="60%" alt="Image viewer and settings">
</picture>

</details>

## Supported platforms

### Cloud-drive shares

| Platform | Without login | With login |
|---|---|---|
| Quark Drive · UC Drive | Browse; download small Quark files and UC files directly | Download any size, save to drive, manage My Drive |
| Baidu Netdisk · Xunlei Drive | Browse | Download (temporarily saves to your drive to get a direct link, deleted right after), save to drive, manage |
| 115 Drive | Browse, download small files | Download large files, save to drive, manage |
| 123Pan · 139 Cloud | Browse | Download, save to drive, manage |
| GuangYa Drive | Download public shares directly | Download even when the sharer disabled login-free downloads, save to drive, manage |
| Lanzou Cloud · Lanzou Cloud Plus | Download directly | Manage My Drive, save to drive (Plus) |
| Aliyun Drive | Browse | Download, save to drive, manage My Drive (resource / backup drive), upload (with instant upload) |
| Google Drive | Browse, download (whole folders; Google Docs / Sheets / Slides are exported to Word / Excel / PowerPoint automatically) | After signing in with Google: manage My Drive, upload, copy files from public shares into your own drive; shares can be set to anyone can view / edit and revoked |
| OneDrive | Browse, download (Personal and Work or School, including password-protected shares) | After signing in with Microsoft: manage My Drive, upload; shares can set who can access / view or edit / expiry / password, and existing shares can be revoked |
| PikPak | — | Browse, download, save to drive, manage My Drive, upload, offline download (magnet / URL / ed2k) |
| Tianyi Cloud | Browse | Download, save to drive, manage My Drive, upload |
| Dropbox | Download (folders as zip) | Browse password-protected shares, manage My Drive, upload, save URLs offline |
| CTFile | Browse, download | — |
| WebDAV (Jianguoyun, NAS, OpenList, etc.) | — | Enter the address and account, then browse, download, upload and manage it like a cloud drive |

**Offline download**: once signed in to Xunlei, 115, 123, GuangYa, Baidu, Quark or PikPak, you can hand a magnet link or URL to the drive's servers to download into your own drive, without using your phone's data ("Offline to drive" on the magnet page, or "Offline download" at the top right of My Drive). Each service limits free accounts by count or space.

Access codes are detected automatically; Xunlei Chinese text passcodes can be pasted directly. OneDrive Personal (1drv.ms) and Work or School (SharePoint) shares are both supported; for password-protected shares, just enter the password. Quark / UC Chinese text passcodes can only be decoded inside the Quark app, so Cloudn can send the passcode text to the third-party "Xinghai" service to get the share link — only the passcode text is sent, no account information. You're asked for consent before first use, and it can be turned off in Settings.

### Short videos and image posts (nearly 50 platforms)

| Region | Platforms |
|---|---|
| China | Douyin, Kuaishou, Xiaohongshu (RED), Bilibili, Weibo, WeChat Channels, WeChat Official Accounts, Zhihu, Toutiao, Xigua Video, AcFun, Baidu Tieba, Douban, Coolapk, Xiaoheihe, Pipixia, Zuiyou, Haokan Video, Weishi, WeSing, Douyin Huoshan, Pear Video, Oasis, Meipai, Pipi Gaoxiao, Xinpianchang, Huya, CCTV, Pixiv, Bangumi |
| International | YouTube, X (Twitter), TikTok, Instagram, Threads, Facebook, Reddit, Pinterest, Tumblr, Imgur, Bluesky, Snapchat, Vimeo, Dailymotion, Twitch, SoundCloud, Medium |

Watermark-free videos and original-resolution images, with Live Photos, animated images, multi-part videos and collections supported. Some platforms show more after login (e.g. Bilibili 1080P+, Xiaohongshu, Zhihu, WeChat Channels, and Threads posts behind the login wall).

### Other links

- **Any web page**: the built-in browser sniffs mp4 / m3u8 / audio, showing each video's size, duration and quality before you download. Choose **Open Browser** on Resolve to search DuckDuckGo or enter a URL. Use the **More** menu to go home, share a page or open web bookmarks. Pages bookmarked here also open in the browser from Resolve.
- **GitHub**: repositories, releases and raw links; browse folders and download assets, with private repositories and download mirrors supported.
- **Magnet / BT**: magnet links or .torrent files; pick the files to download, verified piece by piece.
- **Direct links**: direct file links and m3u8 (including AES-128 encrypted).

## Features

### Resolve

- **Batch**: paste many links at once; YouTube playlists, Bilibili collections / multi-part videos, SoundCloud playlists and **Douyin / Kuaishou creator profiles** can be added to downloads in one go, with unwanted items unchecked.
- **Quality selection**: every quality at a glance, with size and resolution; highest quality by default.
- **Subtitles**: save YouTube and Bilibili CC subtitles as SRT with one tap; they appear in the download list alongside the video.
- **Web recording**: for videos that only play in a web page (MSE / blob), start recording and play to save it; even recording from the middle produces an MP4 with correct timestamps.

**Browser ad blocking** is on by default. It filters third-party scripts, images and styles from a local list of ad networks. It leaves media and streaming requests alone, so some video ads may still play. If a player needs a blocked script, choose **More → Allow Ads on [hostname]**. Cloudn remembers that exact host on this device and reloads the page. Switch the same option off to restore blocking, or use **Block Ads** to change the global setting. Finish recording before changing either setting. In **Settings → Ad Blocker → Website Exceptions**, enter a hostname or paste a link to add a site. Tap the minus button or swipe left to remove one.

**Tabs** are available from the numbered button next to More. Choose **New Tab** to open another page, tap a tab to switch, or use **Close All** to start fresh. Closing the browser saves your open tabs and selection. Reopening loads the selected page first. Websites cannot create tabs through this control. Finish recording before switching tabs.

**More → History** lets you search and reopen the last 100 distinct pages in the built-in browser. Swipe left to delete one, use **Clear All** to remove every entry, or turn off **Save Browsing History**. Open tabs, Resolve recents and bookmarks are separate.

### Downloads

- Multi-connection downloads support resuming. Cloudn can refresh expired links when the original source is available.
- **Expired browser m3u8 link?** Keep the failed or paused task, reopen the video and tap the fresh stream in Found Media. When the page and stream identifiers match, Cloudn updates the same task and checks the playlist before reusing saved segments. Different qualities or unrelated videos can start separate tasks.
- Keeps downloading in the background and on the Lock Screen, with a notification when done; Live Activities on the Lock Screen and in the Dynamic Island.
- Global speed limit, retry count, per-platform connection count, network proxy.
- m3u8 / TS converted to MP4 automatically; separate audio and video tracks (e.g. Bilibili) merged losslessly into one file.
- Folders and collections are grouped into collapsible sections on the Downloads page.
- Finished files are in the Files app → On My iPhone → Cloudn; they can also be saved to Photos with one tap, or moved automatically to any folder such as iCloud Drive.

### Cloud drives

- **Save to My Drive**: single items, multiple selections or whole folders, picking the destination folder level by level.
- **My Drive**: browse, download, upload (with instant upload), new folder, rename, move, delete, create share links, check storage.
- **Multiple accounts**: sign in to several accounts on the same drive; batch downloads rotate accounts for fetching links, and large files can download chunks from several accounts at once.
- **Login status at a glance**: a dot next to each account — green when valid, red when expired.

### Convenience

- Share extension: "Share → Cloudn" from Safari or WeChat to resolve directly.
- Bookmarks and recent history; long-press the Home Screen icon for "Paste and Resolve"; `cloudn://resolve?text=<link>` for Shortcuts.
- Online playback, image viewer and text preview, so you can take a look before downloading.
- Light / dark / follow system, custom accent color, outline or solid platform icons.
- Account credentials can be exported as a passphrase-encrypted backup and imported on a new device.
- In-app update check, with direct download of the new IPA.

## Installation

Cloudn is not on the App Store. You can install it as follows:

1. Download the latest `Cloudn-vX.Y.Z.ipa` from [Releases](https://github.com/mengangs/Cloudn/releases/latest) (`SHA256SUMS.txt` is attached for verification). For early builds, grab `Cloudn-unsigned-ipa` from the Artifacts of the latest successful run in [Actions](https://github.com/mengangs/Cloudn/actions).
2. The IPA is unsigned; sign and install it with AltStore, SideStore, Sideloadly, TrollStore or similar. Requires iOS 17 or later.
3. **SideStore / AltStore source**: add the source URL directly to receive updates, or after installing, import it with one tap in the app under Settings › Updates › Add sideload source:
   ```text
   https://raw.githubusercontent.com/mengangs/Cloudn/main/altstore.json
   ```
4. Later, Settings › Check for Updates in the app will also tell you about new versions, which you can download directly.

> With some enterprise certificates / re-signed installs, the system doesn't let the app access external folders. If choosing a folder under "Save finished files to" does nothing, tap "Select" on the Downloads page, check the files, and export them with "Save to Files".

You can also build it yourself: open `Cloudn.xcodeproj` in Xcode 16, choose your development team, and run.

## Privacy

See the full [Privacy Policy](PRIVACY.md).

- All parsing happens on the phone, talking directly to each platform's own APIs; there is no Cloudn server and no data is collected.
- Login information is stored only in the system Keychain; web logins use a separate session that isn't shared with Safari.
- YouTube signatures and fallback parsing for a few platforms run locally on the phone in JavaScriptCore / a hidden web view.
- WeChat Channels is parsed through Tencent's own Yuanbao API, which requires you to sign in to a Yuanbao account.
- Google Drive / OneDrive use official OAuth login; tokens are stored only in the Keychain, and access can be revoked at any time in your Google / Microsoft account settings.
- Quark / UC Chinese text passcodes are the only place a third-party service ("Xinghai") is used: the passcode text is sent only after you agree, never account information, and it can be turned off at any time in Settings › Resolving.

## FAQ

<details>
<summary><b>Why do some drives require login to download?</b></summary>

Baidu, Xunlei, 115 (large files) and others don't give download links to signed-out users. After you sign in, Cloudn temporarily saves the file to your drive to get a direct link and deletes it as soon as the download starts, so it doesn't use your space. Aliyun Drive shares also require login to download, but don't need saving to your drive.
</details>

<details>
<summary><b>What if video parsing fails?</b></summary>

First make sure the link opens in a browser. Some content requires signing in to the platform (under Me › Accounts). If it still fails, tap "Sniff in web page" to open the page in the built-in browser; once it plays, the video can be captured.
</details>

<details>
<summary><b>Are Youku, iQIYI or Tencent Video supported?</b></summary>

No. These long-form video platforms use DRM encryption and can't be downloaded; live streams aren't supported yet either.
</details>

<details>
<summary><b>Where are downloaded files?</b></summary>

Files app → On My iPhone → Cloudn. You can also set them to move automatically to another folder when finished, such as iCloud Drive, under Settings › Downloads.
</details>

<details>
<summary><b>The Instagram login page is blank?</b></summary>

Instagram rejects some VPN / data-center connections outright (returning a blank 429 page), and the app shows "This network was rejected by the site". Switch to another server or a home network and sign in again; this isn't something the app can work around.
</details>

<details>
<summary><b>Can Douyin downloads saved to Photos be named after the creator?</b></summary>

Yes. In Settings › Resolving, turn on "Name Douyin files as nickname_DouyinID_publish time", and downloaded files and those saved to Photos will use that format.
</details>

<details>
<summary><b>Does downloading continue in the background?</b></summary>

Yes. Regular files are handed to the system's background downloads and continue even when locked, with a notification when done. m3u8 and magnet downloads need the app to stay in the foreground.
</details>

## Contributing

<details>
<summary>Project layout and local testing</summary>

```
Cloudn.xcodeproj        Xcode project (synchronized folders; new files are added automatically)
Cloudn/                 SwiftUI app: App (global state), Services, Views, Assets
CloudnShare/            Share extension
CloudnWidget/           Live Activities (Lock Screen and Dynamic Island)
CloudnKit/              UI-independent core Swift package; builds and tests on Linux
  Share/                Cloud-drive link detection and parsing, save to drive, My Drive
  Video/                Short-video platform parsers
  Download/             Chunked download engine, HLS, TS remuxing, BT
  Support/              HTTP, JSON, hashing and crypto
design/                 Generator scripts for the app icon and platform icons
docs/assets/            Images for the README
```

```bash
cd CloudnKit
python3 Tests/Server/test_server.py 8765 &
CLOUDN_TEST_SERVER=http://127.0.0.1:8765 swift test
```

On every push, CI runs the tests on Linux / macOS and builds an unsigned IPA; a daily live check also uses real links to verify that international platform parsing still works.
</details>

Issues reporting broken platforms or new feature requests are welcome; please include the failing link (redacted is fine) and the app version.

## License and acknowledgements

Cloudn is released under the [GNU AGPL-3.0](LICENSE).

Cloudn is an independently developed app with no affiliation with the YunX project or its author; however, parts of its cloud-drive and video-platform protocol implementations reference the open-source project [YunX](https://github.com/CYQawa/YunX) (AGPL-3.0). In accordance with that license, Cloudn's source code is likewise released under AGPL-3.0, and the relevant file headers note their sources.

Google Drive share parsing references [gdown](https://github.com/wkentaro/gdown) (MIT License, Copyright (c) 2015 Kentaro Wada); Aliyun Drive (including device signing for personal drives), OneDrive Work or School shares, PikPak, Tianyi Cloud, Dropbox, WebDAV, and Xunlei / 115 / 123 / GuangYa offline downloads reference [OpenList](https://github.com/OpenListTeam/OpenList) (AGPL-3.0); CTFile references [netdisk-fast-download](https://github.com/qaiu/netdisk-fast-download) (MIT License); Baidu offline download references [BaiduPCS-Go](https://github.com/qjfoidnh/BaiduPCS-Go) (Apache-2.0); the Quark offline download protocol references [qrypt](https://github.com/yinzhenyu-su/qrypt) and [QuarkPlusPlus](https://github.com/TabNahida/QuarkPlusPlus).

Other video platform parsers reference [ParseHub](https://github.com/z-mio/ParseHub) (MIT License, Copyright (c) 2024 梓澪), [parse-video](https://github.com/wujunwei928/parse-video) (MIT License, Copyright (c) 2022 wujunwei928) and [yt-dlp](https://github.com/yt-dlp/yt-dlp) (Unlicense); the YouTube signature solver scripts come from yt-dlp-ejs (Unlicense, bundling meriyah / ISC and astring / MIT).

- Outline platform icons are adapted from [Arcticons](https://github.com/Arcticons-Team/Arcticons) (CC BY-SA 4.0; Aliyun Drive is also taken from it); 115, GuangYa, Lanzou Cloud, Lanzou Plus, AcFun, Google Drive, OneDrive and other later-added platforms were drawn by this project to the same spec (CC BY-SA 4.0)
- Among the solid platform icons, Baidu, Bilibili, Douyin, Kuaishou, Weibo, Xiaohongshu, Pixiv, GitHub and Google Drive come from [Simple Icons](https://simpleicons.org) (CC0 1.0); the rest were drawn by this project (CC BY-SA 4.0)
- The title font is a subset of [Noto Serif SC](https://github.com/notofonts/noto-cjk) (SIL Open Font License 1.1)
- Platform names and logos belong to their owners and are used only to identify sources

## Disclaimer

This project is for personal learning and technical exchange only and may not be used commercially. Only parse content you have the right to access, and comply with each platform's terms of service and local laws and regulations. Platform APIs may stop working as the platforms change them.
