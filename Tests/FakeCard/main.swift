// A stand-in for the purpose card. It records what it was asked to show and never opens a window.
import Darwin
import Foundation

let base = URL(fileURLWithPath: ProcessInfo.processInfo.environment["HOME"]!).appendingPathComponent("fake")
let mode = (try? String(contentsOf: base.appendingPathComponent("card"), encoding: .utf8)) ?? "ready"
if CommandLine.arguments.last == "--check" { exit(mode == "broken" ? 1 : 0) }
let content = FileHandle.standardInput.readDataToEndOfFile()
let log = open(base.appendingPathComponent("cards.jsonl").path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
_ = (content + Data([10])).withUnsafeBytes { write(log, $0.baseAddress, $0.count) }
guard mode != "broken" else { exit(1) }

func report(_ line: String) {
    print(line)
    fflush(stdout)
}
report("ready")
if mode == "prompt" || mode == "unclear" { report(mode) }
let parent = Int32(CommandLine.arguments[1])!
while getppid() == parent { usleep(50_000) }
