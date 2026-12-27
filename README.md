# 乐邦浏览器

iOS 浏览器：Safari 式界面 + 油猴脚本 + 多小窗同时播放。

## 功能
- 底部胶囊地址栏（点域名编辑，输入网址或搜索词）、底部工具栏（后退/前进/分享/书签/脚本/标签页）、标签页网格总览、多标签、书签、历史记录
- 油猴脚本：添加/编辑/删除/开关，解析 `==UserScript==` 头的 `@name @match @include @run-at`，按网址匹配注入；支持 `GM_addStyle / GM_setValue / GM_getValue / GM_deleteValue / GM_log`、`unsafeWindow`
- 多小窗播放：点地址栏右侧小窗图标嗅探页面视频，选一个弹出悬浮小窗；可重复开多个小窗**同时播放**（混音不互停），拖标题栏移动、拖右下角缩放、静音、暂停、最小化、关闭；小窗内也可切系统画中画 PiP

## 编译 IPA（GitHub Actions，免 Mac）
1. 在 GitHub 新建仓库（Public/Private 均可），把本目录全部文件上传（注意 `.github/workflows/build.yml` 别漏，网页上传容易漏隐藏目录，建议用 Git 推送或 GitHub Desktop）
2. 推送到 `main` 分支后自动触发 Actions「Build IPA」，也可在 Actions 页手动 Run workflow
3. 编译完成 → Actions 运行详情底部 Artifacts 下载 `LeBangBrowser-IPA`，解压得到 `LeBangBrowser.ipa`（未签名）

## 安装（自签）
- AltStore / SideStore：用自己的 Apple ID 签名安装，免费账号 7 天过期需续签
- 开发者证书 / 企业证书：用证书签名工具签后安装
- TrollStore（系统版本支持时）：直接安装

## 已知限制
- 视频嗅探只能拿到直链（mp4/m3u8）；`blob:` 加密流（如部分站点 MSE 播放器）拿不到直链，小窗开不了——先点页面播放再点小窗图标成功率更高
- 油猴脚本只支持基础 GM API，不支持 `GM_xmlhttpRequest`、`GM_registerMenuCommand` 等；脚本在所有 frame 注入
- 小窗是 App 内悬浮窗，切到别的 App 会停（系统限制）；想跨 App 用小窗里的 PiP 按钮
- 无广告拦截、无下载管理、无 iCloud 同步
- 图标是占位空图标，装上是白图标，可自行在 Assets.xcassets 换 1024 图
