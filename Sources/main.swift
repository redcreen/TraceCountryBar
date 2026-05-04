import AppKit
import CFNetwork
import Foundation

final class StatusBarContentView: NSControl {
    private let firstLineLabel = NSTextField(labelWithString: "chatgpt:... | claude:...")
    private let secondLineLabel = NSTextField(labelWithString: "cip.cc:...")

    var isAlerted = false {
        didSet { updateColors() }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    func update(firstLine: String, secondLine: String) {
        firstLineLabel.stringValue = firstLine
        secondLineLabel.stringValue = secondLine
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    override var intrinsicContentSize: NSSize {
        let width = max(firstLineLabel.intrinsicContentSize.width, secondLineLabel.intrinsicContentSize.width) + 16
        return NSSize(width: width, height: 28)
    }

    override func layout() {
        super.layout()
        let contentBounds = bounds.insetBy(dx: 8, dy: 3)
        let halfHeight = contentBounds.height / 2
        firstLineLabel.frame = NSRect(x: contentBounds.minX, y: contentBounds.minY + halfHeight, width: contentBounds.width, height: halfHeight)
        secondLineLabel.frame = NSRect(x: contentBounds.minX, y: contentBounds.minY - 1, width: contentBounds.width, height: halfHeight)
    }

    override func mouseDown(with event: NSEvent) {
        _ = target?.perform(action, with: self)
    }

    private func setup() {
        wantsLayer = true

        firstLineLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        secondLineLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        firstLineLabel.alignment = .left
        secondLineLabel.alignment = .left
        firstLineLabel.lineBreakMode = .byClipping
        secondLineLabel.lineBreakMode = .byClipping

        addSubview(firstLineLabel)
        addSubview(secondLineLabel)
        updateColors()
    }

    private func updateColors() {
        let color = isAlerted ? NSColor.systemRed : NSColor.labelColor
        firstLineLabel.textColor = color
        secondLineLabel.textColor = color
    }
}

enum ProxyEnvironmentProvider {
    static func proxyEnvironment() -> [String: String] {
        let shellEnvironment = loadEnvironmentFromLoginShell()
        if hasProxy(in: shellEnvironment) {
            return shellEnvironment
        }

        return ProcessInfo.processInfo.environment
    }

    private static func hasProxy(in env: [String: String]) -> Bool {
        let keys = ["ALL_PROXY", "all_proxy", "HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy"]
        return keys.contains { key in
            guard let value = env[key] else { return false }
            return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    private static func loadEnvironmentFromLoginShell() -> [String: String] {
        let shellPath = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shellPath)
        process.arguments = ["-l", "-c", "env"]

        let outputPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = Pipe()

        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            return [:]
        }

        guard process.terminationStatus == 0 else {
            return [:]
        }

        let data = outputPipe.fileHandleForReading.readDataToEndOfFile()
        guard let text = String(data: data, encoding: .utf8) else {
            return [:]
        }

        var env: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            env[String(parts[0])] = String(parts[1])
        }
        return env
    }
}

struct TraceEndpoint: Sendable {
    let title: String
    let url: URL
    let responseFormat: ResponseFormat
}

enum ResponseFormat: Sendable {
    case keyValueLine(field: String)
    case json(field: String)
    case cipCCAddress
    case ipipMyIP
}

struct TraceResult: Sendable {
    let endpoint: TraceEndpoint
    let mode: ProxyMode
    let value: String
}

struct ProxyInfo: Sendable {
    let rawValue: String
    let url: URL
}

enum ProxyMode: String, CaseIterable, Sendable {
    case useProxy = "Proxy"
    case direct = "Direct"
}

enum TraceError: LocalizedError {
    case invalidResponse
    case missingValue
    case requestFailed(endpoint: TraceEndpoint, mode: ProxyMode)
    case proxyNotConfigured

    var errorDescription: String? {
        switch self {
        case .invalidResponse:
            return "invalid response"
        case .missingValue:
            return "missing field"
        case .requestFailed:
            return "request failed"
        case .proxyNotConfigured:
            return "proxy not configured"
        }
    }
}

final class TraceService: @unchecked Sendable {
    private let proxiedSession: URLSession
    private let forcedProxyCountryURL = URL(string: "https://ipinfo.io/country")!

    init() {
        self.proxiedSession = URLSession(configuration: Self.makeProxiedConfiguration())
    }

