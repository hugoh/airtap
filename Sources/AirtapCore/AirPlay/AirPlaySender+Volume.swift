extension AirPlaySender {
    /// 0 is the speaker's mute (-144 dB) and 100 is full scale. Anything else, including NaN, stays inside that range.
    static func decibels(percent: Double) -> Double { percent > 0 ? -30 + min(percent, 100) * 0.3 : -144 }
}
