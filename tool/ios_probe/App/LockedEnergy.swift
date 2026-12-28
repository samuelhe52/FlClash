struct LockedEnergy {
    struct Measurement {
        let seconds: Double
        let start: Float
        let end: Float
        var percentPerHour: Double { Double(start - end) * 360000 / seconds }
    }

    let began: ContinuousClock.Instant
    private var sample: (time: ContinuousClock.Instant, battery: Float)?
    private var interrupted = false

    init(began: ContinuousClock.Instant) { self.began = began }

    mutating func lock(at time: ContinuousClock.Instant, battery: Float) {
        guard sample == nil, (.zero ... .seconds(30)).contains(time - began), battery >= 0 else {
            interrupted = true
            return
        }
        sample = (time, battery)
    }

    func unlock(at time: ContinuousClock.Instant, battery: Float) -> Measurement? {
        guard !interrupted, let sample, battery >= 0 else { return nil }
        let interval = time - sample.time
        guard (.seconds(1800) ... .seconds(1860)).contains(interval) else { return nil }
        return Measurement(seconds: interval / .seconds(1), start: sample.battery, end: battery)
    }
}
