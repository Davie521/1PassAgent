import Foundation

/// Why a task may not touch 1Password any more.
public enum StopCause: String, Codable {
    case denied, cancelled, timedOut, disconnected, failed

    /// After these only the user can decide to try again. A mistyped item name can simply be corrected.
    public var needsUser: Bool { self != .failed }

    public var label: String {
        switch self {
        case .denied: return "用户没有批准"
        case .cancelled: return "用户取消"
        case .timedOut: return "等待超时"
        case .disconnected: return "调用方断开"
        case .failed: return "1Password 操作失败"
        }
    }
}

/// Every message is fixed text plus names the caller already knows. Never a field value.
public struct Failure: Error, Codable, Equatable {
    public enum Kind: String, Codable {
        /// Bad arguments or configuration. 1Password was not contacted.
        case usage
        /// The page, tab, account or input does not match. Nothing was delivered.
        case page
        /// Something this Mac needs is missing or not running.
        case unavailable
        /// The target is ambiguous or already exists.
        case conflict
        /// A write was sent but its result is not known.
        case uncertain
        /// Outside what the user allowed for this task.
        case scope
        /// The task has stopped. Do not retry.
        case stopped
    }

    public var kind: Kind
    public var message: String
    /// Set when the whole task has to stop, not just this command.
    public var cause: StopCause?

    public init(_ kind: Kind, _ message: String, cause: StopCause? = nil) {
        self.kind = kind
        self.message = message
        self.cause = cause
    }

    public var exitCode: Int32 {
        switch kind {
        case .usage: return 64
        case .page: return 65
        case .unavailable: return 69
        case .conflict: return 73
        case .uncertain: return 74
        case .scope: return 76
        case .stopped: return 77
        }
    }
}
