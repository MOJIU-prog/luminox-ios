//
//  RootViewController.swift
//  Scriba — iOS
//
//  ============================================================================
//  WKWebView 外壳
//  ----------------------------------------------------------------------------
//  和安卓版同一套约定，页面代码一行都不用改：
//    · 安全区通过 window.__lxApplyInsets({top,bottom,left,right}) 注入
//      （安卓是 Java 侧调，这里是从 Swift 调；页面里的实现完全一样）
//    · 返回键用 window.__lxBack()，返回 "1" 表示页面自己处理了
//      （iOS 没有硬件返回键，但侧滑手势我们会接到这里）
//
//  三条「不能留白屏」的纪律（安卓版踩过的教训搬过来）：
//    1. 本地服务起不来 → 显示错误详情 + 重试按钮，不是一片白
//    2. 页面加载失败 → 显示地址和错误码，不是一片白
//    3. 页面 JS 抛异常 → 打到控制台，且不吞掉（便于用 Safari 调试）
//  ============================================================================

import UIKit
import WebKit
import PhotosUI
import UniformTypeIdentifiers
import Security

final class RootViewController: UIViewController {

    private var webView: WKWebView!
    private var server: LocalHTTPServer?
    private var overlay: UIView?

    /* 页面点「从相册选图」时，用它记住这次上传的目的地：
       "" = 图库；"char|角色id|avatar" = 换头像。*/
    fileprivate var pendingPickContext = ""
    /* 自动备份写入缓冲（分片 postMessage 拼起来再落盘） */
    fileprivate var backupBuf = ""

