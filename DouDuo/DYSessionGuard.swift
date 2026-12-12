import Foundation
import SwiftUI
import WebKit

/// 登录态守护。
///
/// 真机日志实证（19:04:37–39）：App 启动后，后台停着的私信网页（/chat）在打开 2 秒内由网页自己的脚本
/// 发了 `www.douyin.com/passport/web/logout/`；抖多原生代码没有调用任何登出（无 DDACCOUNT sign-out）。
/// 随后评论 code 8、信息页账号核对发现身份 cookie 变了。网页为什么要登出（服务端先吊销 / 页面自身逻辑）暂未查明。
///
/// 两件事：
/// 1. 后台网页（签名页、私信页、直播评论区、转发页）一律拦下 `passport/web/logout` 请求——
///    抖多的「退出登录」本来就只清本机 cookie、从不调抖音登出接口（见 DYAccountStore），
///    后台页面无人操作却去登出，只会作废这份凭据，存着的账号也切不回来。
/// 2. 本机 sessionid 从「有」变「没有」且不是 App 自己退出/切换时，弹「抖音登录已失效」，可直接去重新登录。
enum DYLogoutBlock {
    static let identifier = "dd-block-web-logout-v1"
    /// WebKit 内容规则：url-filter 是正则，JSON 里 `\\.` 即正则的字面点
    static let rules = #"[{"trigger":{"url-filter":"douyin\\.com/passport/web/logout"},"action":{"type":"block"}}]"#

    @MainActor private static var list: WKContentRuleList?
    @MainActor private static var waiting: [WeakController] = []
    private final class WeakController { weak var value: WKUserContentController?; init(_ v: WKUserContentController) { value = v } }

    /// App 启动就编译（有缓存时几毫秒），后台网页开页前基本已就绪
    @MainActor static func prepare() {
        guard list == nil else { return }
        WKContentRuleListStore.default().compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: rules) { compiled, error in
            Task { @MainActor in
                guard let compiled else {
                    DYLiveModel.log("DDSESSION logout-block compile failed \(error?.localizedDescription ?? "-")")
                    return
                }
                list = compiled
                let pending = waiting.compactMap(\.value)
                waiting = []
                pending.forEach { $0.add(compiled) }
                DYLiveModel.log("DDSESSION logout-block ready late=\(pending.count)")
            }
        }
    }

    /// 后台网页的配置里挂上拦截；规则还没编译完就记下来，编译完补挂
    @MainActor static func install(in cfg: WKWebViewConfiguration) {
        if let list { cfg.userContentController.add(list); return }
        waiting.append(WeakController(cfg.userContentController))
        prepare()
    }
}

@MainActor
final class DYSessionWatch: NSObject, WKHTTPCookieStoreObserver {
    static let shared = DYSessionWatch()
    private var last: String??
    private var started = false
    /// App 自己在退出 / 切换账号 / 登录页里：这时 sessionid 消失是预期内的，不弹
    var suppressed = 0
    var loginScreenOpen = false

    func start() {
        guard !started else { return }
        started = true
        WKWebsiteDataStore.default().httpCookieStore.add(self)
        Task {
            let initial = await DYLoginState.sessionValue()
            last = .some(initial)
            // 冷启动时 sessionid 已经不在（进程被杀前 WebKit 没把它留住）：基线直接是 nil，
            // 后面的 isLoss 永远不成立，Keychain 快照也就没人去用。记录里还有当前账号时在这里自愈一次。
            if Self.shouldRestoreAtLaunch(session: initial, hasCurrentAccount: DYAccountStore.shared.currentID != nil) {
                DYLiveModel.log("DDSESSION launch without sessionid → try keychain restore")
                if await DYAccountStore.shared.restoreCurrentIfPossible() {
                    last = .some(await DYLoginState.sessionValue())
                    DYNativeCookies.invalidate()
                    DYAccountStore.sessionDidChange()
                    DouyinBridge.primary?.reload()
                    DYLiveModel.log("DDSESSION restored at launch, no prompt")
                }
            }
        }
    }

    /// 启动时：没有登录 cookie，但本机记着当前账号（没主动退出过）→ 该用快照恢复
    nonisolated static func shouldRestoreAtLaunch(session: String?, hasCurrentAccount: Bool) -> Bool {
        session == nil && hasCurrentAccount
    }