    func fetchValue(for endpoint: TraceEndpoint, mode: ProxyMode) async throws -> TraceResult {
        let value: String

        switch mode {
        case .useProxy:
            value = try await fetchViaURLSession(for: endpoint)
        case .direct:
            value = try await fetchViaCurlDirect(for: endpoint)
        }

        return TraceResult(endpoint: endpoint, mode: mode, value: value)
    }

    func currentProxyInfo() -> ProxyInfo? {
        Self.preferredProxyInfo()
    }

    func fetchForcedProxyCountryCode() async throws -> String {
        guard let proxyInfo = Self.preferredProxyInfo() else {
            throw TraceError.proxyNotConfigured
        }

        let result = try await runCurl(url: forcedProxyCountryURL, proxy: proxyInfo.rawValue)
        guard result.status == 0 else {
            throw TraceError.invalidResponse
        }

        let trimmed = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 2 else {
            throw TraceError.invalidResponse
        }
        return trimmed.uppercased()
    }

    private func fetchViaURLSession(for endpoint: TraceEndpoint) async throws -> String {
        var request = URLRequest(url: endpoint.url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 10

        let (data, response) = try await proxiedSession.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse,
              200..<300 ~= httpResponse.statusCode else {
            throw TraceError.invalidResponse
        }

        let body = String(decoding: data, as: UTF8.self)
        return try parseValue(from: data, body: body, format: endpoint.responseFormat)
    }

    private func fetchViaCurlDirect(for endpoint: TraceEndpoint) async throws -> String {
        let result = try await runCurl(url: endpoint.url, proxy: nil)
        guard result.status == 0 else {
            throw TraceError.invalidResponse
        }

        return try parseValue(
            from: Data(result.output.utf8),
            body: result.output,
            format: endpoint.responseFormat
        )
    }

    private func runCurl(url: URL, proxy: String?) async throws -> (status: Int32, output: String) {
        try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            var arguments = ["-fsSL", "--connect-timeout", "10", "--max-time", "15"]
            if let proxy {
                arguments += ["--proxy", proxy]
            } else {
                arguments += ["--noproxy", "*"]
            }
            arguments.append(url.absoluteString)
            process.arguments = arguments

            var environment = ProcessInfo.processInfo.environment
            let keysToClear = [
                "ALL_PROXY", "all_proxy",
                "HTTPS_PROXY", "https_proxy",
                "HTTP_PROXY", "http_proxy",
                "NO_PROXY", "no_proxy",
            ]
            for key in keysToClear {
                environment.removeValue(forKey: key)
            }
            process.environment = environment

            let stdout = Pipe()
            let stderr = Pipe()
            process.standardOutput = stdout
            process.standardError = stderr

            process.terminationHandler = { process in
                let data = stdout.fileHandleForReading.readDataToEndOfFile()
                let errorData = stderr.fileHandleForReading.readDataToEndOfFile()
                let output = String(data: data, encoding: .utf8) ?? ""
                let errorOutput = String(data: errorData, encoding: .utf8) ?? ""
                continuation.resume(returning: (process.terminationStatus, output.isEmpty ? errorOutput : output))
            }

            do {
                try process.run()
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }

    private func parseValue(from data: Data, body: String, format: ResponseFormat) throws -> String {
        switch format {
        case .keyValueLine(let field):
            return parseLineValue(field: field, from: body)
        case .json(let field):
            return try parseJSONValue(field: field, from: data)
        case .cipCCAddress:
            return parseCipCCAddress(from: body)
        case .ipipMyIP:
            return parseIpipLocation(from: body)
        }
    }

    private func parseLineValue(field: String, from body: String) -> String {
        for line in body.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            if parts[0] == field {
                return String(parts[1])
            }
        }
        return "N/A"
    }

    private func parseJSONValue(field: String, from data: Data) throws -> String {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw TraceError.invalidResponse
        }

        if let value = object[field] as? String, !value.isEmpty {
            return value
        }

        throw TraceError.missingValue
    }