    // MARK: - 生命周期

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .white
        setupWebView()
        boot()
    }

    deinit {
        /* WKUserContentController 强引用它的 handler，不移除会循环引用，
           这个页面就不会被回收（来回切页面时内存只增不减）。 */
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "pickImages")
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "scribaStore")
        server?.stop()
    }

    // MARK: - WebView

    private func setupWebView() {
        let cfg = WKWebViewConfiguration()

        // 页面里用 localStorage 存会话 / 设置 / 作品数据
        cfg.websiteDataStore = .default()

        // 允许内联播放（留个口子）
        cfg.allowsInlineMediaPlayback = true

        // 让页面能在没有用户手势的情况下继续某些媒体行为（不影响本 App）
        cfg.mediaTypesRequiringUserActionForPlayback = []

        // ★ 关键：不要开启「阻止跨站跟踪」，否则对 API 的 fetch 可能被干预
        cfg.limitsNavigationsToAppBoundDomains = false

        /* 相册多选的原生桥（iOS 15 起可用）。
           runOpenPanelWithParameters 要 iOS 18.4 才公开，不能用它。 */
        cfg.userContentController.add(self, name: "pickImages")

        /* 跨重装保留的那两样东西：
             · 模型配置（API Key / 接口 / 模型名）在 Keychain —— 删 App 也还在，
               启动时作为 window.__SCRIBA_NATIVE_LLM 注进页面，页面没有 localStorage 就用它；
             · 整本自动备份写到 Documents/scriba-backup.json（文件 App 可见）。 */
        cfg.userContentController.add(self, name: "scribaStore")
        if let llm = ScribaStore.keychainGet("lx.llm"), !llm.isEmpty {
            let src = "try{window.__SCRIBA_NATIVE_LLM=\(ScribaStore.jsString(llm));}catch(e){}"
            cfg.userContentController.addUserScript(WKUserScript(source: src,
                injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }

        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.translatesAutoresizingMaskIntoConstraints = false
        wv.navigationDelegate = self
        wv.uiDelegate = self

        // 界面是深色文字浅色底，状态栏用深色字
        wv.overrideUserInterfaceStyle = .light
        wv.isOpaque = true
        wv.backgroundColor = .white
        wv.scrollView.backgroundColor = .white
        // 页面自己处理滚动，别让 WebView 再套一层反弹
        wv.scrollView.bounces = true
        wv.scrollView.keyboardDismissMode = .interactive
        wv.allowsBackForwardNavigationGestures = false   // SPA，退回逻辑自己管

        view.addSubview(wv)
        NSLayoutConstraint.activate([
            wv.topAnchor.constraint(equalTo: view.topAnchor),
            wv.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            wv.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            wv.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        self.webView = wv

        // 允许用 Safari 远程调试（自用工具，方便排查）
        if #available(iOS 16.4, *) {
            wv.isInspectable = true
        }
    }

    // MARK: - 启动

    private func boot() {
        guard let www = Bundle.main.url(forResource: "www", withExtension: nil) else {
            showFatal(title: "安装包不完整",
                      detail: "找不到 www 目录。\n\n这说明打包时 www 没有作为「文件夹引用」加进 Resources。\n" +
                              "检查 ScribaMobile.xcodeproj 里 www 那一项是不是蓝色文件夹图标（folder reference）。")
            return
        }

        let srv = LocalHTTPServer(root: www)
        do {
            let port = try srv.start()
            self.server = srv
            if srv.usedRandomPort {
                /* 随机端口意味着换了 origin，之前写的东西会「看不见」。
                   这种事必须当场告诉用户，不能让他以为数据丢了。 */
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                    self?.toastLine("端口被占用，本次以临时端口启动；重启后可能看不到之前的内容")
                }
            }
            let url = URL(string: "http://127.0.0.1:\(port)/index.html")!
            webView.load(URLRequest(url: url))
        } catch {
            showFatal(title: "本地服务没起来",
                      detail: "端口分配或监听失败：\n\(error.localizedDescription)\n\n" +
                              "这通常是系统资源紧张。点下面重试。")
        }
    }

    // MARK: - 轻提示（不打断操作）

    private func toastLine(_ text: String) {
        let lab = UILabel()
        lab.text = text
        lab.font = .systemFont(ofSize: 12.5)
        lab.textColor = .white
        lab.backgroundColor = UIColor(white: 0.12, alpha: 0.92)
        lab.textAlignment = .center
        lab.numberOfLines = 0
        lab.layer.cornerRadius = 10
        lab.clipsToBounds = true
        lab.alpha = 0
        lab.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(lab)
        NSLayoutConstraint.activate([
            lab.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            lab.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            lab.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -24)
        ])
        UIView.animate(withDuration: 0.25, animations: { lab.alpha = 1 }) { _ in
            UIView.animate(withDuration: 0.35, delay: 3.2, animations: { lab.alpha = 0 }) { _ in
                lab.removeFromSuperview()
            }
        }
    }

    // MARK: - 错误界面（绝不留白屏）

    private func showFatal(title: String, detail: String) {
        hideFatal()
        let box = UIView()
        box.backgroundColor = .white
        box.translatesAutoresizingMaskIntoConstraints = false

        let t = UILabel()
        t.text = title
        t.font = .systemFont(ofSize: 17, weight: .semibold)
        t.textColor = UIColor(white: 0.09, alpha: 1)
        t.textAlignment = .center
        t.numberOfLines = 0
        t.translatesAutoresizingMaskIntoConstraints = false

        let d = UILabel()
        d.text = detail
        d.font = .systemFont(ofSize: 13)
        d.textColor = UIColor(white: 0.42, alpha: 1)
        d.textAlignment = .left
        d.numberOfLines = 0
        d.translatesAutoresizingMaskIntoConstraints = false

        let btn = UIButton(type: .system)
        btn.setTitle("重试", for: .normal)
        btn.titleLabel?.font = .systemFont(ofSize: 15, weight: .semibold)
        btn.backgroundColor = UIColor(white: 0.09, alpha: 1)
        btn.setTitleColor(.white, for: .normal)
        btn.layer.cornerRadius = 10
        btn.translatesAutoresizingMaskIntoConstraints = false
        btn.addTarget(self, action: #selector(retryTapped), for: .touchUpInside)

        box.addSubview(t)
        box.addSubview(d)
        box.addSubview(btn)
        view.addSubview(box)

        NSLayoutConstraint.activate([
            box.topAnchor.constraint(equalTo: view.topAnchor),
            box.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            box.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            box.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            t.topAnchor.constraint(equalTo: box.safeAreaLayoutGuide.topAnchor, constant: 80),
            t.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 28),
            t.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -28),

            d.topAnchor.constraint(equalTo: t.bottomAnchor, constant: 14),
            d.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 28),
            d.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -28),

            btn.topAnchor.constraint(equalTo: d.bottomAnchor, constant: 24),
            btn.centerXAnchor.constraint(equalTo: box.centerXAnchor),
            btn.widthAnchor.constraint(equalToConstant: 140),
            btn.heightAnchor.constraint(equalToConstant: 44)
        ])
        overlay = box
    }

    private func hideFatal() {
        overlay?.removeFromSuperview()
        overlay = nil
    }

    @objc private func retryTapped() {
        hideFatal()
        server?.stop()
        server = nil
        boot()
    }

    // MARK: - 安全区 → 页面 CSS 变量

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        pushInsets()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        pushInsets()
    }

    /// 把系统安全区（刘海 / 下方横条）换算成给页面的 CSS 变量。
    /// 和安卓版同一个契约：window.__lxApplyInsets({top,bottom,left,right})，单位是 CSS px。
    private func pushInsets() {
        guard let wv = webView else { return }
        let ins = view.safeAreaInsets
        // WebView 是全屏的（不缩进），所以页面拿到的就是需要让开的量
        let s = String(format: "{\"top\":%.1f,\"bottom\":%.1f,\"left\":%.1f,\"right\":%.1f}",
                       ins.top, ins.bottom, ins.left, ins.right)
        let js = "if(window.__lxApplyInsets){try{window.__lxApplyInsets(\(s))}catch(e){}}"
        wv.evaluateJavaScript(js, completionHandler: nil)
    }

    /// 键盘高度**不由 Swift 管**。
    ///
    /// 最早这里监听 keyboardWillChangeFrame 把高度发给页面，但我查了页面的
    /// __lxApplyInsets 实现，它只认 top/bottom/left/right —— 发过去的 keyboard
    /// 字段会被直接忽略（不报错，但也不生效）。
    ///
    /// 现在改成由 web 层自己用 visualViewport 算（app.js 的 installViewportWatch），
    /// 两边共一套逻辑，安卓/iOS 行为一致，也只需要在一个地方修。
    /// Swift 这边只管安全区（刘海 / 下方横条），那部分是原生的。
}