    nonisolated func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        Task { @MainActor in await self.check() }
    }

    private func check() async {
        let now = await DYLoginState.sessionValue()
        guard case .some(let before) = last else { last = .some(now); return }
        // 先记下，再去做可能要等很久的恢复：恢复时放回 cookie 会再触发 check，不能被这里晚到的旧值盖掉
        last = .some(now)
        if Self.isLoss(before: before, now: now, suppressed: suppressed > 0 || loginScreenOpen) {
            // 先试保活备份：本机凭据被清、抖音那边其实还认这份登录时，放回去就好，不打扰用户
            if await DYSessionKeeper.shared.recoverAfterLoss(lost: before) {
                DYLiveModel.log("DDSESSION lost sessionid → restored by keeper")
                return
            }
            DYLiveModel.log("DDSESSION lost sessionid (not by app) → try keychain restore")
            // 本机还存着这个账号的登录快照时先用它自愈一次；抖音自己把凭据作废了就恢复不了，
            // 只有这种情况才弹「重新登录」。冷却在 DYAccountStore 里，不会反复拉扯。
            Task { @MainActor in
                let restored = await DYAccountStore.shared.restoreCurrentIfPossible()
                if restored {
                    DYLiveModel.log("DDSESSION restored from keychain, no prompt")
                    self.last = .some(await DYLoginState.sessionValue())
                } else {
                    NotificationCenter.default.post(name: .dySessionLost, object: nil)
                }
            }
        } else if (before == nil) != (now == nil) {
            DYLiveModel.log("DDSESSION sessionid \(now == nil ? "gone" : "present") suppressed=\(suppressed > 0 || loginScreenOpen)")
        }
    }

    /// 只有「原来有登录、现在没了、又不是 App 自己做的」才算登录被弄丢
    nonisolated static func isLoss(before: String?, now: String?, suppressed: Bool) -> Bool {
        before != nil && now == nil && !suppressed
    }
}

extension Notification.Name {
    /// 本机抖音登录被清掉（不是 App 自己退出 / 切换）
    static let dySessionLost = Notification.Name("douduo.sessionLost")
}

/// 根界面挂一次：登录丢了弹提示，可直接去登录
struct DYSessionLostAlert: ViewModifier {
    var onRelogin: () -> Void
    @State private var show = false

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .dySessionLost)) { _ in show = true }
            .alert("抖音登录已失效", isPresented: $show) {
                Button("重新登录") { onRelogin() }
                Button("稍后", role: .cancel) {}
            } message: {
                Text("本机的抖音登录被清掉了，评论、私信、关注要重新登录后才能用。未发出的评论草稿还在。")
            }
    }
}


// MARK: - 登录保活

/// 登录保活（个人改进）。
///
/// 掉登录的几条路，以及这里各自怎么兜：
/// 1. **凭证长期不续期**：网页的登录凭证刷新（`/passport/token/beat/web`）只在签名页开页时由抖音 SDK 跑一次。
///    开了「后台播放」或 App 一直被系统挂在后台，签名页可能好几天不重开，凭证就一直不续。
///    → 回到前台 / 前台每 15 分钟看一眼，距上次续期超过 `beatInterval` 就重开签名页，让网页自己续。
/// 2. **本机凭据被清**（后台网页漏网的登出、系统清网站数据、cookie 被覆盖）：抖音那边可能还认这份登录。
///    → 每次续期成功把整份登录（cookie + 安全 SDK 密钥）备份进 Keychain；发现 sessionid 丢了先放回去，
///      再实际读一次自己的资料，抖音确认还在才算恢复，否则照旧弹「登录已失效」。
/// 3. **设备密钥丢失**：登录绑着网页安全 SDK 存在 localStorage 的密钥（security-sdk/…），以及 SDK 用脚本写的
///    `bd_ticket_guard_*` cookie。WebKit 的防跟踪（ITP）会把「用户 7 天没手动点过」的站点的脚本存储清掉 / cookie 限 7 天——
///    隐藏网页从来没被手点过。密钥换了，下一次写操作签名对不上 → 403 → 抖音作废登录。
///    → 开签名页前检查：同一份登录下密钥没了就从备份写回；`bd_ticket_guard_*` cookie 没了 / 快到期就续上。
///    → 另外在 Info.plist 声明了 `NSCrossWebsiteTrackingUsageDescription`，iOS 设置里会出现「允许跨网站跟踪」，打开后本 App 的网页不受 ITP 影响。
///
/// 只动本机这一份登录，不调任何抖音登录接口；App 自己退出 / 切换账号时备份立即作废。
@MainActor
final class DYSessionKeeper: ObservableObject {
    static let shared = DYSessionKeeper()