    private func parseCipCCAddress(from body: String) -> String {
        for line in body.split(whereSeparator: \.isNewline) {
            let trimmedLine = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedLine.hasPrefix("地址") || trimmedLine.hasPrefix("地址\t") {
                let parts = trimmedLine.split(separator: ":", maxSplits: 1)
                if parts.count == 2 {
                    return parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }
        return "N/A"
    }

    private func parseIpipLocation(from body: String) -> String {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let range = trimmed.range(of: "来自于：") else {
            return "N/A"
        }
        return String(trimmed[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func makeProxiedConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 15
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData

        if let proxyDictionary = makeProxyDictionary() {
            configuration.connectionProxyDictionary = proxyDictionary
        }

        return configuration
    }

    private static func makeProxyDictionary() -> [AnyHashable: Any]? {
        guard let proxyInfo = preferredProxyInfo() else {
            return nil
        }

        var dictionary: [AnyHashable: Any] = [:]
        let proxyURL = proxyInfo.url

        switch proxyURL.scheme?.lowercased() {
        case "socks5", "socks5h", "socks":
            dictionary[kCFNetworkProxiesSOCKSEnable as String] = true
            dictionary[kCFNetworkProxiesSOCKSProxy as String] = proxyURL.host
            dictionary[kCFNetworkProxiesSOCKSPort as String] = proxyURL.port ?? 1080
        case "http", "https":
            dictionary[kCFNetworkProxiesHTTPEnable as String] = true
            dictionary[kCFNetworkProxiesHTTPProxy as String] = proxyURL.host
            dictionary[kCFNetworkProxiesHTTPPort as String] = proxyURL.port ?? 80
            dictionary[kCFNetworkProxiesHTTPSEnable as String] = true
            dictionary[kCFNetworkProxiesHTTPSProxy as String] = proxyURL.host
            dictionary[kCFNetworkProxiesHTTPSPort as String] = proxyURL.port ?? 80
        default:
            return nil
        }

        return dictionary
    }

    private static func preferredProxyInfo() -> ProxyInfo? {
        let env = ProxyEnvironmentProvider.proxyEnvironment()
        let candidates = [
            env["ALL_PROXY"],
            env["all_proxy"],
            env["HTTPS_PROXY"],
            env["https_proxy"],
            env["HTTP_PROXY"],
            env["http_proxy"],
        ]

        for candidate in candidates {
            guard let candidate, let url = URL(string: candidate), url.host != nil else { continue }
            return ProxyInfo(rawValue: candidate, url: url)
        }

        return nil
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let endpoints: [TraceEndpoint] = [
        TraceEndpoint(
            title: "chatgpt.com",
            url: URL(string: "https://chatgpt.com/cdn-cgi/trace")!,
            responseFormat: .keyValueLine(field: "loc")
        ),
        TraceEndpoint(
            title: "claude.ai",
            url: URL(string: "https://claude.ai/cdn-cgi/trace")!,
            responseFormat: .keyValueLine(field: "loc")
        ),
        TraceEndpoint(
            title: "www.cloudflare.com",
            url: URL(string: "https://www.cloudflare.com/cdn-cgi/trace")!,
            responseFormat: .keyValueLine(field: "loc")
        ),
        TraceEndpoint(
            title: "ipinfo.io",
            url: URL(string: "https://ipinfo.io/")!,
            responseFormat: .json(field: "country")
        ),
        TraceEndpoint(
            title: "china-ipip",
            url: URL(string: "http://myip.ipip.net")!,
            responseFormat: .ipipMyIP
        ),
        TraceEndpoint(
            title: "china-cip",
            url: URL(string: "https://www.cip.cc/")!,
            responseFormat: .cipCCAddress
        ),
    ]

    private let traceService = TraceService()
    private var statusItem: NSStatusItem!
    private var statusContentView: StatusBarContentView!
    private var menu: NSMenu!
    private var headerItem: NSMenuItem!
    private var endpointItems: [String: NSMenuItem] = [:]
    private var proxyInfoItem: NSMenuItem!
    private var forcedProxyItem: NSMenuItem!
    private var lastUpdatedItem: NSMenuItem!
    private var refreshTask: Task<Void, Never>?
    private var refreshTimer: Timer?
    private var latestValues: [String: [ProxyMode: String]] = [:]
    private var latestForcedProxyCountry = "..."

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        setupStatusItem()
        refresh()
        startRefreshTimer()
    }

    func applicationWillTerminate(_ notification: Notification) {
        refreshTask?.cancel()
        refreshTimer?.invalidate()
    }

    func menuWillOpen(_ menu: NSMenu) {
        refresh()
    }

    @objc private func refreshAction(_ sender: Any?) {
        refresh()
    }

    @objc private func quitAction(_ sender: Any?) {
        NSApp.terminate(nil)
    }

    @objc private func timerRefresh(_ sender: Any?) {
        refresh()
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusContentView = StatusBarContentView(frame: NSRect(x: 0, y: 0, width: 220, height: 22))
        statusContentView.toolTip = "Show trace values for proxy and direct requests"
        statusContentView.target = self
        statusContentView.action = #selector(statusItemClicked(_:))
        statusItem.view = statusContentView

        menu = NSMenu()
        menu.delegate = self

        headerItem = NSMenuItem()
        headerItem.isEnabled = false
        menu.addItem(headerItem)

        for endpoint in endpoints {
            let item = NSMenuItem()
            item.isEnabled = false
            endpointItems[endpoint.title] = item
            menu.addItem(item)
        }

        menu.addItem(.separator())

        proxyInfoItem = NSMenuItem(title: "Proxy: detecting...", action: nil, keyEquivalent: "")
        proxyInfoItem.isEnabled = false
        menu.addItem(proxyInfoItem)

        forcedProxyItem = NSMenuItem(title: "Forced Proxy Country: ...", action: nil, keyEquivalent: "")
        forcedProxyItem.isEnabled = false
        menu.addItem(forcedProxyItem)

        lastUpdatedItem = NSMenuItem(title: "Last updated: never", action: nil, keyEquivalent: "")
        lastUpdatedItem.isEnabled = false
        menu.addItem(lastUpdatedItem)

        menu.addItem(.separator())

        let refreshItem = NSMenuItem(title: "Refresh Now", action: #selector(refreshAction(_:)), keyEquivalent: "r")
        refreshItem.target = self
        menu.addItem(refreshItem)

        let quitItem = NSMenuItem(title: "Quit", action: #selector(quitAction(_:)), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
        updateTableDisplay()
        updateProxyInfoItem()
        updateStatusButtonAppearance()
    }

    @objc private func statusItemClicked(_ sender: Any?) {
        statusItem.popUpMenu(menu)
    }

    private func startRefreshTimer() {
        refreshTimer = Timer.scheduledTimer(
            timeInterval: 300,
            target: self,
            selector: #selector(timerRefresh(_:)),
            userInfo: nil,
            repeats: true
        )
    }

    private func refresh() {
        refreshTask?.cancel()
        setLoadingState()

        let endpoints = self.endpoints
        let traceService = self.traceService

        refreshTask = Task { [weak self] in
            guard let self else { return }

            await withTaskGroup(of: Result<TraceResult, Error>.self) { group in
                for endpoint in endpoints {
                    for mode in ProxyMode.allCases {
                        group.addTask { [traceService] in
                            do {
                                return .success(try await traceService.fetchValue(for: endpoint, mode: mode))
                            } catch {
                                return .failure(TraceError.requestFailed(endpoint: endpoint, mode: mode))
                            }
                        }
                    }
                }

                for await result in group {
                    guard !Task.isCancelled else { return }
                    applyRefreshResult(result)
                }
            }

            do {
                latestForcedProxyCountry = try await traceService.fetchForcedProxyCountryCode()
            } catch {
                latestForcedProxyCountry = "ERR"
            }

            guard !Task.isCancelled else { return }
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
            lastUpdatedItem.title = "Last updated: \(formatter.string(from: Date())) | auto refresh: 5 min"
            updateProxyInfoItem()
            updateAuxiliaryMenuItems()
            updateStatusButtonAppearance()
        }
    }

    private func setLoadingState() {
        latestValues = [:]
        latestForcedProxyCountry = "..."
        updateTableDisplay()
        updateProxyInfoItem()
        lastUpdatedItem.title = "Last updated: refreshing... | auto refresh: 5 min"
        updateAuxiliaryMenuItems()
        updateStatusButtonAppearance()
    }

    private func applyRefreshResult(_ result: Result<TraceResult, Error>) {
        switch result {
        case .success(let traceResult):
            var values = latestValues[traceResult.endpoint.title, default: [:]]
            values[traceResult.mode] = traceResult.value
            latestValues[traceResult.endpoint.title] = values
        case .failure(let error):
            if case let TraceError.requestFailed(endpoint, mode) = error {
                var values = latestValues[endpoint.title, default: [:]]
                values[mode] = "error"
                latestValues[endpoint.title] = values
            }
        }

        updateTableDisplay()
        updateStatusButtonAppearance()
    }

    private func updateTableDisplay() {
        headerItem.attributedTitle = attributedRow(
            name: "URL",
            proxyValue: "Proxy",
            directValue: "Direct",
            isHeader: true
        )

        for endpoint in endpoints {
            let values = latestValues[endpoint.title] ?? [:]
            let proxyValue = values[.useProxy] ?? "loading..."
            let directValue = values[.direct] ?? "loading..."
            endpointItems[endpoint.title]?.attributedTitle = attributedRow(
                name: endpoint.title,
                proxyValue: proxyValue,
                directValue: directValue,
                isHeader: false
            )
        }
    }

    private func attributedRow(name: String, proxyValue: String, directValue: String, isHeader: Bool) -> NSAttributedString {
        let row = "\(padded(name, to: 20))  \(padded(proxyValue, to: 14))  \(padded(directValue, to: 14))"

        let fontSize: CGFloat = isHeader ? 12.5 : 12
        let color: NSColor = .labelColor

        return NSAttributedString(
            string: row,
            attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: fontSize, weight: isHeader ? .bold : .medium),
                .foregroundColor: color,
            ]
        )
    }

    private func updateAuxiliaryMenuItems() {
        proxyInfoItem.attributedTitle = NSAttributedString(
            string: proxyInfoItem.title,
            attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .medium),
                .foregroundColor: NSColor.labelColor,
            ]
        )

        forcedProxyItem.title = "Forced Proxy Country: \(latestForcedProxyCountry)"
        forcedProxyItem.attributedTitle = NSAttributedString(
            string: forcedProxyItem.title,
            attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .medium),
                .foregroundColor: NSColor.labelColor,
            ]
        )

        lastUpdatedItem.attributedTitle = NSAttributedString(
            string: lastUpdatedItem.title,
            attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .medium),
                .foregroundColor: NSColor.labelColor,
            ]
        )
    }

    private func padded(_ value: String, to width: Int) -> String {
        if value.count >= width {
            return String(value.prefix(width))
        }
        return value + String(repeating: " ", count: width - value.count)
    }

    private func updateStatusButtonAppearance() {
        let chatGPTValue = displayValue(for: "chatgpt.com")
        let claudeValue = displayValue(for: "claude.ai")
        let firstLine = "chatgpt:\(chatGPTValue) | claude:\(claudeValue)"
        let secondLine = "proxy:\(latestForcedProxyCountry.lowercased()) | china:\(cipStatusDisplayValue().lowercased())"
        let shouldHighlightRed = latestValues["chatgpt.com"]?[.useProxy]?.uppercased() == "US" ? false : latestValues["chatgpt.com"]?[.useProxy] != nil

        statusContentView.isAlerted = shouldHighlightRed
        statusContentView.update(firstLine: firstLine, secondLine: secondLine)
        statusItem.length = statusContentView.intrinsicContentSize.width
    }

    private func displayValue(for endpointTitle: String) -> String {
        guard let value = latestValues[endpointTitle]?[.useProxy], !value.isEmpty else {
            return "..."
        }
        return endpointTitle == "china-cip" ? value : value.lowercased()
    }

    private func cipStatusDisplayValue() -> String {
        guard let value = latestValues["china-cip"]?[.useProxy], !value.isEmpty else {
            return "..."
        }
        return countryCode(fromCipAddress: value)
    }

    private func ipipStatusDisplayValue() -> String {
        guard let value = latestValues["china-ipip"]?[.useProxy], !value.isEmpty else {
            return "..."
        }
        return countryCode(fromChineseLocation: value)
    }

    private func countryCode(fromCipAddress address: String) -> String {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return "..."
        }

        return countryCode(fromChineseLocation: trimmed)
    }

    private func countryCode(fromChineseLocation location: String) -> String {
        let trimmed = location.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return "..."
        }

        let mappings: [(String, String)] = [
            ("中国 香港", "HK"),
            ("中国 台湾", "TW"),
            ("中国 澳门", "MO"),
            ("中国", "CN"),
            ("美国", "US"),
            ("日本", "JP"),
            ("新加坡", "SG"),
            ("韩国", "KR"),
            ("德国", "DE"),
            ("法国", "FR"),
            ("英国", "GB"),
            ("荷兰", "NL"),
            ("加拿大", "CA"),
            ("澳大利亚", "AU"),
            ("俄罗斯", "RU"),
            ("印度", "IN"),
        ]

        for (prefix, code) in mappings where trimmed.hasPrefix(prefix) {
            return code
        }

        return "--"
    }

    private func updateProxyInfoItem() {
        if let proxyInfo = traceService.currentProxyInfo() {
            proxyInfoItem.title = "Proxy: \(proxyInfo.rawValue)"
        } else {
            proxyInfoItem.title = "Proxy: not found"
        }
        updateAuxiliaryMenuItems()
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