// MARK: - 导航

extension RootViewController: WKNavigationDelegate {

    /// 站内导航放行；外部链接交给 Safari，不把用户困在 App 里
    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow); return
        }
        if let host = url.host, host == "127.0.0.1" || host == "localhost" {
            decisionHandler(.allow); return
        }
        if url.scheme == "http" || url.scheme == "https" {
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
            decisionHandler(.cancel); return
        }
        // mailto: tel: 等
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
        decisionHandler(.cancel)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        reportLoadFailure(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        reportLoadFailure(error)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        hideFatal()
        pushInsets()
    }

    private func reportLoadFailure(_ error: Error) {
        let ns = error as NSError
        // -999 是「取消」，属于正常导航，不算错误
        if ns.code == NSURLErrorCancelled { return }
        let addr = webView.url?.absoluteString ?? "(未知)"
        showFatal(title: "页面没加载出来",
                  detail: "地址：\(addr)\n错误：\(ns.localizedDescription)（code \(ns.code)）\n\n" +
                          "如果反复出现，用 Mac 上的 Safari →「开发」→ 这台设备 → 查看控制台日志。")
    }
}

// MARK: - JS 弹窗 / 输入框

extension RootViewController: WKUIDelegate {

    /// 页面用普通 alert/confirm 的地方，转成原生弹窗
    func webView(_ webView: WKWebView,
                 runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping () -> Void) {
        let ac = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        ac.addAction(UIAlertAction(title: "好", style: .default) { _ in completionHandler() })
        present(ac, animated: true)
    }

    func webView(_ webView: WKWebView,
                 runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (Bool) -> Void) {
        let ac = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        ac.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(false) })
        ac.addAction(UIAlertAction(title: "确定", style: .default) { _ in completionHandler(true) })
        present(ac, animated: true)
    }
}