    static let enabledKey = "douduo_keeper_enabled_v1"
    /// 距上次凭证刷新超过这么久，回到前台就重开签名页续期
    static let beatInterval: TimeInterval = 3 * 3600
    private static let account = "keeper#current"
    private static let beatKey = "douduo_keeper_beat_v1"
    private static let recoverKey = "douduo_keeper_recover_v1"

    struct Snapshot: Codable {
        var cookies: Data                 // DYAccountStore.encode 的格式
        var webStorage: [String: String]  // security-sdk/…
        var savedAt: Date
    }

    @Published private(set) var lastBeat: Date?
    @Published private(set) var savedAt: Date?
    @Published private(set) var recoveries: Int
    @Published private(set) var lastEvent: String?

    var enabled: Bool { UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true }

    private var preflightTask: Task<Void, Never>?
    private var timer: Timer?
    private var recovering = false
    private var lastRecoverAt: Date?
    private var lastCaptureAt: Date?
    private var lastRenewAt: Date?

    private init() {
        let t = UserDefaults.standard.double(forKey: Self.beatKey)
        lastBeat = t > 0 ? Date(timeIntervalSince1970: t) : nil
        recoveries = UserDefaults.standard.integer(forKey: Self.recoverKey)
        savedAt = load()?.savedAt
    }

    private func log(_ s: String) {
        lastEvent = s
        DYLiveModel.log("DDKEEP " + s)
    }

    // MARK: 备份

    private func load() -> Snapshot? {
        DYAccountStore.keychainGet(account: Self.account, quiet: true).flatMap { try? JSONDecoder().decode(Snapshot.self, from: $0) }
    }

    private func save(_ s: Snapshot) {
        guard let d = try? JSONEncoder().encode(s) else { return }
        DYAccountStore.keychainSet(d, account: Self.account)
        savedAt = s.savedAt
    }

    private static func session(of cookies: [HTTPCookie]) -> String? {
        cookies.first { $0.name == "sessionid" && !$0.value.isEmpty }?.value
    }

    /// 把当前这份登录存进 Keychain。网页密钥这次没读到就沿用同一份登录的旧备份，不拿空的冲掉
    func capture(reason: String, force: Bool = false) async {
        guard enabled else { return }
        if !force, let t = lastCaptureAt, Date().timeIntervalSince(t) < 60 { return }
        let cookies = await DYAccountStore.douyinCookies()
        guard let session = Self.session(of: cookies), let blob = DYAccountStore.encode(cookies) else { return }
        var web: [String: String] = [:]
        if let page = DouyinBridge.primary?.web, page.url?.host == "www.douyin.com",
           let raw = try? await page.callAsyncJavaScript(DYWebStorageScript.read, contentWorld: .page) as? [String: Any] {
            web = DYAccountLoginExtras.filterWebStorage(raw)
        }
        if web.isEmpty, let old = load(), Self.session(of: DYAccountStore.decode(old.cookies) ?? []) == session {
            web = old.webStorage
        }
        save(Snapshot(cookies: blob, webStorage: web, savedAt: Date()))
        lastCaptureAt = Date()
        log("capture reason=\(reason) cookies=\(cookies.count) web=\(web.count)")
    }

    /// App 自己退出 / 切换账号：备份作废
    func forget(reason: String) {
        DYAccountStore.keychainDelete(account: Self.account)
        savedAt = nil
        log("forget reason=\(reason)")
    }

    // MARK: 续期

    /// 签名页报告：网页刚做完一次登录凭证刷新
    func didBeat() {
        lastBeat = Date()
        UserDefaults.standard.set(lastBeat!.timeIntervalSince1970, forKey: Self.beatKey)
        Task { await capture(reason: "beat", force: true) }
    }

