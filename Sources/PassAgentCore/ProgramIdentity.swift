import Darwin
import Foundation

/// A local file snapshot for a trusted recipient. It detects replacements across approvals.
/// It does not authenticate script dependencies or prevent a malicious same-user process
/// from racing the last path lookup.
public struct ProgramIdentity: Codable, Equatable {
    let resolvedPath: String
    private let device: dev_t
    private let inode: ino_t
    private let size: off_t
    private let modifiedSeconds, modifiedNanos: Int
    private let changedSeconds, changedNanos: Int

    public init(path: String) throws {
        guard path.hasPrefix("/"), !path.utf8.contains(0), let canonical = realpath(path, nil) else {
            throw Failure(.usage, "无法核对接收程序的实际路径。")
        }
        defer { free(canonical) }
        var info = stat()
        guard let resolved = String(validatingUTF8: canonical),
              lstat(canonical, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              access(canonical, X_OK) == 0 else {
            throw Failure(.usage, "接收程序不是可执行的普通文件。")
        }
        guard info.st_uid == 0 || info.st_uid == getuid(), info.st_mode & 0o022 == 0 else {
            throw Failure(.usage, "接收程序的所有者不匹配，或组和其他用户有写权限，未交付凭据。")
        }
        for candidate in [path, resolved] {
            guard !["env", "printenv"].contains((candidate as NSString).lastPathComponent) else {
                throw Failure(.usage, "不能将凭据交给环境变量打印工具。请直接指定需要凭据的程序。")
            }
        }
        resolvedPath = resolved
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        modifiedSeconds = info.st_mtimespec.tv_sec
        modifiedNanos = info.st_mtimespec.tv_nsec
        changedSeconds = info.st_ctimespec.tv_sec
        changedNanos = info.st_ctimespec.tv_nsec
    }

    public func verify(path: String) throws {
        guard let current = try? Self(path: path), current == self,
              current.resolvedPath.utf8.elementsEqual(resolvedPath.utf8) else {
            throw Failure(.scope, "接收程序或其权限已变化，没有启动。请重新核对程序和授权范围。")
        }
    }
}