// MARK: - 原生相册多选
/* 为什么不用 runOpenPanel
   ———————————————————————————————————————————————————————————————
   WKWebView 的 runOpenPanelWithParameters 在 iOS 上长期是私有能力，
   到 iOS 18.4 才随 SDK 公开（WKOpenPanelParameters）。本 App 最低支持
   iOS 15，写上去直接编译失败：
     error: 'WKOpenPanelParameters' is only available in iOS 18.4 or newer
   所以不走那条路，改成一条自己的桥：
     · 页面点「从相册选图」→ postMessage("pickImages")
     · 原生弹 PHPickerViewController，selectionLimit = 0（不限张数）
     · 选完把图片压到最长边 2048 / JPEG 0.85，转 base64 回传页面
     · 页面照原来的 /api/gallery 或 /api/char 接口逐张上传
   好处：iOS 15 起全支持，多选真正可用，也不依赖任何未公开 API。

   注意：<input type="file"> 本身仍然保留（挂载 txt 要用），
   这里只是给「选图片」多开一条更顺的路。
   ----------------------------------------------------------------- */
extension RootViewController: WKScriptMessageHandler, PHPickerViewControllerDelegate {

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        if message.name == "scribaStore" {
            if let b = message.body as? [String: Any] { handleStore(b) }
            return
        }
        guard message.name == "pickImages" else { return }
        var ctx = ""
        if let b = message.body as? [String: Any], let c = b["ctx"] as? String { ctx = c }
        /* 只留字母数字和竖线，后面要拼进 JS 字符串 */
        pendingPickContext = ctx.filter { $0.isLetter || $0.isNumber || $0 == "|" }

        var cfg = PHPickerConfiguration(photoLibrary: .shared())
        cfg.selectionLimit = 0          /* 0 = 不限张数，这是「一次只能传一张」的修法 */
        cfg.filter = .images
        cfg.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: cfg)
        picker.delegate = self
        present(picker, animated: true)
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        let ctx = pendingPickContext
        pendingPickContext = ""
        if results.isEmpty { return }

        /* ★ 关键：**一张一张** 回传给页面，不能拼成一个 JSON 数组一次性丢过去。
           14 张 2048 的图转 base64 ≈ 25~30MB，拼成一个 JS 字符串交给
           evaluateJavaScript，内存峰值是整个字符串再复制一份 ——
           iOS 的 WebView 进程会被 jetsam 直接杀掉，表现就是「闪退」。
           而且崩在这条注入里，页面根本没拿到图，所以「重开也没换上」。

           现在：
             · 先并发把图**压到 1600 并以 JPEG 0.8** 存成临时文件（不驻留内存）
             · 再逐条 evaluateJavaScript，一条一张
           这样峰值只跟单张图有关（约 300KB），与张数无关。 */
        let ctxSafe = ctx.isEmpty ? "other" : ctx
        let group = DispatchGroup()
        let lock = NSLock()
        var files: [String] = []      /* 存临时文件路径，不存 base64 */
        let fm = FileManager.default

        for r in results {
            let provider = r.itemProvider
            guard provider.canLoadObject(ofClass: UIImage.self) else { continue }
            group.enter()
            provider.loadObject(ofClass: UIImage.self) { obj, _ in
                defer { group.leave() }
                guard let img = obj as? UIImage else { return }
                let small = img.scriba_resized(maxSide: 1600)
                guard let data = small.jpegData(compressionQuality: 0.80) else { return }
                let dst = fm.temporaryDirectory
                    .appendingPathComponent("scriba_\(UUID().uuidString).jpg")
                do {
                    try data.write(to: dst)
                    lock.lock(); files.append(dst.path); lock.unlock()
                } catch { /* 单张失败不连坐整批 */ }
            }
        }

        group.notify(queue: .main) { [weak self] in
            guard let self = self, !files.isEmpty else { return }
            self.pushNext(files, index: 0, ctx: ctxSafe)
        }
    }

    /// 逐条注入。每条都等上一条执行完，保证任何时刻内存里只有一张图。
    private func pushNext(_ files: [String], index: Int, ctx: String) {
        if index >= files.count { return }
        let path = files[index]
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            guard let data = FileManager.default.contents(atPath: path) else {
                DispatchQueue.main.async { self.pushNext(files, index: index + 1, ctx: ctx) }
                return
            }
            let b64 = "data:image/jpeg;base64," + data.base64EncodedString()
            /* 单个元素数组：协议不变，依然是 __nativePickedImages(list, ctx)，
               页面那边按顺序处理就行。 */
            let payload: [[String: Any]] = [["dataUrl": b64, "name": "photo"]]
            guard let json = try? JSONSerialization.data(withJSONObject: payload),
                  let arr = String(data: json, encoding: .utf8) else {
                DispatchQueue.main.async { self.pushNext(files, index: index + 1, ctx: ctx) }
                return
            }
            DispatchQueue.main.async {
                let js = "window.__nativePickedImages(\(arr), \"\(ctx)\");"
                self.webView.evaluateJavaScript(js) { _, err in
                    if let err = err { NSLog("nativePickedImages 注入失败: \(err)") }
                    /* 把这一张的临时文件删掉，别在沙盒里攒 */
                    try? FileManager.default.removeItem(atPath: path)
                    /* 给页面和系统一点喘息时间，避免连续注入又把内存顶上去 */
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                        self.pushNext(files, index: index + 1, ctx: ctx)
                    }
                }
            }
        }
    }
}

