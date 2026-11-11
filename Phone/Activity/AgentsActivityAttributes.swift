import ActivityKit

/// The Live Activity's type. Its name is part of the push that starts one from the Mac
/// ("attributes-type"), so renaming it means changing Switchboard Bridge too.
struct AgentsActivityAttributes: ActivityAttributes {
    typealias ContentState = ActivityState
    /// The Mac's name.
    var mac: String
}
