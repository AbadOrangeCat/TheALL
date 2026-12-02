# Build & Vendor

Windows builds use Node.js/Electron in `desktop/` and do not require Xcode or libghostty. See [Windows build and install](windows.md#build-from-source). The instructions below apply to macOS.

## Prerequisites

- macOS 14+
- Xcode 15+
- `xcodegen` (`brew install xcodegen`)
- Zig（构建 libghostty 需要，`brew install zig`）

## First-time Setup

```bash
# 1. 构建 libghostty 静态库（只需一次）
./scripts/build-vendor.sh

# 2. 生成 Xcode 工程
xcodegen generate

# 3. 验证构建
xcodebuild -project TheAll.xcodeproj -scheme TheAll -configuration Debug build
```

## project.yml

`project.yml` 是 xcodegen 配置，定义 target、依赖、编译选项。
**修改后必须重新运行 `xcodegen generate`**，否则 Xcode 工程不更新。

修改场景：
- 添加新的 Swift 文件目录
- 添加系统 framework 依赖
- 修改 deployment target

修改 `project.yml` 需要人工确认（见 AGENTS.md Agent Permissions）。

## Vendor 目录

```
Vendor/
└── ghostty/
    ├── include/ghostty.h    — C API 头文件
    └── lib/libghostty.a     — 静态库（gitignored）
```

`libghostty.a` 已加入 `.gitignore`，每台机器首次使用需运行 `scripts/build-vendor.sh` 构建。

## Build Settings (project.yml)

| 设置 | 值 | 原因 |
|------|-----|------|
| `LIBRARY_SEARCH_PATHS` | `$(PROJECT_DIR)/Vendor/ghostty/lib` | 链接 libghostty.a |
| `HEADER_SEARCH_PATHS` | `$(PROJECT_DIR)/Vendor/ghostty/include` | 找到 ghostty.h |
| `OTHER_LDFLAGS` | `$(THEALL_INTL_LIBRARY) $(THEALL_GHOSTTY_LIBRARY) -lc++ -framework Carbon` | Release 使用可替换 gettext 动态库 |
| `SWIFT_OBJC_BRIDGING_HEADER` | `TheAll/Ghostty/ghostty-bridging-header.h` | Swift ↔ C 桥接 |
| `LD_RUNPATH_SEARCH_PATHS` | `@executable_path/../Frameworks` | Sparkle 与 gettext 动态库 |

## CI 注意事项

- CI 环境需要预置 Vendor/ghostty（或在 CI 里运行 build-vendor.sh）
- 在 release workflow 里 libghostty 单独跑在一个 `macos-15` job 上构建，再以
  artifact 传给主 `macos-26` build job —— 因为 zig 0.15.2 自带的 darwin libc
  tubs 与 macOS 26 SDK 的 libSystem.tbd 不兼容（compiler_rt 引用的
  `__availability_version_check` 等符号在新 SDK 上找不到），而 macos-26
  runner 又只装了 macOS 26.x SDK 没有老 SDK 兜底。等 ghostty 上游适配
  zig 0.16+ 后可以删掉这个分离 job
- 设置 `SKIP_GHOSTTY_INTEGRATION=1` 可跳过需要 libghostty 的集成测试
- `xcodebuild` 需要 `-destination 'platform=macOS'` 在非 GUI 环境下运行

## TheAll 本地构建

版本号以 `project.yml` 的 `MARKETING_VERSION` 为准（见[版本号](#版本号)），产物为 `TheAll.app`（Debug 显示名 `TheAll dev`）。
工程、target 和 module 统一为 `TheAll`，测试宿主为 TheAll.app。
本地测试使用 `./scripts/test-local.sh`，输出固定在 `../work/TestDerivedData`；不能在用户开发版的 `../work/DerivedData` 中运行测试，以免测试身份覆盖开发应用并显示空工作区。
源码已配置 TheAll 自有更新源和 Ed25519 公钥。Debug 可检查但不能安装正式更新包，测试宿主禁用网络检查；Release 使用 Sparkle 验签安装。发布时必须随包提供签名 `appcast.xml`，不能复用其他项目的源或私钥。已发布旧版用户仍需先手动安装一次包含更新客户端的版本。

## TheAll 本地签名与钥匙串

API Key 保存在登录钥匙串。现代钥匙串对自签名程序同时检查证书 ACL 和二进制 CDHash partition；**固定证书还不足以保证跨构建读取**。TheAll 使用首次安装后保持不变的独立凭据 helper，隔离 UI 更新与 Keychain 调用者身份。应用和 helper 通过同证书及 identifier 相互验证，参见 [Apple TN3127](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements) 和 [securityd partition 实现](https://github.com/apple-oss-distributions/Security/blob/main/securityd/src/clientid.cpp)。

已有 Apple Development 证书时可使用 `Local.xcconfig.example` 配置团队。
没有证书时，可执行 `bash scripts/setup-local-signing.sh` 创建本地开发身份。
脚本将私钥导入登录钥匙串，仅允许 codesign 使用，并生成 gitignored
`Local.xcconfig`；已有本地配置时会退出，不覆盖。它不修改系统或用户 trust
设置，也不会把私钥保存在仓库中。首次 codesign 可能要求用户在系统窗口输入
登录密码并选择 Always Allow；这是签名私钥授权，与应用读取 API Key 无关。

保留这份证书和 Local.xcconfig，后续 Debug 构建**不要传入
`CODE_SIGN_IDENTITY=-`**。`Config.xcconfig` 的 `THEALL_CODE_SIGN_STYLE` 默认是
Automatic，本地 Debug 可改为 Manual。Release 保持独立配置；自签名证书仅用于
本机开发，不等于发布签名或公证。可用 `codesign -d -r- <TheAll.app>` 检查 DR
包含 identifier 与 certificate leaf，而不是只包含 cdhash。 `TheAllCredentialHelper`
target 也使用同一证书，独立启用 hardened runtime，不注入调试 entitlements。
构建时嵌入 `Contents/Helpers/TheAllCredentialHelper`；首次使用后在
`Application Support/<bundleID>/CredentialHelper/<certificateHash>/v1/` 保留原件。
**后续构建不得清理、覆盖或重新签名该已安装 helper。** helper 协议升级需设计
旧 helper → 新命名空间的迁移，不能用替换二进制的方式更新现有 Keychain 调用者。

应用的钥匙串操作不弹系统授权框。旧签名的 API Key 若无法静默读取，需在连接
表单中重新填写一次；新连接由固定 helper 另存为 `.ai-connections.v3`，旧条目保留。登录钥匙串
锁定时需先解锁。不要用“允许所有应用访问”或明文保存 API Key 来消除提示。

## 版本号

`project.yml` 的 `MARKETING_VERSION` 是唯一的版本来源。发新版本时运行：

```bash
./scripts/sync-version.py 0.1.7
```

脚本写入 `MARKETING_VERSION`，把 `CURRENT_PROJECT_VERSION` 加 1，并同步：

- `TheAll.xcodeproj/project.pbxproj` 中的同名设置；
- `desktop/package.json` 与 `package-lock.json`，Windows 版运行时从 `package.json` 读取版本；
- README、`docs/windows.md`、`docs/third-party-components.md`、打进 app 的 `Resources/ThirdPartyLicenses/README.md` 和网站中指向当前版本的链接、安装包文件名与标签；
- `landing-page/assets/social-card.svg` 中的版本号，并用 Chrome 重新渲染 `social-card.png`。`overview.png` 同样由 `overview.svg` 渲染。

手动改过 `project.yml` 时，不带参数运行即可同步。`--check` 只读校验，`check-doc-drift.sh` 和 Release workflow 会调用。PNG 记录了渲染所用 SVG 的哈希，修改 SVG 后未重新渲染时校验会失败。请在 macOS 上渲染，以使用图中的 Avenir Next 字体。

描述某个具体版本的行（如 README 的 “New in v0.1.6”、网站的版本亮点、“请保留 v0.1.4 或更新版本”）带有 `<!-- version:keep -->` 标记，脚本不会改写；同步结束时会列出其中仍指向其他版本的行，编写新版本说明时按需更新。新增此类历史版本描述时也要加上这个标记，否则校验会把它当成过期版本号。

更新后第一次启动时，桌面端从 `TheAll/Mobile/MobileWeb.bundle/release-highlights.json` 读取随包发布的简短说明。发版时把文件中的 `version` 设为本次版本，并在各语言的 `items` 中写一至三条用户能看到的变化。仅限 macOS 的变化写在 `macos` 中，两组合计最多三条。版本校验会提示文案是否仍属于上一版。

## Release 流程

### 手动发布

当前 GitHub 仓库为 `AbadOrangeCat/TheALL`。当前本地构建目标为 **macOS 14+ / Apple Silicon（arm64）**；不要把当前只含 arm64 的 Ghostty 静态库打包成 universal。下文的 `<version>` 指 `MARKETING_VERSION`，例如 `0.1.7`。

现有本地证书不属于 Apple Developer ID，不能提供 Apple 公证。安装包使用固定本地证书签名，未经过 Apple 公证；源码使用与分发遵循当前 LICENSE、单独授予的书面许可及第三方组件许可证。Sparkle 使用独立 Ed25519 更新签名，不需要更换现有本地应用签名证书；公钥在 `project.yml`，私钥必须在仓库与发布目录之外单独保管和备份。

1. 用 `./scripts/sync-version.py <version>` 更新版本号，运行测试、文档漂移检查，并核对 `MARKETING_VERSION` 与发布 tag。
2. 将 **同一次 Ghostty 构建**的 `libghostty.a` 和 `.zig-cache` 中的 `libintl.a` 分离。`GHOSTTY_ARCHIVE`、`GETTEXT_ARCHIVE` 应为这两个文件的绝对路径，`RUNTIME_DIR` 为新的输出目录：

   ```bash
   python3 scripts/prepare-release-runtime.py \
     --ghostty "$GHOSTTY_ARCHIVE" --intl "$GETTEXT_ARCHIVE" --output "$RUNTIME_DIR"
   ```

   原始 Vendor 文件不会修改。脚本从发布用 Ghostty 副本移除 gettext 对象，并用相同对象生成 `@rpath/libintl.8.dylib`，最低 macOS 14。不要用可能要求更新系统的 Homebrew gettext 替代。配套源码见 [第三方组件与重建方法](third-party-components.md)。
3. 使用已保存的固定签名证书构建当前源码的 Release，而非复用旧构建目录。示例（`SIGNING_IDENTITY` 为已有证书 SHA-1，不是私钥；`RUNTIME_DIR` 为绝对路径）：

   ```bash
   xcodebuild build -project TheAll.xcodeproj -scheme TheAll \
     -configuration Release -destination 'platform=macOS,arch=arm64' \
     -derivedDataPath build ARCHS=arm64 ONLY_ACTIVE_ARCH=YES \
     CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$SIGNING_IDENTITY" \
     THEALL_APP_IDENTIFIER=com.theall.app THEALL_PREVIOUS_NAMESPACE= \
     THEALL_GHOSTTY_LIBRARY="$RUNTIME_DIR/libghostty.a" \
     THEALL_INTL_LIBRARY="$RUNTIME_DIR/libintl.8.dylib"
   ```

   不要全局覆盖 `OTHER_CODE_SIGN_FLAGS`：helper target 通过这个字段设置独立 identifier。app 的 identifier 应为 `com.theall.app`，helper 应为 `com.theall.app.credential-helper`，二者必须使用同一证书。ad-hoc 签名缺少证书，无法使用当前凭据 helper。
4. 检查包与对应源码：

   ```bash
   python3 scripts/verify-release-bundle.py build/Build/Products/Release/TheAll.app \
     --sources /absolute/path/TheAll-<version>-third-party-sources.tar.gz
   ```

   脚本检查签名、identity、arm64、动态 gettext、许可证和源码包，阻止测试文件或本地配置混入。将 app、LICENSE、ThirdPartyLicenses 和安装说明打包为 `TheAll-<version>-macos-arm64.dmg` / `.zip`。与 `TheAll-<version>-third-party-sources.tar.gz` 一起生成 `SHA256SUMS.txt`。
5. 将 macOS DMG/ZIP、Windows 两个架构的 NSIS/portable/ZIP、对应源码和 BUILD-INFO 放入同一发布目录，再生成更新元数据：
   ```bash
   node scripts/prepare-update-feed.mjs \
     --release-dir /path/to/release \
     --key-file /private/location/theall-ed25519.key \
     --notes-file /path/to/release-notes.md
   ```
   私钥文件是 Sparkle 兼容的 base64 Ed25519 32 字节 seed，权限 0600。脚本核对公钥匹配、读取 `project.yml` 的版本/build、签名 DMG，写入 `appcast.xml` 并重新生成 `SHA256SUMS.txt`。不会生成标签、上传文件或发布版本。发布文件准备完后不得再修改被签名的 DMG；修改后必须重新签名。可用 Sparkle `sign_update --verify --ed-key-file <私钥文件> <DMG> <enclosure签名>` 独立验签。
6. 获得发版授权后提交代码，给对应提交打 `v<version>` annotated tag，用 `gh release create --verify-tag --notes-file <发布说明>` 上传全部资产，包含 `appcast.xml`、二进制、对应源码和校验文件。应先创建 draft、上传完整资产并核对，再公开为稳定 Release，避免客户端发现不完整更新。发布说明必须明确未公证、Apple Silicon/macOS 14 要求，以及 Claude Code/Codex 需另行安装。发布说明采用双语：完整的 `## English` 部分在前，`## 中文` 部分在后。
7. 核对远端提交、tag、发布页、GitHub 资产 digest、安装包校验和以及最新 appcast 下载一致。不要在发布验证时重新启动用户正在使用的开发版。只推送源码不发版时，不改变版本、tag 或更新 feed。

### 未来的 Developer ID / 公证发布

`.github/workflows/release.yml` 仅通过 **workflow_dispatch** 手动启动，不会因代码推送自动发布。启用前需在仓库配置以下 secrets，并验证 Ghostty/SDK 的 CI 构建兼容性：

- `APPLE_DEVELOPER_ID_CERT_P12`、`APPLE_DEVELOPER_ID_CERT_PASSWORD`
- `APPLE_SIGNING_IDENTITY`、`APPLE_TEAM_ID`
- `APPLE_API_KEY_ID`、`APPLE_API_ISSUER_ID`、`APPLE_API_KEY_P8`
- `SPARKLE_ED_PRIVATE_KEY`（必须匹配应用内的 `SUPublicEDKey`；源地址已在 `project.yml` 配置）

工作流模板尚需接入上述动态 gettext 分离步骤及对应源码包上传（当前校验会阻止静态 gettext 发布），并按架构调整校验脚本，才能执行 universal 发布。它还包含签名、公证、DMG 打包和 Sparkle 签名。保留 app/helper 的各自签名参数，并在提交公证前验证两者的 identifier 和证书。仅本地签名的安装包不能宣称已公证。

## Retaining an existing local installation

The tracked defaults use `com.theall.app.dev` for Debug and `com.theall.app` for Release. If a locally signed installation uses another identifier, keep that identifier in ignored `Local.xcconfig` with `THEALL_APP_IDENTIFIER[config=Debug]`, alongside the same signing certificate. This preserves the existing helper, API credentials, chat history, Claude session data and mobile pairing identities. Set `THEALL_PREVIOUS_NAMESPACE[config=Debug]` only when preference/config keys also need migration. The app copies those settings once at startup, preserves the source and does not overwrite destination settings. Changing the application identifier without a separate data/credential migration creates a different installation.

Use an isolated `THEALL_APP_IDENTIFIER=com.theall.tests.local` and an empty `THEALL_PREVIOUS_NAMESPACE=` for test-host runs so tests do not write the development installation’s preferences.

## Public website and development-only files

`.github/workflows/pages.yml` publishes `landing-page/` to GitHub Pages on `master` changes. Enable Pages with GitHub Actions as the source. The bilingual static page includes crawlable product text, canonical/Open Graph metadata, structured data and a sitemap; search indexing is external and not guaranteed.

Repository-root `.agents/` and `.claude/` contain optional local development skills and plugin settings. They are ignored by Git and are not needed to build or run TheAll. This does not remove the installed Claude Code CLI or its runtime configuration.