    /// 回到前台 / 离开前台
    func scene(active: Bool) {
        timer?.invalidate(); timer = nil
        guard active else { return }
        Task { await renewIfStale(reason: "foreground") }
        timer = Timer.scheduledTimer(withTimeInterval: 15 * 60, repeats: true) { _ in
            Task { @MainActor in await DYSessionKeeper.shared.renewIfStale(reason: "timer") }
        }
    }

    func renewIfStale(reason: String) async {
        guard enabled, await DYLoginState.hasSession() else { return }
        if let b = lastBeat, Date().timeIntervalSince(b) < Self.beatInterval { return }
        await renewNow(reason: reason)
    }

    /// 重开主签名页：抖音网页开页时自己跑 /passport/token/beat/web 续期，成功后签名页回调 didBeat()
    func renewNow(reason: String) async {
        // 签名页还在开（冷启动 / 刚重开）：开完它自己就会续期，不用再重开一遍
        guard let bridge = DouyinBridge.primary, bridge.signReady else { return }
        // 别连着重开：自动的至少隔 1 小时（网页没回报续期时也不会每 15 分钟重开一次），手动的隔 2 分钟
        if let t = lastRenewAt, Date().timeIntervalSince(t) < (reason == "manual" ? 120 : 3600) { return }
        lastRenewAt = Date()
        log("renew reason=\(reason) lastBeat=\(lastBeat.map { "\(Int(Date().timeIntervalSince($0) / 60))m" } ?? "never")")
        bridge.reload()
    }

    // MARK: 开页前体检

    /// 主签名页第一次开页前跑一次（每次启动一次）：补回丢掉的登录 cookie、设备绑定 cookie 和安全 SDK 密钥
    func preflight() async {
        if let t = preflightTask { await t.value; return }
        let t = Task { @MainActor in await self.runPreflight() }
        preflightTask = t
        await t.value
    }

    private func runPreflight() async {
        guard enabled, let snap = load() else { return }
        let saved = DYAccountStore.decode(snap.cookies) ?? []
        guard let savedSession = Self.session(of: saved) else { return }
        let store = WKWebsiteDataStore.default().httpCookieStore
        let live = await DYAccountStore.douyinCookies()
        let current = Self.session(of: live)
        var restored = 0
        if current == nil {
            // 上次还登着、App 没退出过（退出会删备份），这次启动 sessionid 却没了：放回去，开页后抖音自己核验
            DYSessionWatch.shared.suppressed += 1
            for c in saved where (c.expiresDate ?? .distantFuture) > Date() { await store.setCookie(c); restored += 1 }
            DYSessionWatch.shared.suppressed -= 1
            bumpRecoveries()
            log("preflight restored-session cookies=\(restored)")
        } else if current != savedSession {
            log("preflight other-session (skip)")
            return
        }
        // 设备绑定 cookie：脚本写的，会被 ITP 限到 7 天。没了 / 3 天内到期就按当前值（没有就按备份）续 30 天
        let soon = Date().addingTimeInterval(3 * 86400)
        var extended = 0
        for c in saved where c.name.hasPrefix("bd_ticket_guard") {
            let now = live.first { $0.name == c.name && $0.domain == c.domain }
            if let now, (now.expiresDate ?? .distantFuture) > soon { continue }
            if let fresh = Self.copy(now ?? c, expires: Date().addingTimeInterval(30 * 86400)) {
                await store.setCookie(fresh); extended += 1
            }
        }
        // 安全 SDK 密钥：同一份登录下 localStorage 里一条都没了，从备份写回（有就不动，可能是抖音正常轮换）
        var keys = "skip"
        if !snap.webStorage.isEmpty {
            let io = DYWebStorageWriter()
            if let now = await io.read() {
                if now.isEmpty {
                    let n = await io.write(snap.webStorage)
                    keys = "restored=\(n.map(String.init) ?? "fail")"
                } else {
                    keys = now == snap.webStorage ? "same" : "differ"
                }
            } else { keys = "read-fail" }
        }
        log("preflight ok ticketCookies=\(extended) sdkKeys=\(keys)")
    }

