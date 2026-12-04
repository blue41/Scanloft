import Foundation

/// A parsed request line. The web viewer only ever needs GET, a path and a query string.
struct HTTPRequest: Equatable {
    var method: String
    var path: String
    var query: [String: String] = [:]
}

enum HTTPParseResult: Equatable {
    /// The header block has not fully arrived yet; keep reading.
    case incomplete
    case invalid
    case tooLarge
    case request(HTTPRequest)
}

enum HTTPRequestParser {
    static let maxHeaderBytes = 16 * 1024

    static func parse(_ data: Data) -> HTTPParseResult {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)) else {
            return data.count > maxHeaderBytes ? .tooLarge : .incomplete
        }
        let headerLength = end.lowerBound - data.startIndex
        guard headerLength <= maxHeaderBytes else { return .tooLarge }
        guard let head = String(data: data.subdata(in: data.startIndex..<end.lowerBound), encoding: .utf8),
              let line = head.components(separatedBy: "\r\n").first else { return .invalid }

        let parts = line.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count == 3, parts[2].hasPrefix("HTTP/1."), parts[1].hasPrefix("/") else { return .invalid }

        let target = String(parts[1])
        let pieces = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        guard let path = String(pieces[0]).removingPercentEncoding else { return .invalid }

        var query: [String: String] = [:]
        if pieces.count > 1 {
            for pair in pieces[1].split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard let key = String(kv[0]).removingPercentEncoding, !key.isEmpty else { continue }
                query[key] = kv.count > 1 ? (String(kv[1]).removingPercentEncoding ?? "") : ""
            }
        }
        return .request(HTTPRequest(method: String(parts[0]), path: path, query: query))
    }
}

struct HTTPResponse {
    var status: Int
    var contentType: String
    var body: Data
    var headers: [(name: String, value: String)] = []

    static func text(_ status: Int, _ message: String) -> HTTPResponse {
        HTTPResponse(status: status, contentType: "text/plain; charset=utf-8", body: Data(message.utf8))
    }

    static func json(_ status: Int, _ data: Data) -> HTTPResponse {
        HTTPResponse(status: status, contentType: "application/json; charset=utf-8", body: data)
    }

    /// The full response as bytes. Every response closes the connection, which keeps the
    /// server trivially correct at the cost of one connection per file.
    func serialized() -> Data {
        var head = "HTTP/1.1 \(status) \(Self.reason(status))\r\n"
        head += "Content-Type: \(contentType)\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Connection: close\r\n"
        head += "Cache-Control: no-store\r\n"
        head += "X-Content-Type-Options: nosniff\r\n"
        for header in headers { head += "\(header.name): \(header.value)\r\n" }
        head += "\r\n"
        var data = Data(head.utf8)
        data.append(body)
        return data
    }

    private static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 431: return "Request Header Fields Too Large"
        default: return "Internal Server Error"
        }
    }
}