private extension UIImage {
    /// 等比缩到最长边 maxSide；本来就小就原样返回
    func scriba_resized(maxSide: CGFloat) -> UIImage {
        let w = size.width, h = size.height
        let m = max(w, h)
        if m <= maxSide || m <= 0 { return self }
        let k = maxSide / m
        let nw = max(1, (w * k).rounded()), nh = max(1, (h * k).rounded())
        let fmt = UIGraphicsImageRendererFormat.default()
        fmt.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: nw, height: nh), format: fmt).image { _ in
            draw(in: CGRect(x: 0, y: 0, width: nw, height: nh))
        }
    }
}

// MARK: - 跨重装保留（Keychain 配置 + Documents 自动备份 + 文件选择）

/// 两样东西：
///   · Keychain：模型配置（含 API Key）。iOS 在删掉 App 之后 Keychain 条目仍然保留，
///     所以重装新版本不用再填一次 Key。
///   · Documents/scriba-backup.json：整本书的自动备份。Info.plist 里开了
///     UIFileSharingEnabled，所以「文件」App → 我的 iPhone → Scriba 能看到它。
enum ScribaStore {
    private static let service = "com.scriba.novel"

    static func keychainSet(_ account: String, _ value: String) {
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(base as CFDictionary)
        var add = base
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let st = SecItemAdd(add as CFDictionary, nil)
        if st != errSecSuccess { NSLog("scriba keychain set 失败: \(st)") }
    }

    static func keychainGet(_ account: String) -> String? {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var out: CFTypeRef?
        let st = SecItemCopyMatching(q as CFDictionary, &out)
        guard st == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    static func backupURL() -> URL {
        let fm = FileManager.default
        let dir = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent("scriba-backup.json")
    }

    /// 把任意字符串变成安全的 JS 字面量（页面里要用 evaluateJavaScript 传文本）
    static func jsString(_ s: String) -> String {
        var out = "\""
        for u in s.unicodeScalars {
            switch u {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{2028}": out += "\\u2028"
            case "\u{2029}": out += "\\u2029"
            default:
                if u.value < 0x20 {
                    out += String(format: "\\u%04x", u.value)
                } else {
                    out.unicodeScalars.append(u)
                }
            }
        }
        out += "\""
        return out
    }
}

extension RootViewController: UIDocumentPickerDelegate {

