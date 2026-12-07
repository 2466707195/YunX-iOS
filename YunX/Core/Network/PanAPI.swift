import Foundation

// MARK: - 网盘适配协议

/// 一个网盘平台的适配器。
///
/// 实现约定（与 Android 版 `*ResolveRepository` 的分层对应）：
/// - 只负责「分享 → 目录 → 直链」这三件事，不碰下载；
/// - 失败一律抛 `PanError`（带语义），不要抛裸 `HTTPError` —— 界面要靠它决定是弹提取码、
///   引导登录、还是提示「平台适配中」；
/// - 取到的直链必须带上该 CDN 真正需要的请求头，下载器会原样使用。
protocol PanAPI {

    var platform: SharePlatform { get }

    /// 打开分享：换会话 token + 拉根目录
    func snapshot(share: ParsedShare, cookie: String) async throws -> ShareSnapshot

    /// 列目录
    func entries(in snapshot: ShareSnapshot, dirId: String, cookie: String) async throws -> [ShareEntry]

    /// 取某个文件的下载直链
    func downloadLink(for entry: ShareEntry, in snapshot: ShareSnapshot, cookie: String) async throws -> ShareDownloadLink
}

// MARK: - 网盘文件接口（已登录）

/// 「我的网盘」适配器：浏览自己账号里的文件 + 取直链。
///
/// 与 `PanAPI`（分享维度）分开：分享要 `pwd_id / stoken / fids_token`，
/// 自己的文件只要登录态 `fid`。接口路径虽然都是 `/1/clouddrive/file/download`，
/// 但 body 完全不同，混在一起最容易出「分享能下、网盘报错」这种半通不通的问题。
protocol DriveAPI {

    var platform: SharePlatform { get }

    /// 列某个目录（根目录用 `"0"`）
    func list(parentId: String, cookie: String) async throws -> [DriveFile]

    /// 取某个文件（非文件夹）的下载直链
    func downloadLink(for file: DriveFile, cookie: String) async throws -> ShareDownloadLink
}

/// 平台 → 网盘适配器。
enum DriveRegistry {

    static func api(for platform: SharePlatform) -> DriveAPI? {
        switch platform {
        case .quark: return QuarkFamily.quark
        case .uc: return QuarkFamily.uc
        default: return nil
        }
    }

    static func require(_ platform: SharePlatform) throws -> DriveAPI {
        guard let api = api(for: platform) else {
            throw PanError.notImplemented(platform)
        }
        return api
    }
}

// MARK: - 适配器注册表

/// 平台 → 适配器。没注册的平台会得到 `PanError.notImplemented`，
/// 界面据此显示「适配中」而不是转圈到超时。
enum PanRegistry {

    static func api(for platform: SharePlatform) -> PanAPI? {
        switch platform {
        case .quark: return QuarkFamily.quark
        case .uc: return QuarkFamily.uc
        default: return nil
        }
    }

    static func require(_ platform: SharePlatform) throws -> PanAPI {
        guard let api = api(for: platform) else {
            throw PanError.notImplemented(platform)
        }
        return api
    }
}

// MARK: - 夸克 / UC

/// 夸克/UC 的 Cookie 处理（对齐上游 `QuarkCookieUtil`）。
///
/// 两件事决定直链能不能下：
/// 1. `__puus`（会话令牌）**有效期约 3 小时**，过期后 CDN 直接回 **412**；
///    刷新办法是剥掉它请求任意接口（`/1/clouddrive/config`），服务端会在 `Set-Cookie` 里重发。
/// 2. 游客直链（`dl-guest-*`）必须回带同一次取链响应里下发的 **`__pugs`**，缺了同样 412。
///
/// ★ 这是上游 AList quark_uc 的实测结论（AlistGo/alist#830：夸克下载 412），不是猜的。
enum QuarkCookie {

    /// 会随响应下发的令牌
    private static let tokenNames = ["__puus", "__pus", "__pugs"]

