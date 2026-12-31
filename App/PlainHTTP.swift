import Foundation

/// Build 86: "http://" has no encryption. At home that is how it always was: iOS lets the app do it there and nowhere else. For Away the
/// app had to name all public addresses in Info.plist, because iOS otherwise takes no certificate of a PC there. That setting counts for
/// the whole app, and it also opens "http://" to them. So the app says no itself now, before anything is sent: no password, no token, no
/// name of a file.
enum PlainHTTP {
    static let refused = "“http://” isn’t encrypted, so NewExplorer uses it only in your home network. Nothing was sent. Use “https://”, or the address that the server has at home, such as http://192.168.1.50."
    static let refusedRedirect = "The server sends NewExplorer on to an address in the internet without encryption, so nothing was sent there. Use the server’s “https://” address."

    /// Encrypted, or it stays at home or on this iPhone.
    static func mayGo(to url: URL?) -> Bool {
        guard let url, url.scheme?.lowercased() == "http" else { return true }
        return isAtHome(url.host)
    }

    /// The same addresses that iOS itself counts as local: a name without a dot, a name that ends with ".local", and the addresses that no
    /// router passes on into the internet. All others are taken as public, also any odd way to write one.
    static func isAtHome(_ host: String?) -> Bool {
        guard var host = host?.lowercased(), !host.isEmpty else { return false }
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        if host.contains(":") { return isHomeIPv6(host) }
        if let ip = ipv4(host) { return isHomeIPv4(ip) }
        if host.hasSuffix(".") { host.removeLast() }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        // "3232235777" and "0x8080808" have no dot, and they are addresses all the same.
        guard parts.allSatisfy({ !$0.isEmpty }), let last = parts.last, let first = last.unicodeScalars.first, !("0"..."9").contains(first) else { return false }
        return parts.count == 1 || last == "local"
    }

    /// Four numbers from 0 to 255 without a zero in front, and nothing else.
    static func ipv4(_ text: String) -> [UInt8]? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        let numbers = parts.compactMap { part in UInt8(part).flatMap { String($0) == part ? $0 : nil } }
        return numbers.count == 4 ? numbers : nil
    }

    /// 100.64.0.0/10 belongs to a provider's own network or to a VPN. It isn't in the internet, and iOS decides about it as before.
    static func isHomeIPv4(_ ip: [UInt8]) -> Bool {
        switch (ip[0], ip[1]) {
        case (10, _), (127, _), (192, 168), (169, 254), (172, 16...31), (100, 64...127): return true
        default: return false
        }
    }

    private static func isHomeIPv6(_ text: String) -> Bool {
        // "fe80::1%en0": what comes behind the percent sign says only which network of this iPhone is meant.
        let address = String(text.prefix { $0 != "%" })
        var raw = in6_addr()
        guard inet_pton(AF_INET6, address, &raw) == 1 else { return false }
        let bytes = withUnsafeBytes(of: &raw) { [UInt8]($0) }
        if bytes == [UInt8](repeating: 0, count: 15) + [1] { return true }
        // An IPv4 address inside an IPv6 one.
        if bytes.prefix(10).allSatisfy({ $0 == 0 }), bytes[10] == 0xFF, bytes[11] == 0xFF { return isHomeIPv4(Array(bytes[12...])) }
        return bytes[0] & 0xFE == 0xFC || (bytes[0] == 0xFE && bytes[1] & 0xC0 == 0x80)
    }
}
