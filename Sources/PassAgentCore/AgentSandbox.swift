import Darwin

/// Codex and other agents start commands in a macOS sandbox unless the user agrees otherwise. From in there the
/// CLI cannot reach the 1Password app, and a task process would stay confined for as long as its task lives.
public enum AgentSandbox {
    public static let isActive: Bool = {
        // The system exports this function but leaves it out of its headers. Without it, only the advice is lost.
        typealias Check = @convention(c) (pid_t, UnsafePointer<CChar>?, Int32) -> Int32
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "sandbox_check") else { return false }
        return unsafeBitCast(symbol, to: Check.self)(getpid(), nil, 0) != 0
    }()

    /// Keeps the English word, because that is what agents look for when a command fails.
    public static let failure = Failure(
        .unavailable, "这条命令在沙箱（sandbox）里运行，连不上 1Password 和本机浏览器服务。"
            + "请按正常流程申请许可，在沙箱外重新运行同一条命令。")
}