    /// `a=1; b=2` → [(a,1), (b,2)]
    static func pairs(_ cookie: String) -> [(name: String, value: String)] {
        cookie.split(separator: ";").compactMap { item in
            let trimmed = item.trimmingCharacters(in: .whitespaces)
            guard let index = trimmed.firstIndex(of: "=") else { return nil }
            let name = String(trimmed[trimmed.startIndex..<index]).trimmingCharacters(in: .whitespaces)
            let value = String(trimmed[trimmed.index(after: index)...])
            guard !name.isEmpty else { return nil }
            return (name, value)
        }
    }

    /// 去掉某个字段（刷新会话前要剥掉旧的 `__puus`）
    static func stripping(_ name: String, from cookie: String) -> String {
        pairs(cookie)
            .filter { $0.name != name }
            .map { "\($0.name)=\($0.value)" }
            .joined(separator: "; ")
    }

    /// 从 `Set-Cookie` 头里取某个字段的值。
    ///
    /// 用正则而不是拼字符串：多个 `Set-Cookie` 被 URLSession 合成一条逗号分隔的串，
    /// 而 `Expires=Wed, 21 Oct…` 里的逗号会把朴素 split 切坏。
    static func value(_ name: String, in setCookie: String) -> String? {
        guard !setCookie.isEmpty else { return nil }
        let pattern = "(?:^|[;,])\\s*\(name)=([^;,\\s]+)"
        guard let groups = RegexUtil.match(pattern, in: setCookie), groups.count > 1 else { return nil }
        let value = groups[1]
        return value.isEmpty ? nil : value
    }

    /// 把 `Set-Cookie` 里的令牌合并回现有 Cookie（其余字段原样保留）
    static func merge(base: String, setCookie: String) -> String {
        guard !setCookie.isEmpty else { return base }
        var ordered = pairs(base)
        for name in tokenNames {
            guard let fresh = value(name, in: setCookie) else { continue }
            if let index = ordered.firstIndex(where: { $0.name == name }) {
                ordered[index].value = fresh
            } else {
                ordered.append((name, fresh))
            }
        }
        return ordered.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
    }
}

/// 一家公司的两套皮：夸克网盘与 UC 网盘。接口路径几乎一样，但**域名、query 串、
/// detail 版本号、User-Agent 都不一样**，所以做成一份配置而不是三个方法各写一遍。
private struct QuarkConfig {

    let platform: SharePlatform
    /// 业务 API 域名（不是网页域名）
    let host: String
    /// Origin 头（不带尾斜杠）
    let origin: String
    /// Referer 头（带尾斜杠）
    let referer: String
    /// token / detail 的公共 query
    let shareQuery: String
    /// 分享目录接口路径。UC 走 `v2/detail`，夸克走 `detail`
    let detailPath: String
    /// 取直链的 query。夸克要 `sys=win32&ve=3.23.2`，UC 要 `entry=ft`
    let downloadQuery: String
    /// 业务 API 强制 UA。夸克必须伪装成 PC 客户端，否则取链会被拒
    let userAgent: String
}

/// 夸克网盘 / UC 网盘适配器。
///
/// 三步流程（与上游 `QuarkApi.kt` / `UCApi.kt` 一致）：
/// 1. `share/sharepage/token`：分享 id + 提取码 → `stoken`（会话票据）；
/// 2. `share/sharepage/detail`：带 `stoken` 翻目录，拿到 `fid` 与 `share_fid_token`；
/// 3. **`file/download`**：用 `fids + fids_token + pwd_id + stoken` 换 CDN 直链。
///
/// ★ 第 3 步的路径是 `/1/clouddrive/file/download`，**不是** `/share/sharepage/download`。
///   写成后者会命中服务端不存在的路由，返回 Spring 的
///   `{"timestamp":…,"status":404,"error":"Not Found","message":"No message available"}`，
///   看起来像「接口改版」，其实只是路径拼错了。
final class QuarkFamily: PanAPI {

