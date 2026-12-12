# BugLab

从 [WCLab 2.0.3](https://github.com/huami1314/WCLab)（GPL-3.0）分出来的修复分支，只做一件事：
**让侧载版（开发者证书 / 自签名 / 企业证书）在没有 App Group 的签名下真的能拿到微信容器。**

原版在 **iOS 17.5.1 + 开发者证书签名** 上弹出：

> 沙盒访问不可用（系统不支持或缺少 App Group）。

本仓库的结论、改动和排障方法都写在下面。

---

## 为什么原版会失败

把 2.0.3 的启动流程按顺序走一遍就能看出来，问题不在 iOS 17.5.1 "不支持"，而在两条通道
**同时在同一个地方断掉**，而 App 把过程全吞了，只留下一句没有任何信息量的提示。

### 1. 第二条通道（worse_query）本来就不可能通

`worse_query` 需要签名里有一个**真实存在**的 App Group 容器：

```objc
NSArray<NSString *> *usable = WCUsableAppGroups();   // containerURLForSecurityApplicationGroupIdentifier 能拿到才行
if (!usable.count) { ... 直接失败 ... }
```

`WCLab.entitlements` 里写的是 `group.com.huami.wclab`。这个 Group 只属于原作者自己的
Team；用**你自己的开发者证书**签名时，描述文件里没有它，签名工具（Sideloadly / Esign /
AltStore 等）会把它剥掉，或者虽然写进签名但 containermanagerd 不给建容器
（`containerURLForSecurityApplicationGroupIdentifier:` 返回 nil）。

于是 `WCUsableAppGroups()` 是空的 → worse_query 全灭。这跟 iOS 版本毫无关系。

### 2. 第一条通道（hotd0g）在 2.0.3 里被移植得不完整 —— 这是真正的 bug

hotd0g 上游 PoC（[lostfnm/hotd0g](https://github.com/lostfnm/hotd0g)）里，"拿扩展"有**三条**
互相独立的路：

| 路由 | 做法 | 2.0.3 有吗 |
| --- | --- | --- |
| 直接书签 | 把目标路径做成普通书签 → daemon 解析 → 消费返回的 scope | **没有** |
| Photos 穿越 | `fp:/<blob>/PhotosFileProvider//../../../../Containers/...` | 有，但深度写死 `../../../../` |
| LocalStorage fid | `fp:/<blob>/com.apple.FileProvider.LocalStorage//fid=<inode>` | 只对 `/private/var/mobile/Library` 用 |

2.0.3 只实现了第 2、3 条，并且第 2 条的 `../` 层数是**写死的常量**。

这条穿越依赖 provider 自己的根目录层级：

```
provider 根 = /private/var/mobile/Media/PhotoData/PhotosFileProvider
              ../../../../            → /private/var/mobile
```

iOS 26/27 上这个层级刚好对上，所以作者测试是通的。**别的系统版本上层级不一样，写死的
`../../../../` 就会少爬/多爬一层**：而 `resolveBookmarkData:` 不会因此报错——它照样返回一个
合法的 sandbox extension，只是**指向别的目录**。2.0.3 的校验（`open(path)`）于是失败，返回
`token does not open target`，整条通道被判死。

### 3. 失败之后，错误信息被抹掉了

`WCLabStore.bootstrapEnvironment()`：

```swift
if let container {              // ← container 是 nil 的时候（枚举都没成功）
    let handle = WCGrantAccess(container, &grantMethod)
    ...
}
if showError && !canGrant {
    message = "沙盒访问不可用（\(grantMethod ?? "系统不支持或缺少 App Group")）"
}
```

容器没定位到时 `grantMethod` 是 nil，于是永远显示那句兜底文案——**它既不是 iOS 不支持，
也不是真的缺 App Group，而是 hotd0g 具体某一条路由失败的原因被丢掉了**。

### 4. 还有三处会让"重试"变成无效操作

* `WCEnsureContainerEscape()` 用 `dispatch_once` 包住，**第一次失败之后整个进程再也不试**；
* `WCHotd0gGrant()` 失败后设 60 秒退避，期间所有授权直接返回 `-15`。而第一次调用恰好是
  枚举前的探测，它一失败就把后面的全部锁死；
* `WCHConnect()` 对 `state == 2` 直接返回 NO，同样是把一次失败钉死到进程结束；
* `WCHLoadCarrier()` 直接把 `/private/var/mobile/Library/Mobile Documents` 做成书签，
  但那条路径在沙盒里未必能 `lstat` —— 上游 PoC 是先用一次直接书签解析把 `Library`
  签下来，**再**去 bookmark 里面的目录。

### 5. 首次启动"点不动"：环境检测跑在主线程上

`bootstrapEnvironment()` 里的 `runTask` 看起来是 `Task.detached`，但闭包是在
`@MainActor` 类里声明的，会继承主 actor —— **容器枚举、沙盒授权、目录树扫描全部在主线程上
同步执行**。2.0.3 里 hotd0g 失败得很快，所以只是"卡一下"；本分支补了多条兜底路由后，
失败路径变长（每条都有超时），主线程被占住，欢迎页的「我已了解，继续」就直接点不动
（上游 issue #17「2.0.2 依旧卡死在检测中」是同一个根因）。

改法：把检测整段挪进 `nonisolated static func detectEnvironment()` + `Task.detached`，
结果打包成 `EnvironmentDetection` 回主线程落地；C 层所有全局状态加递归锁串行化，整条
授权阶梯再加 20 秒总预算，超时跳过剩余路由。欢迎页按钮因此始终可点。

---

## 这个分支改了什么

### `Sources/Core/WCHotd0g.m`

1. **新增路由一：直接书签**（`WCHotd0gGrantDirect`）—— 上游 PoC 最基础的那条，不需要
   FileProvider、不需要 App Group。
2. **穿越深度改为运行时推导**（`WCHPhotosRoot` / `WCHTraversalItem`）：先向 provider 要
   根目录（解析空 item），按真实相对路径拼 `..` 链；问不到时退回"provider 根 =
   `/private/var/mobile`"的假设。不再写死 4 层。
3. **新增路由三的通用版**（`WCHotd0gGrantByInode`）：`fsgetpath` 反查 inode，任何可达
   路径都能走 `fid=` 子路由。
4. **授权阶梯**：`direct-bookmark → photos-traversal → direct-inode`，每条都要求
   "token 能消费 **并且** 目标真的能 `open`"，失败原因逐条拼进 `method`。
5. **连接期控制调用**：resume 之后先发一个只读的 `getVoiceShortcutsWithCompletion:`，
   3 秒没回就换下一组协议/options —— 而不是等真正授权超时再猜。
6. 去掉 60 秒退避、去掉 `state == 2` 死缓存、载体加载先引导 Library、载体候选多试两个目录、
   加递归保护。
7. 新增 `WCHotd0gSelfTest()`：逐条跑连接 → 控制调用 → 载体 → 四条探测路径，输出每一步的
   `lstat/open/entries` 前后对比。

### `Sources/Core/WCSandbox.m`

* `WCEnsureContainerEscape()` 去掉 `dispatch_once`，**每次都能重试**，并把真实结果记进
  `WCSandboxLastReason()`；
* 枚举失败后再次尝试逃逸并重扫（原来只在 `result.count == 0` 且没试过时试一次）；
* `WCAppGroupDiagnostics()` 末尾接上 hotd0g 自检全文。

### `Sources/Models/WCLabStore.swift`

* 弹窗/日志改成显示 `WCSandboxLastReason()` 的真实原因，不再显示那句兜底文案。

---

## 怎么确认

"关于 → 沙盒设置 → 运行沙盒自检"，把输出复制出来。现在它会逐条写出：

```
── hotd0g ──
service: com.apple.siri.VoiceShortcuts.xpc
connect: ok (strategy 1/6, options=0x0, arity=2, control=12 shortcuts)
Mobile Documents: lstat errno=1 (Operation not permitted)
carrier: ready (blob 44 chars)
PhotosFileProvider root: /private/var/mobile/Media/PhotoData/PhotosFileProvider

/private/var/mobile/Containers
  before: lstat errno=1 (Operation not permitted)
  grant: ok (direct-bookmark: ok)
  after:  lists 3 entries
...
```

如果 `direct-bookmark` 这一步就能通（很多系统上都能），说明 iOS 17.5.1 完全可用，
剩下的只是容器枚举。

---

## 构建

工程由 `project.yml` 生成（仓库不提交 `.xcodeproj`）：

```sh
brew install xcodegen ldid
bash .github/scripts/build-ipa.sh
```

产物：`build/BugLab_<版本>.ipa`（ad-hoc，给 AltStore 一类重签工具）和
`build/BugLab_<版本>.tipa`（ldid 伪签，给 TrollStore）。

### 用开发者证书签名

自签名时把 `BugLab.entitlements` 里的 App Group 删掉即可（`group.com.buglab.app` 不在你的
描述文件里，留着只会让签名工具报错）。本分支的 hotd0g 通道不需要 App Group。

---

## 兼容性

| 签名方式 | 依赖 | 说明 |
| --- | --- | --- |
| 开发者证书 / 自签名 / 企业证书 | hotd0g | 不需要 App Group；以自检里 `direct-bookmark` 或 `photos-traversal` 为准 |
| AltStore / SideStore（带 Group） | hotd0g → worse_query | 两条互为兜底 |
| TrollStore（`.tipa`） | 越沙盒 entitlement | 直接读写，不依赖任何通道 |

---

## 许可

GPL-3.0，与原项目一致。原项目 Copyright © 2026 huamidev；
hotd0g / blobswap 分别为 lostfnm、rooootdev 的 GPL-3.0 作品。
