import CryptoKit
import Foundation

public struct AppcastItem: Equatable, Sendable {
    public let build: Int
    public let shortVersion: String
    public let minimumSystemVersion: String?
    public let releaseNotes: String
    public let downloadURL: URL
    public let contentLength: Int64
    public let edSignature: String

    public init(
        build: Int,
        shortVersion: String,
        minimumSystemVersion: String?,
        releaseNotes: String,
        downloadURL: URL,
        contentLength: Int64,
        edSignature: String
    ) {
        self.build = build
        self.shortVersion = shortVersion
        self.minimumSystemVersion = minimumSystemVersion
        self.releaseNotes = releaseNotes
        self.downloadURL = downloadURL
        self.contentLength = contentLength
        self.edSignature = edSignature
    }
}

public enum AppcastParseError: LocalizedError, Equatable {
    case malformedXML

    public var errorDescription: String? {
        "The update feed could not be parsed."
    }
}

/// Cryptographic verification compatible with Sparkle 2's Ed25519 appcast and enclosure signatures.
public enum AppcastVerifier {
    private static let signatureCommentPrefix = "<!-- sparkle-signatures:"
    private static let commentEnd = "-->"

    /// Verifies the trailing `<!-- sparkle-signatures: ... -->` Ed25519 signature over the
    /// exact preceding appcast bytes, rejecting any trailing non-whitespace content after the
    /// signature block, and returns only the verified XML bytes.
    public static func verifiedFeedBytes(_ data: Data, publicKeyBase64: String) -> Data? {
        guard let keyData = Data(base64Encoded: publicKeyBase64),
              let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData),
              let marker = signatureCommentPrefix.data(using: .utf8),
              let markerRange = data.range(of: marker, options: .backwards) else {
            return nil
        }
        let signedBytes = data[data.startIndex..<markerRange.lowerBound]
        let trailer = String(decoding: data[markerRange.lowerBound..<data.endIndex], as: UTF8.self)
        guard let endRange = trailer.range(of: commentEnd) else { return nil }
        let afterTrailer = trailer[endRange.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard afterTrailer.isEmpty else { return nil }

        let commentBody = trailer[..<endRange.lowerBound]
        var signatureBase64: String?
        var declaredLength: Int?
        for line in commentBody.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("edSignature:") {
                signatureBase64 = trimmed.dropFirst("edSignature:".count).trimmingCharacters(in: .whitespaces)
            } else if trimmed.hasPrefix("length:") {
                declaredLength = Int(trimmed.dropFirst("length:".count).trimmingCharacters(in: .whitespaces))
            }
        }
        if let declaredLength, declaredLength != signedBytes.count {
            return nil
        }
        guard let signatureBase64,
              let signature = Data(base64Encoded: signatureBase64),
              publicKey.isValidSignature(signature, for: signedBytes) else {
            return nil
        }
        return Data(signedBytes)
    }

    public static func verifyFeed(_ data: Data, publicKeyBase64: String) -> Bool {
        verifiedFeedBytes(data, publicKeyBase64: publicKeyBase64) != nil
    }

    /// Verifies the raw archive bytes against Sparkle's `sparkle:edSignature` attribute.
    public static func verifyArchiveData(_ data: Data, signatureBase64: String, publicKeyBase64: String) -> Bool {
        guard let keyData = Data(base64Encoded: publicKeyBase64),
              let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData),
              let signature = Data(base64Encoded: signatureBase64) else {
            return false
        }
        return publicKey.isValidSignature(signature, for: data)
    }
}

/// Lightweight parser for Sparkle 2 RSS appcasts.
public enum AppcastParser {
    public static func parse(_ data: Data) throws -> [AppcastItem] {
        let delegate = ParserDelegate()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.delegate = delegate
        guard parser.parse(), !delegate.failed else {
            throw AppcastParseError.malformedXML
        }
        return delegate.items
    }

    public static func latestEligibleItem(
        in items: [AppcastItem],
        currentBuild: Int,
        osVersion: OperatingSystemVersion
    ) -> AppcastItem? {
        items
            .filter { $0.build > currentBuild && isSystemVersionSupported($0.minimumSystemVersion, current: osVersion) }
            .max { $0.build < $1.build }
    }

    public static func isSystemVersionSupported(
        _ minimum: String?,
        current: OperatingSystemVersion
    ) -> Bool {
        guard let minimum, !minimum.isEmpty else { return true }
        let parts = minimum.split(separator: ".").compactMap { Int($0) }
        guard !parts.isEmpty else { return true }
        let minMajor = parts[0]
        let minMinor = parts.count > 1 ? parts[1] : 0
        let minPatch = parts.count > 2 ? parts[2] : 0
        if current.majorVersion != minMajor { return current.majorVersion > minMajor }
        if current.minorVersion != minMinor { return current.minorVersion > minMinor }
        return current.patchVersion >= minPatch
    }