    private static func copy(_ c: HTTPCookie, expires: Date) -> HTTPCookie? {
        var p = c.properties ?? [:]
        p[.expires] = expires
        p.removeValue(forKey: .maximumAge)
        p.removeValue(forKey: .discard)
        return HTTPCookie(properties: p)
    }

    private func bumpRecoveries() {
        recoveries += 1
        UserDefaults.standard.set(recoveries, forKey: Self.recoverKey)
    }

    // MARK: 掉线恢复

    /// 运行中发现 sessionid 被清：备份就是这份登录时放回去，读一次自己的资料核验。返回 true = 已恢复（不用弹窗）
    func recoverAfterLoss(lost: String?) async -> Bool {
        guard enabled, !recovering, let lost, let snap = load() else { return false }
        if let t = lastRecoverAt, Date().timeIntervalSince(t) < 600 { return false }   // 10 分钟内只试一次，防来回打架
        let saved = DYAccountStore.decode(snap.cookies) ?? []
        guard Self.session(of: saved) == lost else { return false }
        recovering = true; lastRecoverAt = Date()
        defer { recovering = false }
        let store = WKWebsiteDataStore.default().httpCookieStore
        for c in saved where (c.expiresDate ?? .distantFuture) > Date() { await store.setCookie(c) }
        log("recover restored cookies=\(saved.count) → verifying")
        guard let bridge = DouyinBridge.primary else { bumpRecoveries(); return true }
        bridge.reload()
        do {
            _ = try await bridge.selfProfile()
            bumpRecoveries()
            log("recover ok (server still accepts session)")
            return true
        } catch {
            let text = error.localizedDescription
            if text.contains("未登录") || text.contains("登录已失效") || text.contains("请先登录") {
                // 抖音那边已经作废：放回去也没用。清掉放回的 cookie、作废备份，交给原来的「登录已失效」提示
                DYSessionWatch.shared.suppressed += 1
                for c in await DYAccountStore.douyinCookies() where c.name.hasPrefix("session") || c.name.hasPrefix("sid_") || c.name.hasPrefix("ssid_") || c.name.hasPrefix("uid_tt") {
                    await store.deleteCookie(c)
                }
                DYSessionWatch.shared.suppressed -= 1
                forget(reason: "server-revoked")
                log("recover failed: server says logged out")
                return false
            }
            // 网络 / 超时：不下结论，先留着放回去的登录
            log("recover inconclusive: \(text.prefix(40))")
            return true
        }
    }
}

/// 设置页里的「登录保活」
struct DYSessionKeeperSection: View {
    @ObservedObject private var keeper = DYSessionKeeper.shared
    @AppStorage(DYSessionKeeper.enabledKey) private var enabled = true
    @Environment(\.openURL) private var openURL
    var accent: Color

    var body: some View {
        Section {
            DDSettingRow(icon: "lock.shield.fill", tint: DDSettingTint.gray, title: "登录保活",
                         subtitle: "自动续期登录凭证，凭据被清时从本机备份恢复") {
                Toggle("登录保活", isOn: $enabled).labelsHidden().tint(Color(uiColor: .systemGreen))
                    .accessibilityIdentifier("settings.keeper")
            }
            if enabled {
                LabeledContent("上次凭证续期", value: keeper.lastBeat.map(Self.ago) ?? "还没有")
                LabeledContent("本机备份", value: keeper.savedAt.map(Self.ago) ?? "无")
                LabeledContent("自动恢复次数", value: "\(keeper.recoveries)")
                Button("立即续期") { Task { await keeper.renewNow(reason: "manual") } }
                Button("打开系统设置（允许跨网站跟踪）") {
                    if let u = URL(string: UIApplication.openSettingsURLString) { openURL(u) }
                }
            }
        } header: { Text("登录") } footer: {
            Text("建议在系统设置的 DouDuo 页面打开「允许跨网站跟踪」：否则 iOS 会定期清掉后台网页里抖音的设备密钥，之后发评论等操作会被抖音判定异常并作废登录。保活只动本机这份登录，不调用抖音登录接口。")
        }
    }

    static func ago(_ d: Date) -> String {
        let f = RelativeDateTimeFormatter()
        f.locale = Locale(identifier: "zh_CN")
        return f.localizedString(for: d, relativeTo: Date())
    }
}