    /// 夸克 PC 客户端 UA：取链接口按这个 UA 判定环境，换成普通浏览器 UA 会被拒
    static let uaQuark = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) "
        + "quark-cloud-drive/2.5.20 Chrome/100.0.4896.160 Electron/18.3.5.12-a038f7b798 Safari/537.36 Channel/pckk_other_ch"

    static let uaUC = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) "
        + "Chrome/120.0.0.0 Safari/537.36"

    static let quark = QuarkFamily(config: QuarkConfig(
        platform: .quark,
        host: "https://drive-pc.quark.cn",
        origin: "https://pan.quark.cn",
        referer: "https://pan.quark.cn/",
        shareQuery: "pr=ucpro&fr=pc&uc_param_str=",
        detailPath: "/1/clouddrive/share/sharepage/detail",
        downloadQuery: "pr=ucpro&fr=pc&sys=win32&ve=3.23.2",
        userAgent: uaQuark
    ))

    static let uc = QuarkFamily(config: QuarkConfig(
        platform: .uc,
        host: "https://pc-api.uc.cn",
        origin: "https://drive.uc.cn",
        referer: "https://drive.uc.cn/",
        shareQuery: "pr=UCBrowser&fr=pc",
        detailPath: "/1/clouddrive/share/sharepage/v2/detail",
        downloadQuery: "entry=ft&fr=pc&pr=UCBrowser",
        userAgent: uaUC
    ))

    let platform: SharePlatform
    private let config: QuarkConfig
    private let client = HTTPClient.desktop

    private var host: String { config.host }
    private var referer: String { config.referer }

    private init(config: QuarkConfig) {
        self.platform = config.platform
        self.config = config
    }

    private func headers(cookie: String) -> [String: String] {
        var headers: [String: String] = [
            "Accept": "application/json, text/plain, */*",
            "Origin": config.origin,
            "Referer": config.referer,
            "User-Agent": config.userAgent
        ]
        // 游客（未登录）时**不要**发空的 Cookie 头：上游实测空串会被当成无效会话
        if !cookie.isEmpty { headers["Cookie"] = cookie }
        return headers
    }

    // MARK: 会话续期（__puus）

    /// `__puus` 有效期约 3 小时，过期后**取到的直链一请求就 412**；
    /// 上游提前到 90 分钟刷新（`PUUS_REFRESH_INTERVAL_MS`），这里照做。
    private static let puusLifetime: TimeInterval = 90 * 60
    private static let sessionLock = NSLock()
    /// 平台 → 刷新后的会话 Cookie
    private static var refreshedCookie: [String: String] = [:]
    /// 平台 → 上次刷新时刻
    private static var refreshedAt: [String: Date] = [:]

    /// 取一个「新鲜」的会话 Cookie：缓存没过期就用缓存，否则刷新一次。
    /// 刷新失败退回原 Cookie（宁可尝试，也不要直接把下载拦住）。
    private func activeCookie(_ raw: String) async -> String {
        guard !raw.isEmpty else { return raw }
        let key = platform.rawValue
        Self.sessionLock.lock()
        let cached = Self.refreshedCookie[key]
        let stamp = Self.refreshedAt[key]
        Self.sessionLock.unlock()
        if let cached, let stamp, Date().timeIntervalSince(stamp) < Self.puusLifetime {
            return cached
        }
        if let merged = await refreshSession(raw) {
            Self.sessionLock.lock()
            Self.refreshedCookie[key] = merged
            Self.refreshedAt[key] = Date()
            Self.sessionLock.unlock()
            return merged
        }
        return cached ?? raw
    }

    /// 剥掉 `__puus` → GET `/config` → 把 `Set-Cookie` 里新下发的 `__puus/__pus` 合并回原 Cookie。
    ///
    /// 为什么要剥：带着过期令牌请求时服务端不会重发；AList 的 `refreshPuus` 就是这么做的，
    /// 也是上游修掉「夸克下载 412」的关键一步。
    private func refreshSession(_ cookie: String) async -> String? {
        let stripped = QuarkCookie.stripping("__puus", from: cookie)
        var headers: [String: String] = [
            "Accept": "application/json, text/plain, */*",
            "User-Agent": config.userAgent,
            "Referer": referer
        ]
        if !stripped.isEmpty { headers["Cookie"] = stripped }
        let url = "\(host)/1/clouddrive/config?\(config.shareQuery)"
        guard let response = try? await client.get(url, headers: headers, referer: referer),
              response.isOK else { return nil }
        let merged = QuarkCookie.merge(base: cookie, setCookie: response.headers["set-cookie"] ?? "")
        return merged == cookie ? nil : merged
    }

    /// POST 并**保留响应头**：游客直链要的 `__pugs` 只出现在 `Set-Cookie` 里，
    /// 只拿 JSON 的 `postJSON` 会把它丢掉，随后下载就是 412。
    private func postWithHeaders(_ url: String, body: [String: Any], cookie: String) async throws -> HTTPResponse {
        let data = (try? JSONSerialization.data(withJSONObject: body)) ?? Data("{}".utf8)
        var merged = headers(cookie: cookie)
        merged["Content-Type"] = "application/json"
        do {
            let response = try await client.request(
                url,
                method: "POST",
                headers: merged,
                body: data,
                referer: referer
            )
            guard response.isOK else { throw HTTPError.status(response.status, response.text) }
            guard response.jsonObject is [String: Any] else {
                throw HTTPError.decode(String(decoding: response.data.prefix(160), as: UTF8.self))
            }
            return response
        } catch let error as HTTPError {
            throw Self.mapHTTPError(error, platform: platform)
        }
    }

    // MARK: 1. 会话票据

    func snapshot(share: ParsedShare, cookie: String) async throws -> ShareSnapshot {
        let active = await activeCookie(cookie)
        let url = "\(host)/1/clouddrive/share/sharepage/token?\(config.shareQuery)"
        let body: [String: Any] = [
            "pwd_id": share.shareId,
            "passcode": share.pwd ?? ""
        ]
        let json = try await post(url, body: body, cookie: active)
        try Self.check(json, hasPasscode: share.hasPasscode, platform: platform)

        let stoken = JSONSearch.string(in: json, keys: ["stoken"]) ?? ""
        guard !stoken.isEmpty else {
            throw PanError.shareUnavailable("没有拿到分享会话（stoken 为空）")
        }
        let title = JSONSearch.string(in: json, keys: ["title", "share_name"]) ?? share.platform.displayName

        var snapshot = ShareSnapshot(
            platform: platform,
            shareId: share.shareId,
            title: title,
            stoken: stoken
        )
        snapshot.entries = try await entries(in: snapshot, dirId: "0", cookie: active)
        return snapshot
    }

    // MARK: 2. 列目录

    func entries(in snapshot: ShareSnapshot, dirId: String, cookie: String) async throws -> [ShareEntry] {
        let active = await activeCookie(cookie)
        var components = URLComponents(string: "\(host)\(config.detailPath)")
        components?.queryItems = [
            URLQueryItem(name: "pr", value: platform == .uc ? "UCBrowser" : "ucpro"),
            URLQueryItem(name: "fr", value: "pc"),
            URLQueryItem(name: "pwd_id", value: snapshot.shareId),
            URLQueryItem(name: "stoken", value: snapshot.stoken),
            URLQueryItem(name: "pdir_fid", value: dirId),
            URLQueryItem(name: "force", value: "0"),
            URLQueryItem(name: "_page", value: "1"),
            URLQueryItem(name: "_size", value: "100"),
            URLQueryItem(name: "_fetch_banner", value: "1"),
            URLQueryItem(name: "_fetch_share", value: "1"),
            URLQueryItem(name: "_fetch_total", value: "1"),
            URLQueryItem(name: "_sort", value: "file_type:asc,updated_at:desc")
        ]
        guard let url = components?.url?.absoluteString else {
            throw PanError.message("目录地址构造失败")
        }

        let json = try await get(url, cookie: active)
        try Self.check(json, hasPasscode: true, platform: platform)

        let list = JSONSearch.array(in: json, path: ["data", "list"])
        var output: [ShareEntry] = []
        for item in list {
            guard let dict = item as? [String: Any] else { continue }
            if let entry = Self.mapEntry(dict) { output.append(entry) }
        }
        // 文件夹在前、文件在后，各自按名字排序（和网盘网页端一致）
        return output.sorted { left, right in
            if left.isFolder != right.isFolder { return left.isFolder }
            return left.name.localizedStandardCompare(right.name) == .orderedAscending
        }
    }

    private static func mapEntry(_ dict: [String: Any]) -> ShareEntry? {
        let fid = JSONSearch.str(dict, "fid")
        guard !fid.isEmpty else { return nil }
        var name = JSONSearch.str(dict, "file_name")
        if name.isEmpty { name = JSONSearch.str(dict, "name") }
        if name.isEmpty { name = "未命名" }
        let isFolder = JSONSearch.bool(dict, "dir")
        let size = JSONSearch.num(dict, "size")
        // ★ 取直链时必须回传这个 token（字段名 share_fid_token），
        //   它和 stoken 绑定，缺了或换了就换不到直链
        let token = JSONSearch.str(dict, "share_fid_token")
        let formatType = JSONSearch.str(dict, "format_type")
        var updated = ""
        let updatedMs = JSONSearch.num(dict, "updated_at")
        if updatedMs > 0 {
            let date = Date(timeIntervalSince1970: TimeInterval(updatedMs) / 1000)
            updated = date.formatted("yyyy-MM-dd HH:mm")
        }
        return ShareEntry(
            id: fid,
            name: name,
            isFolder: isFolder,
            size: isFolder ? 0 : size,
            updatedText: updated,
            mimeHint: formatType,
            token: token
        )
    }

    // MARK: 3. 取直链

    func downloadLink(for entry: ShareEntry, in snapshot: ShareSnapshot, cookie: String) async throws -> ShareDownloadLink {
        guard !entry.token.isEmpty else {
            throw PanError.message("列表里没有 share_fid_token，无法换取直链；请下拉刷新分享后重试")
        }

        let active = await activeCookie(cookie)
        let url = "\(host)/1/clouddrive/file/download?\(config.downloadQuery)"
        // 字段名是 fids / fids_token（不是 fid_token_list），pwd_id 与 stoken 一起提交；
        // speedup_session / token 是「社交转存」用的占位，官方前端同样传空串。
        let body: [String: Any] = [
            "fids": [entry.id],
            "fids_token": [entry.token],
            "pwd_id": snapshot.shareId,
            "stoken": snapshot.stoken,
            "speedup_session": "",
            "token": ""
        ]

        let response = try await postWithHeaders(url, body: body, cookie: active)
        let json = response.json
        try Self.checkDownload(json, platform: platform)

        guard let item = JSONSearch.array(in: json, path: ["data"]).first as? [String: Any] else {
            throw PanError.message("接口没有返回直链（data 为空），该文件可能需要先转存到自己的网盘")
        }
        var link = JSONSearch.str(item, "download_url")
        guard !link.isEmpty else {
            throw PanError.message("接口没有返回 download_url，可能是文件过大或该分享限制了直接下载")
        }
        link = TextUtil.httpsURL(link)

        var name = JSONSearch.str(item, "file_name")
        if name.isEmpty { name = JSONSearch.str(item, "filename") }
        if name.isEmpty { name = entry.name }
        let size = JSONSearch.num(item, "size")

        return ShareDownloadLink(
            url: link,
            fileName: name,
            size: size > 0 ? size : entry.size,
            headers: downloadHeaders(for: link, activeCookie: active, response: response),
            platform: platform
        )
    }

    /// 直链请求头：**必须与取链时刻的会话一致**，否则 CDN 回 412。
    ///
    /// 三个要点（都来自上游实测）：
    /// 1. UA 用取链时那个 PC 客户端 UA，不能换成浏览器 UA —— 签名与环境是绑的；
    /// 2. `Referer` 必须是 `https://pan.quark.cn/`（UC 是 `https://drive.uc.cn/`）；
    /// 3. 游客直链（`dl-guest-*`）要回带同一次取链响应下发的 `__pugs`，登录态则用会话 Cookie。
    private func downloadHeaders(for link: String, activeCookie: String, response: HTTPResponse) -> [String: String] {
        var headers: [String: String] = [
            "User-Agent": config.userAgent,
            "Referer": referer
        ]
        let pugs = QuarkCookie.value("__pugs", in: response.headers["set-cookie"] ?? "")
        let isGuestLink = link.contains("dl-guest") || activeCookie.isEmpty
        let cookie = (isGuestLink ? (pugs ?? activeCookie) : activeCookie)
        if !cookie.isEmpty { headers["Cookie"] = cookie }
        return headers
    }

    // MARK: 请求（统一把 HTTPError 翻成 PanError）

    private func get(_ url: String, cookie: String) async throws -> [String: Any] {
        do {
            return try await client.getJSON(url, headers: headers(cookie: cookie), referer: referer)
        } catch let error as HTTPError {
            throw Self.mapHTTPError(error, platform: platform)
        }
    }

    private func post(_ url: String, body: [String: Any], cookie: String) async throws -> [String: Any] {
        do {
            return try await client.postJSON(url, body: body, headers: headers(cookie: cookie), referer: referer)
        } catch let error as HTTPError {
            throw Self.mapHTTPError(error, platform: platform)
        }
    }

    private static func mapHTTPError(_ error: HTTPError, platform: SharePlatform) -> PanError {
        switch error {
        case .status(let code, let body):
            if code == 401 || code == 403 { return .needLogin(platform) }
            if code == 404 {
                return .message("\(platform.displayName)接口地址不存在（404），平台可能已改版；服务端返回：\(excerpt(body))")
            }
            return .message("服务端返回 \(code)：\(excerpt(body))")
        case .network(let detail):
            return .network(detail)
        case .invalidURL, .decode:
            return .message(error.errorDescription ?? "请求失败")
        }
    }

    private static func excerpt(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count > 140 ? String(trimmed.prefix(140)) + "…" : trimmed
    }

    // MARK: 错误映射

    /// 夸克/UC 的业务码：`code == 0` 或 `status == 200` 才算成功；HTTP 200 不代表业务成功。
    private static func check(_ json: [String: Any], hasPasscode: Bool, platform: SharePlatform) throws {
        let code = JSONSearch.num(json, "code")
        let status = JSONSearch.num(json, "status")
        let message = JSONSearch.str(json, "message")
        if code == 0 || status == 200 { return }

        if message.contains("提取码") || message.contains("密码") || code == 41008 {
            throw hasPasscode ? PanError.wrongPasscode : PanError.needPasscode
        }
        if message.contains("不存在") || message.contains("失效") || message.contains("删除") || code == 41006 {
            throw PanError.shareUnavailable(message.isEmpty ? "分享不存在或已失效" : message)
        }
        if status == 401 || status == 403 || code == 31001 || message.contains("登录") {
            throw PanError.needLogin(platform)
        }
        throw PanError.message(message.isEmpty ? "接口返回 \(code)" : "\(message)（code \(code)）")
    }

    /// 取直链专用：多出两个码
    /// - `31001` 登录态失效 → 引导登录
    /// - `23018` 游客取链的大小上限（夸克实测约 50MB）→ 必须登录
    private static func checkDownload(_ json: [String: Any], platform: SharePlatform) throws {
        let code = JSONSearch.num(json, "code")
        let status = JSONSearch.num(json, "status")
        let message = JSONSearch.str(json, "message")
        if code == 0 || status == 200 { return }

        switch code {
        case 31001:
            throw PanError.needLogin(platform)
        case 23018:
            throw PanError.message("该文件超过游客可下载的大小上限（约 50MB），请先到「账号」页登录\(platform.displayName)再下载")
        default:
            break
        }
        if status == 401 || status == 403 { throw PanError.needLogin(platform) }
        if code == 41006 || message.contains("不存在") || message.contains("失效") {
            throw PanError.shareUnavailable(message.isEmpty ? "分享已失效，请重新解析" : message)
        }
        throw PanError.message(message.isEmpty ? "取链失败（code \(code)）" : "\(message)（code \(code)）")
    }
}