    /// Strips simple HTML tags (`<li>`, `<ul>`, `<p>`, `<br>`) from Sparkle release notes into plain bullets.
    public static func plainTextNotes(_ raw: String) -> String {
        guard raw.contains("<") else { return raw.trimmingCharacters(in: .whitespacesAndNewlines) }
        var text = raw
        text = text.replacingOccurrences(of: "(?i)<li[^>]*>", with: "• ", options: .regularExpression)
        text = text.replacingOccurrences(of: "(?i)</li>|<br\\s*/?>|</p>", with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        let entities: [(String, String)] = [
            ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'")
        ]
        for (entity, value) in entities { text = text.replacingOccurrences(of: entity, with: value) }
        return text
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    private final class ParserDelegate: NSObject, XMLParserDelegate {
        var items: [AppcastItem] = []
        var failed = false
        private var inItem = false
        private var buffer = ""

        private var build: Int?
        private var shortVersion = ""
        private var title = ""
        private var minimumSystemVersion: String?
        private var releaseNotes = ""
        private var downloadURL: URL?
        private var contentLength: Int64 = 0
        private var edSignature: String?

        func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
            failed = true
        }

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            let local = elementName.lowercased()
            if local == "item" {
                inItem = true
                build = nil
                shortVersion = ""
                title = ""
                minimumSystemVersion = nil
                releaseNotes = ""
                downloadURL = nil
                contentLength = 0
                edSignature = nil
                return
            }
            guard inItem else { return }
            buffer = ""
            if local == "enclosure" {
                if let urlString = attributeDict["url"],
                   let url = URL(string: urlString),
                   url.scheme?.lowercased() == "https" {
                    downloadURL = url
                }
                if let len = attributeDict["length"], let parsed = Int64(len) {
                    contentLength = parsed
                }
                edSignature = attributeDict["edSignature"] ?? attributeDict["sparkle:edSignature"]
                if let attrBuild = attributeDict["version"] ?? attributeDict["sparkle:version"],
                   let parsed = Int(attrBuild) {
                    build = parsed
                }
                if let attrShort = attributeDict["shortVersionString"] ?? attributeDict["sparkle:shortVersionString"] {
                    shortVersion = attrShort
                }
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if inItem { buffer.append(string) }
        }

        func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
            if inItem { buffer.append(String(decoding: CDATABlock, as: UTF8.self)) }
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            let local = elementName.lowercased()
            if local == "item" {
                inItem = false
                if let build,
                   let downloadURL,
                   let edSignature, !edSignature.isEmpty {
                    let version = shortVersion.isEmpty ? title : shortVersion
                    items.append(AppcastItem(
                        build: build,
                        shortVersion: version.isEmpty ? "\(build)" : version,
                        minimumSystemVersion: minimumSystemVersion,
                        releaseNotes: AppcastParser.plainTextNotes(releaseNotes),
                        downloadURL: downloadURL,
                        contentLength: contentLength,
                        edSignature: edSignature
                    ))
                }
                return
            }
            guard inItem else { return }
            let value = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
            switch local {
            case "version":
                if let parsed = Int(value) { build = parsed }
            case "shortversionstring":
                if !value.isEmpty { shortVersion = value }
            case "title":
                if !value.isEmpty { title = value }
            case "minimumsystemversion":
                if !value.isEmpty { minimumSystemVersion = value }
            case "description":
                if !value.isEmpty { releaseNotes = value }
            default:
                break
            }
            buffer = ""
        }
    }
}

/// Ephemeral bounded URL fetcher with zero disk cache or persistent HTTP storage.
public final class BoundedURLFetcher: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    public enum FetchError: LocalizedError {
        case badStatus
        case sizeLimitExceeded

        public var errorDescription: String? {
            switch self {
            case .badStatus: return "Server returned an unexpected status."
            case .sizeLimitExceeded: return "Downloaded payload exceeded size limit."
            }
        }
    }

    private let maxBytes: Int64
    private var buffer = Data()
    private var failure: Error?
    private var continuation: CheckedContinuation<Data, Error>?

    private init(maxBytes: Int64) {
        self.maxBytes = maxBytes
    }

    public static func fetch(url: URL, userAgent: String = "RedmiBudsBar", maxBytes: Int64) async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 60

        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")

        let fetcher = BoundedURLFetcher(maxBytes: maxBytes)
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: config, delegate: fetcher, delegateQueue: queue)
        defer { session.finishTasksAndInvalidate() }
        return try await withCheckedThrowingContinuation { continuation in
            fetcher.continuation = continuation
            session.dataTask(with: request).resume()
        }
    }

    public func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              http.url?.scheme?.lowercased() == "https" else {
            failure = FetchError.badStatus
            completionHandler(.cancel)
            return
        }
        if response.expectedContentLength > maxBytes {
            failure = FetchError.sizeLimitExceeded
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if Int64(buffer.count) + Int64(data.count) > maxBytes {
            failure = FetchError.sizeLimitExceeded
            buffer.removeAll(keepingCapacity: false)
            dataTask.cancel()
            return
        }
        buffer.append(data)
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let continuation else { return }
        self.continuation = nil
        if let failure {
            continuation.resume(throwing: failure)
        } else if let error {
            continuation.resume(throwing: error)
        } else {
            continuation.resume(returning: buffer)
        }
    }
}
