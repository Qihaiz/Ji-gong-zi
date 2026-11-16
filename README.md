# 记工资 App — 自签 IPA 打包说明

这是一个 KTV 记工资 App，页面是 `App__UI_v7.html`（用户确认过的 v6 版加了本地保存），
外面套了一个很薄的 iOS 壳：全屏 WKWebView 直接打开打包进 App 的本地网页，
**不联网、不登录、没有服务器、没有推送**，数据只存在手机本机。

## 文件夹里有什么

```
ipa/                                  ← 把整个 ipa 文件夹推到 GitHub 仓库根目录
├── README.md                         ← 本文件
├── .github/workflows/build-ipa.yml   ← 自动打包：每次推送就编一个未签名 .ipa
└── ji-gong-zi/                       ← Xcode 工程
    ├── ji-gong-zi.xcodeproj          ← 工程文件（双击打开）
    └── ji-gong-zi/                   ← App 源码
        ├── AppDelegate.swift         ← 入口
        ├── SceneDelegate.swift       ← 建窗口
        ├── ViewController.swift      ← 全屏 WKWebView，加载本地网页
        ├── Info.plist                ← App 名字、权限（没要任何权限）
        ├── LaunchScreen.storyboard   ← 启动页：深色底 + “记工资”
        ├── App__UI_v7.html           ← 记工资页面本体（v7，已加本地保存）
        └── Assets.xcassets/          ← App 图标（深色底 + 白色“记”）
```

## 数据存在哪里

- 每次记账、删改、改设置，页面都会把全部记录 + 设置写进本机 `localStorage`（键名 `ktv-wage-v1`），关掉 App 再打开还在。
- 第一次打开时本机没有数据，会先载入一组示例记录（和设置里“载入示例”一样），看完可以清空。
- 设置里有“导出备份”，会导出一份 JSON（全部记录 + 设置）；App 里点导出会弹出分享菜单，存到“文件”或发给自己。
- **注意：删掉 App，数据就没了。** 换手机之前先导出一份备份。
- 网页本身还是单文件，`App__UI_v7.html` 在浏览器里打开也能用，数据存在浏览器本地。

## 方法 A：在 Mac 上用 Xcode 编（最直接）

1. 把整个 `ipa` 文件夹拷到 Mac 上。
2. 双击打开 `ji-gong-zi/ji-gong-zi.xcodeproj`。
3. 顶部选一台真机（插线连上 iPhone），点 ▶ 运行，就装到手机上了。
   - 第一次在真机上运行，Xcode 会提示登录 Apple ID（免费的个人账号就行），这是给 App 签名用的，只签给你自己的手机。
4. 想打出 `.ipa` 文件：菜单 Product → Archive，等编完在 Organizer 里 Distribute App → Development（或 Ad Hoc），按提示走完就有 `.ipa`。

## 方法 B：用 GitHub Actions 云端编（没有 Mac 也行）

1. 在 GitHub 新建一个仓库（私有就行），把整个 `ipa` 文件夹的内容推到仓库根目录（`main` 分支）。
2. 打开仓库的 Actions 页，会看到 `Build unsigned IPA` 跑起来；也可以点 `Run workflow` 手动跑。
3. 跑完在那次运行的页面底部下载产物 `ji-gong-zi-unsigned-ipa`，里面就是未签名的 `ji-gong-zi.ipa`。
4. 全程不用填任何 Secret、不用登录 Apple。

## 把未签名的 .ipa 装到 iPhone 上（自签）

未签名的 `.ipa` 不能直接装，要用自己的免费 Apple ID 签一下：

- **AltStore（最常用）**：电脑装 AltServer，手机装 AltStore，把 `.ipa` 发到手机上用 AltStore 打开安装。免费 Apple ID 签的 App **7 天过期**，到期前在 AltStore 里点一下 Refresh 续签（电脑和手机在同一个 Wi-Fi 下就行）。
- **ESign / SideStore**：也是用免费 Apple ID 自签的工具，流程和 AltStore 差不多，7 天续签一次。
- **TrollStore（如果系统版本支持）**：装上之后不用签名、不用续签，但只支持部分 iOS 版本，版本太新可能装不上。

装好之后第一次打开，手机会提示“未受信任的开发者”：去 设置 → 通用 → VPN 与设备管理，找到你的 Apple ID 点信任，就能打开了。

## 改 Bundle ID（换个包名）

默认包名是 `com.ktv.wage`。如果这个包名已经被别人用了、或者你想换：

- 在 Xcode 里点左侧工程 → 选 `ji-gong-zi` target → Signing & Capabilities → 把 Bundle Identifier 改掉就行；
- 或者直接改 `ji-gong-zi/ji-gong-zi.xcodeproj/project.pbxproj` 里 `PRODUCT_BUNDLE_IDENTIFIER` 那一行。

App 在手机上显示的名字是“记工资”，改名字在 `ji-gong-zi/ji-gong-zi/Info.plist` 里改 `CFBundleDisplayName`。

## 页面有更新怎么办

以后页面再改（比如出了 v8），把新的 HTML 文件拷到 `ji-gong-zi/ji-gong-zi/` 覆盖 `App__UI_v7.html`，
并把 `ViewController.swift` 里 `forResource: "App__UI_v7"` 的名字改成新文件名（或者直接把新文件也命名为 `App__UI_v7.html` 覆盖），重新打包就行。
注意：只换页面文件不会丢数据——数据在 App 的 localStorage 里，不在 HTML 文件里。

## 还没验证的事

- 这台机器是 Linux、没有 macOS 和 Xcode，**工程没有在这里编译过**。第一次在 Mac 或 GitHub Actions 上编的时候如果报小错（比如签名、证书、Xcode 版本），按报错提示处理，一般是改个设置就能过。
- localStorage 在 WKWebView 里默认是开启的，数据随 App 保留；但没在真机上跑过，装好之后先记一笔、关掉 App 再打开，确认数据还在。
