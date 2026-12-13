# Translating Cloudn to English

Progress: [TRANSLATION_PROGRESS.md](TRANSLATION_PROGRESS.md). Tool: `tools/i18n.py`.

## Rules

Translate:
- comments and doc comments
- UI text: labels, titles, buttons, toasts, alerts, accessibility labels
- error messages (`CloudnError("…")`) and log messages
- docs: README, PRIVACY, release notes, altstore.json descriptions

Keep in Chinese (the code depends on them):
- regexes and `contains`/`hasPrefix`/`==` checks against Chinese page text or server responses
  (e.g. `访问码|提取码|密码`, `msg.contains("验证码")`)
- request payloads, headers or form values a server expects in Chinese
- test fixture data that stands in for real server/page content
- the bundled font license and anything inside third-party scripts

When a translated string is asserted in a test, update the test's expected value to match.
Use the glossary for platform names so the UI stays consistent.

## Glossary

### Cloud drives
| Chinese | English |
|---|---|
| 夸克网盘 | Quark Drive |
| UC 网盘 | UC Drive |
| 迅雷网盘 | Xunlei Drive |
| 百度网盘 | Baidu Netdisk |
| 139 网盘 | 139 Cloud |
| 123 云盘 | 123Pan |
| 115 网盘 | 115 Drive |
| 光鸭云盘 | GuangYa Drive |
| 蓝奏云 | Lanzou Cloud |
| 蓝奏云优享版 | Lanzou Cloud Plus |
| 阿里云盘 | Aliyun Drive |
| Google 云端硬盘 | Google Drive |
| 天翼云盘 | Tianyi Cloud |
| 城通网盘 | CTFile |

### Video / social platforms
| Chinese | English |
|---|---|
| 抖音 | Douyin |
| 抖音火山版 | Douyin Huoshan |
| 小红书 | Xiaohongshu (RED) |
| 快手 | Kuaishou |
| 微博 | Weibo |
| 哔哩哔哩 | Bilibili |
| 今日头条 | Toutiao |
| 百度贴吧 | Baidu Tieba |
| 微信公众号 | WeChat Official Accounts |
| 微信视频号 | WeChat Channels |
| 豆瓣 | Douban |
| 酷安 | Coolapk |
| 皮皮虾 | Pipixia |
| 最右 | Zuiyou |
| 知乎 | Zhihu |
| X（Twitter） | X (Twitter) |
| 西瓜视频 | Xigua Video |
| 好看视频 | Haokan Video |
| 微视 | Weishi |
| 全民K歌 | WeSing |
| 梨视频 | Pear Video |
| 绿洲 | Oasis |
| 美拍 | Meipai |
| 皮皮搞笑 | Pipi Gaoxiao |
| 新片场 | Xinpianchang |
| 虎牙 | Huya |
| 央视网 | CCTV |
| 小黑盒 | Xiaoheihe |
| 元宝 | Yuanbao |

### Terms
| Chinese | English |
|---|---|
| 分享链接 | share link |
| 提取码 / 访问码 | access code |
| 口令 | passcode (Chinese text passcode) |
| 解析 | resolve (tab: "Resolve", settings section: "Resolving") |
| 转存 | save to drive |
| 免转存下载 | download without saving |
| 直链 | direct link |
| 离线下载 | offline download |
| 磁力 | magnet |
| 侧载 | sideload |
| 软件源 | source (SideStore/AltStore) |
| 「我的」页 | the "Me" tab |
| 「下载」页 | the "Downloads" tab |
| 我的网盘 | My Drive |
| 收藏 | Bookmarks |
| 嗅探 | sniff |
| 灵动岛 | Dynamic Island |
| 合轨 | mux (merge audio/video) |
| 分片 | chunk |
| 断点续传 | resumable downloads |
| 图形验证码 | captcha |
| 短信验证码 | SMS code |
| 实况照片 | Live Photo |
| 合集 | collection |
| 主页 | profile |
