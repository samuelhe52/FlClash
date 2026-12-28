@main enum TestApproval {
    static func main() {
        let route = "192.0.2.7/32"
        let approval = PeerApproval(name: "peer.lab.ts.net", ip: "100.64.0.1", route: route)
        var peer: [String: Any] = ["dnsName": "Peer.lab.ts.net.", "addrs": ["100.64.0.1"]]
        let other: [String: Any] = ["dnsName": "peer.lab.ts.net", "addrs": ["100.64.0.2"], "routes": [route]]
        precondition(approval.check([other], expired: true) == .failed("peer.notApproved"))
        precondition(approval.check([peer, other], expired: false) == .pending)
        precondition(approval.check([peer, other], expired: true) == .failed("subnet.notClaimed"))
        peer["routes"] = [route]
        precondition(approval.check([peer], expired: false) == .ready)
        checkLockedEnergy()
    }

    static func checkLockedEnergy() {
        let start = ContinuousClock.now
        func measure(lock: Int?, unlock: Int) -> LockedEnergy.Measurement? {
            var window = LockedEnergy(began: start)
            if let lock { window.lock(at: start + .seconds(lock), battery: 0.75) }
            return window.unlock(at: start + .seconds(unlock), battery: 0.5)
        }
        precondition(measure(lock: nil, unlock: 1800) == nil)
        precondition(measure(lock: -1, unlock: 1800) == nil)
        precondition(measure(lock: 31, unlock: 1831) == nil)
        precondition(measure(lock: 25, unlock: 1800) == nil)
        precondition(measure(lock: 1, unlock: 1862) == nil)
        let exact = measure(lock: 30, unlock: 1830)
        precondition(exact?.seconds == 1800 && exact?.percentPerHour == 50)
        precondition(measure(lock: 0, unlock: 1860)?.seconds == 1860)
        var interrupted = LockedEnergy(began: start)
        interrupted.lock(at: start + .seconds(1), battery: 0.75)
        interrupted.lock(at: start + .seconds(20), battery: 0.7)
        precondition(interrupted.unlock(at: start + .seconds(1820), battery: 0.5) == nil)
    }
}
