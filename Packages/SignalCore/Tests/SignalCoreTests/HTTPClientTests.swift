import Foundation
import Testing
@testable import SignalCore

@Suite struct HTTPClientTests {
    /// The app's ATS exceptions would allow http:// to Signal hosts; the client never sends it.
    @Test func refusesPlainHTTP() async {
        let client = HTTPClient(rootCertificatesDER: [SignalEnvironment.signalRootCertificateDER])
        await #expect(throws: HTTPError.insecureURL) { try await client.send("GET", URL(string: "http://storage.signal.org/v1/storage/manifest")!) }
        await #expect(throws: HTTPError.insecureURL) {
            try await client.sendWithHeaders("GET", URL(string: "http://cdn.signal.org/attachments/x")!)
        }
    }

    /// Upstream promiseAjax: storage-service answers below 500 must carry x-signal-timestamp
    /// (a bare 403 from the infrastructure in front must not reach group or storage logic).
    @Test func storageAnswersNeedTheSignalTimestamp() throws {
        var client = HTTPClient(rootCertificatesDER: [])
        client.storageURL = URL(string: "https://storage.signal.org")!
        func response(_ url: String, _ status: Int, _ headers: [String: String] = [:]) -> (URL, HTTPURLResponse) {
            let u = URL(string: url)!
            return (u, HTTPURLResponse(url: u, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!)
        }
        let groups = "https://storage.signal.org/v2/groups/"
        for status in [200, 403, 404, 499] {
            let (u, r) = response(groups, status)
            #expect(throws: HTTPError.missingStorageTimestamp(status)) { try client.checkStorageServiceHeaders(u, r) }
            let (u2, r2) = response(groups, status, ["X-Signal-Timestamp": "1765000000000"])
            try client.checkStorageServiceHeaders(u2, r2)
        }
        // 5xx, other hosts and a client without a storage URL are not checked.
        let (u5, r5) = response(groups, 502)
        try client.checkStorageServiceHeaders(u5, r5)
        let (uc, rc) = response("https://cdn.signal.org/attachments/x", 403)
        try client.checkStorageServiceHeaders(uc, rc)
        let (ul, rl) = response("https://storage.signal.org.evil.example/v1/storage", 200)
        try client.checkStorageServiceHeaders(ul, rl)
        let (u, r) = response(groups, 403)
        try HTTPClient(rootCertificatesDER: []).checkStorageServiceHeaders(u, r)
        // The mock server's storage lives under a path on the CDN's origin.
        let mock = URL(string: "https://localhost:9000/storageService")!
        #expect(HTTPClient.isUnder(URL(string: "https://localhost:9000/storageService/v1/storage/manifest")!, mock))
        #expect(HTTPClient.isUnder(mock, mock))
        #expect(!HTTPClient.isUnder(URL(string: "https://localhost:9000/storageServiceX/v1")!, mock))
        #expect(!HTTPClient.isUnder(URL(string: "https://localhost:9000/attachments/x")!, mock))
        #expect(!HTTPClient.isUnder(URL(string: "https://localhost:9001/storageService/v1")!, mock))
    }
}
