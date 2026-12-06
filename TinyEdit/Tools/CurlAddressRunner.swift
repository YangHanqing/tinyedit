import Foundation

/// Uses the system libcurl only when the request overrides its connection destination.
enum CurlAddressRunner {
    private final class Transfer {
        var body = Data()
        var headers: [CurlCommand.Header] = []
        var headerBytes = 0
        var tooLarge = false
    }

    private final class Strings {
        private(set) var list: UnsafeMutablePointer<curl_slist>?

        init(_ values: [String]) throws {
            do {
                for value in values {
                    guard let next = curl_slist_append(list, value) else { throw CurlFailure.other }
                    list = next
                }
            } catch {
                curl_slist_free_all(list)
                list = nil
                throw error
            }
        }

        deinit { curl_slist_free_all(list) }
    }

    static func send(_ original: CurlCommand) throws -> CurlResponse {
        let clock = ContinuousClock()
        let start = clock.now
        let timeout = min(original.maxTime ?? CurlRunner.resourceTimeout, Double(Int32.max) / 1_000)
        let resolve = try Strings(original.resolve)
        let connectTo = try Strings(original.connectTo)
        var command = original
        for redirects in 0...20 {
            try Task.checkCancellation()
            let remaining = start.advanced(by: .seconds(timeout)) - clock.now
            let milliseconds = remaining / .milliseconds(1)
            guard milliseconds > 0 else { throw CurlFailure.network(.timedOut) }
            let (response, redirect) = try perform(command, resolve: resolve, connectTo: connectTo,
                                                    timeoutMS: max(1, Int(milliseconds.rounded(.up))))
            guard command.followRedirects, let redirect,
                  RedirectPolicy.sameOrigin(redirect, original.url) else {
                var final = response
                final.elapsed = clock.now - start
                return final
            }
            guard redirects < 20 else { throw CurlFailure.network(.httpTooManyRedirects) }
            command.url = redirect
            if (response.status == 303 && command.method != "HEAD") ||
                ([301, 302].contains(response.status) && command.method == "POST") {
                command.method = "GET"
                command.body = nil
                command.headers.removeAll { $0.name.caseInsensitiveCompare("Content-Type") == .orderedSame }
            }
        }
        throw CurlFailure.network(.httpTooManyRedirects)
    }

    private static func perform(_ command: CurlCommand, resolve: Strings, connectTo: Strings, timeoutMS: Int)
        throws -> (CurlResponse, URL?) {
        let request = CurlRunner.request(for: command)
        // libcurl takes raw headers and a raw method. Enforce HTTP token and field-value boundaries before use.
        let names = CharacterSet(charactersIn: "!#$%&'*+-.^_`|~0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")
        func isToken(_ value: String) -> Bool { !value.isEmpty && value.unicodeScalars.allSatisfy(names.contains) }
        guard isToken(command.method), command.headers.allSatisfy({ header in
            isToken(header.name) && header.value.utf8.allSatisfy { $0 == 9 || ($0 >= 32 && $0 != 127) }
        }), let scheme = command.url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw CurlFailure.network(.badURL)
        }
        // Reuse the native sender's header combination and exclusions.
        let headers = try Strings((request.allHTTPHeaderFields ?? [:]).map { name, value in
            value.isEmpty ? "\(name);" : "\(name): \(value)"
        })
        var url = URLComponents(url: command.url, resolvingAgainstBaseURL: false)
        url?.scheme = scheme
        url?.user = nil
        url?.password = nil
        guard let url = url?.url else { throw CurlFailure.network(.badURL) }

        let transfer = Transfer()
        let context = Unmanaged.passUnretained(transfer).toOpaque()
        var details: UnsafeMutablePointer<curl_slist>?
        defer { curl_slist_free_all(details) }

        let body = command.body
        // libcurl distinguishes a zero-byte body from no body by whether its pointer is nil.
        let storage = body.flatMap { $0.isEmpty ? Data([0]) : $0 }
        let result = (storage ?? Data()).withUnsafeBytes { bytes in
            TinyEditCurlPerform(url.absoluteString, command.method, body == nil ? nil : bytes.baseAddress, body?.count ?? 0,
                                headers.list, resolve.list, connectTo.list, timeoutMS, context,
                                { pointer, size, count, context in
                                    guard let pointer, let context else { return 0 }
                                    let result = Unmanaged<Transfer>.fromOpaque(context).takeUnretainedValue()
                                    let length = size * count
                                    guard length <= CurlRunner.maxResponseBytes - result.body.count else {
                                        result.tooLarge = true
                                        return 0
                                    }
                                    result.body.append(UnsafeRawPointer(pointer).assumingMemoryBound(to: UInt8.self), count: length)
                                    return length
                                },
                                { pointer, size, count, context in
                                    guard let pointer, let context else { return 0 }
                                    let result = Unmanaged<Transfer>.fromOpaque(context).takeUnretainedValue()
                                    let length = size * count
                                    result.headerBytes += length
                                    guard result.headerBytes <= CurlRunner.maxResponseBytes else {
                                        result.tooLarge = true
                                        return 0
                                    }
                                    let bytes = UnsafeRawBufferPointer(start: pointer, count: length)
                                    let line = String(decoding: bytes, as: UTF8.self)
                                    if line.hasPrefix("HTTP/") {
                                        result.headers.removeAll(keepingCapacity: true)
                                    } else if let colon = line.firstIndex(of: ":") {
                                        let name = String(line[..<colon])
                                        let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
                                        result.headers.append(CurlCommand.Header(name: name, value: value))
                                    }
                                    return length
                                },
                                { _, _, _, _, _ in Task.isCancelled ? 1 : 0 }, &details)
        }
        try Task.checkCancellation()
        guard result == CURLE_OK else { throw failure(result, tooLarge: transfer.tooLarge, scheme: scheme) }
        guard let statusText = details?.pointee.data, let status = Int(String(cString: statusText)), status != 0 else {
            throw CurlFailure.other
        }
        let redirect = details?.pointee.next?.pointee.data.flatMap { URL(string: String(cString: $0)) }
        let fields = Dictionary(transfer.headers.map { ($0.name, $0.value) }, uniquingKeysWith: { first, _ in first })
        let metadata = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: fields)
        let response = CurlResponse(status: status, headers: transfer.headers.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }, body: transfer.body, mimeType: metadata?.mimeType, textEncodingName: metadata?.textEncodingName, elapsed: .zero)
        return (response, redirect)
    }

    private static func failure(_ result: CURLcode, tooLarge: Bool, scheme: String) -> CurlFailure {
        if tooLarge { return .tooLarge }
        switch result {
        case CURLE_OPERATION_TIMEDOUT: return .network(.timedOut)
        case CURLE_COULDNT_RESOLVE_HOST: return .network(.cannotFindHost)
        case CURLE_COULDNT_CONNECT: return .network(.cannotConnectToHost)
        case CURLE_SSL_CONNECT_ERROR, CURLE_PEER_FAILED_VERIFICATION: return .network(.secureConnectionFailed)
        case CURLE_URL_MALFORMAT, CURLE_SETOPT_OPTION_SYNTAX: return .network(.badURL)
        case CURLE_ABORTED_BY_CALLBACK where scheme == "http": return .network(.appTransportSecurityRequiresSecureConnection)
        default: return .other
        }
    }
}