// MARK: - 我的网盘（夸克 / UC）

/// 浏览自己账号里的文件。
///
/// 接口来自上游 `QuarkApi.listCloudFiles` / `getDownloadLink`（抓包确认）：
/// - 列表：`GET /1/clouddrive/file/sort?pdir_fid=…`，`data.list[]` 里 `fid / file_name / size / dir / updated_at`；
/// - 取链：`POST /1/clouddrive/file/download`，body **只有** `fids`，不需要 `stoken` / `fids_token`。
extension QuarkFamily: DriveAPI {

    func list(parentId: String, cookie: String) async throws -> [DriveFile] {
        let active = await activeCookie(cookie)
        var components = URLComponents(string: "\(host)/1/clouddrive/file/sort")
        components?.queryItems = [
            URLQueryItem(name: "pr", value: platform == .uc ? "UCBrowser" : "ucpro"),
            URLQueryItem(name: "fr", value: "pc"),
            URLQueryItem(name: "uc_param_str", value: ""),
            URLQueryItem(name: "pdir_fid", value: parentId),
            URLQueryItem(name: "_page", value: "1"),
            // 单页 100 是接口上限；再大的目录先只取第一页，界面上给「还有更多」的提示
            URLQueryItem(name: "_size", value: "100"),
            URLQueryItem(name: "_fetch_total", value: "1"),
            URLQueryItem(name: "_fetch_sub_dirs", value: "0"),
            URLQueryItem(name: "_sort", value: "file_type:asc,updated_at:desc"),
            URLQueryItem(name: "fetch_all_file", value: "1"),
            URLQueryItem(name: "fetch_risk_file_name", value: "1")
        ]
        guard let url = components?.url?.absoluteString else {
            throw PanError.message("目录地址构造失败")
        }

        let json = try await get(url, cookie: active)
        try Self.check(json, hasPasscode: true, platform: platform)

        let list = JSONSearch.array(in: json, path: ["data", "list"])
        var output: [DriveFile] = []
        for item in list {
            guard let dict = item as? [String: Any] else { continue }
            if let file = Self.mapDriveFile(dict, parentId: parentId) { output.append(file) }
        }
        // 文件夹在前、文件在后，各自按名字排序（与网盘网页端一致）
        return output.sorted { left, right in
            if left.isFolder != right.isFolder { return left.isFolder }
            return left.name.localizedStandardCompare(right.name) == .orderedAscending
        }
    }