    /// 页面 postMessage 过来的所有存储相关动作
    func handleStore(_ body: [String: Any]) {
        let act = body["act"] as? String ?? ""
        switch act {
        case "kset":
            let k = body["key"] as? String ?? ""
            let v = body["value"] as? String ?? ""
            if !k.isEmpty { ScribaStore.keychainSet(k, v) }

        case "backupStart":
            backupBuf = ""

        case "backupChunk":
            if let d = body["data"] as? String { backupBuf += d }

        case "backupEnd":
            let url = ScribaStore.backupURL()
            do {
                try backupBuf.write(to: url, atomically: true, encoding: .utf8)
            } catch {
                NSLog("scriba 备份写失败: \(error)")
            }
            backupBuf = ""

        case "backupRead":
            var txt = ""
            if let t = try? String(contentsOf: ScribaStore.backupURL(), encoding: .utf8) { txt = t }
            deliverText(txt, prefix: "__scribaBackup")

        case "lanInfo":
            /* 手机自己在 WiFi 上的地址 —— 页面拿它扫局域网找电脑（连电脑） */
            deliverLan()

        case "pickFile":
            let picker = UIDocumentPickerViewController(
                forOpeningContentTypes: [UTType.json, UTType.plainText], asCopy: true)
            picker.delegate = self
            picker.allowsMultipleSelection = false
            present(picker, animated: true)

        default:
            break
        }
    }

    /// 当前 WiFi（en*）上的 IPv4 + 子网掩码，交给页面的 window.__SCRIBA_LAN。
    /// 页面用它在同一个网段里扫 8790 端口找电脑（.local 在 WKWebView 里解析不了，
    /// 而「连电脑」要的是同一个 WiFi 直连，所以只能拿到网段自己扫）。
    func deliverLan() {
        var ip = ""
        var mask = ""
        var found: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&found) == 0, let first = found {
            var p: UnsafeMutablePointer<ifaddrs>? = first
            while let cur = p {
                let flags = cur.pointee.ifa_flags
                let up = (flags & UInt32(IFF_UP)) != 0
                let loop = (flags & UInt32(IFF_LOOPBACK)) != 0
                if up && !loop, let addr = cur.pointee.ifa_addr,
                   Int32(addr.pointee.sa_family) == AF_INET {
                    let nm = String(cString: cur.pointee.ifa_name)
                    if nm.hasPrefix("en") {
                        ip = RootViewController.numHost(addr)
                        if let m = cur.pointee.ifa_netmask {
                            mask = RootViewController.numHost(m)
                        }
                        if !ip.isEmpty { break }
                    }
                }
                p = cur.pointee.ifa_next
            }
            freeifaddrs(found)
        }
        let js = "window.__SCRIBA_LAN = {ip: " + ScribaStore.jsString(ip) +
            ", mask: " + ScribaStore.jsString(mask) + "};" +
            " window.__SCRIBA_LAN_DONE && window.__SCRIBA_LAN_DONE();"
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    /// sockaddr → 「192.168.5.21」这样的点分字符串（只做数字地址，不做反解）
    static func numHost(_ sa: UnsafePointer<sockaddr>) -> String {
        var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let rc = getnameinfo(sa, socklen_t(sa.pointee.sa_len),
                             &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST)
        if rc != 0 { return "" }
        return buf.withUnsafeBufferPointer { pt in
            return pt.baseAddress == nil ? "" : String(cString: pt.baseAddress!)
        }
    }

    /// 把一大段文本分片交给页面    /// 把一大段文本分片交给页面（一次 20 万字符，避免 evaluateJavaScript 内存峰值）
    func deliverText(_ text: String, prefix: String) {
        var idx = 0
        var start = text.startIndex
        let chunk = 200_000
        func next() {
            if start >= text.endIndex {
                webView.evaluateJavaScript("window.\(prefix)Done && window.\(prefix)Done();", completionHandler: nil)
                return
            }
            let end = text.index(start, offsetBy: chunk, limitedBy: text.endIndex) ?? text.endIndex
            let part = String(text[start..<end])
            let js = "window.\(prefix)Chunk && window.\(prefix)Chunk(\(idx), \(ScribaStore.jsString(part)));"
            webView.evaluateJavaScript(js) { _, _ in
                start = end
                idx += 1
                DispatchQueue.main.async { next() }
            }
        }
        next()
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let u = urls.first else { return }
        let scoped = u.startAccessingSecurityScopedResource()
        defer { if scoped { u.stopAccessingSecurityScopedResource() } }
        if let t = try? String(contentsOf: u, encoding: .utf8) {
            deliverText(t, prefix: "__scribaFile")
        } else {
            toastLine("这个文件读不了")
        }
    }
}
