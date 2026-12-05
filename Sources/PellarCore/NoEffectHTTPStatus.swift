/// HTTP statuses proving App Store Connect applied none of a write. The two
/// rules differ only in 429; each lane names the one it follows.
public enum NoEffectHTTPStatus {
    /// A classified 4xx refusal, answered by a repair or a new plan. Excludes 408,
    /// where the server may not have read the whole request, and 429, which only asks for a wait.
    public static func refused(_ status: Int) -> Bool {
        (400...499).contains(status) && status != 408 && status != 429
    }

    /// A refusal or a 429, which ASC refuses before processing. Effect lanes close
    /// the attempt on either and record the 429's retry deadline; the API mutation
    /// ledger follows `refused` and keeps a 429 unknown.
    public static func refusedOrRateLimited(_ status: Int) -> Bool {
        refused(status) || status == 429
    }
}
