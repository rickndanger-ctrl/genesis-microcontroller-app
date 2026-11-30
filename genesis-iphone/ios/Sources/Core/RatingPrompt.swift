import Foundation

/// When to ask for an App Store rating: after the third prompt the Mac accepts,
/// then at most once per app version and only after five more accepted sends.
/// Apple decides whether its rating sheet actually appears and limits it to a few
/// times a year. Demo sends never count.
struct RatingPrompt {
    static let firstAsk = 3
    static let sendsBetweenAsks = 5

    private let defaults: UserDefaults
    private let sendsKey = "rating.acceptedSends"
    private let askedAtKey = "rating.askedAtSend"
    private let askedVersionKey = "rating.askedVersion"

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    var acceptedSends: Int { defaults.integer(forKey: sendsKey) }

    /// Counts one accepted send. Returns true when this is the moment to ask,
    /// and records the ask so it is not repeated.
    mutating func recordAcceptedSend(version: String) -> Bool {
        let sends = acceptedSends + 1
        defaults.set(sends, forKey: sendsKey)
        guard sends >= Self.firstAsk else { return false }
        if let asked = defaults.string(forKey: askedVersionKey) {
            guard asked != version, sends - defaults.integer(forKey: askedAtKey) >= Self.sendsBetweenAsks else { return false }
        }
        defaults.set(sends, forKey: askedAtKey)
        defaults.set(version, forKey: askedVersionKey)
        return true
    }
}