    func downloadLink(for file: DriveFile, cookie: String) async throws -> ShareDownloadLink {
        let active = await activeCookie(cookie)
        let url = "\(host)/1/clouddrive/file/download?\(config.downloadQuery)"
        let body: [String: Any] = ["fids": [file.id]]

        let response = try await postWithHeaders(url, body: body, cookie: active)
        let json = response.json
        try Self.checkDownload(json, platform: platform)

        guard let item = JSONSearch.array(in: json, path: ["data"]).first as? [String: Any] else {
            throw PanError.message("接口没有返回直链（data 为空）")
        }
        var link = JSONSearch.str(item, "download_url")
        guard !link.isEmpty else {
            throw PanError.message("接口没有返回 download_url，文件可能被风控或已损坏")
        }
        link = TextUtil.httpsURL(link)

        var name = JSONSearch.str(item, "file_name")
        if name.isEmpty { name = JSONSearch.str(item, "filename") }
        if name.isEmpty { name = file.name }
        let size = JSONSearch.num(item, "size")

        return ShareDownloadLink(
            url: link,
            fileName: name,
            size: size > 0 ? size : file.size,
            headers: downloadHeaders(for: link, activeCookie: active, response: response),
            platform: platform
        )
    }

    private static func mapDriveFile(_ dict: [String: Any], parentId: String) -> DriveFile? {
        let fid = JSONSearch.str(dict, "fid")
        guard !fid.isEmpty else { return nil }
        var name = JSONSearch.str(dict, "file_name")
        if name.isEmpty { name = JSONSearch.str(dict, "fname") }
        if name.isEmpty { name = "未命名" }
        let isFolder = JSONSearch.bool(dict, "dir")
        let size = JSONSearch.num(dict, "size")
        var updated = ""
        let ms = JSONSearch.num(dict, "updated_at")
        if ms > 0 {
            updated = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
                .formatted("yyyy-MM-dd HH:mm")
        }
        return DriveFile(
            id: fid,
            name: name,
            isFolder: isFolder,
            size: isFolder ? 0 : size,
            updatedText: updated,
            parentId: parentId
        )
    }
}
