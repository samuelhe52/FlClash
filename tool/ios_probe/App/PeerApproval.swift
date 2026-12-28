import Foundation

struct PeerApproval {
    enum State: Equatable { case pending, ready, failed(String) }

    let name: String
    let ip: String
    let route: String?

    func check(_ peers: [[String: Any]], expired: Bool) -> State {
        guard let peer = peers.first(where: { item in
            let dns = (item["dnsName"] as? String)?.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return dns?.lowercased() == name.lowercased() && (item["addrs"] as? [String])?.contains(ip) == true
        }) else { return expired ? .failed("peer.notApproved") : .pending }
        if let route, (peer["routes"] as? [String])?.contains(route) != true {
            return expired ? .failed("subnet.notClaimed") : .pending
        }
        return .ready
    }
}
