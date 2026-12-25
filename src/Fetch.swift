// macOS bootstrap transport. The catalog digest must come from the trusted installer.
import Foundation
import CryptoKit

struct Catalog: Decodable {
    let blockSize: Int
    let files: [Component]
}
struct Component: Decodable {
    let name: String
    let size: Int
    let parts: [String]
    let sha256: String
}
enum Failure: Error { case arguments, integrity, diskSpace, unsupported, network, interrupted, busy }

func hex(_ digest: SHA256.Digest) -> String { digest.map { String(format: "%02x", $0) }.joined() }
func hash(_ data: Data) -> String {
    hex(SHA256.hash(data: data))
}
func verify(_ file: URL, _ digest: String) throws -> Bool {
    guard FileManager.default.fileExists(atPath: file.path) else { return false }
    let handle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    var state = SHA256()
    while try autoreleasepool(invoking: { () throws -> Bool in
        guard let data = try handle.read(upToCount: 1 << 20), !data.isEmpty else { return false }
        state.update(data: data)
        return true
    }) {}
    return hex(state.finalize()) == digest
}
func fetch(_ url: URL, _ out: URL, _ limit: Int, stop: URL, range: String? = nil) throws {
    let curl = Process()
    curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
    var args = ["-q", "--proto", "=file,https", "-fsSL", "--proto-redir", "=https",
                "--connect-timeout", "15", "--speed-limit", "1024", "--speed-time", "45",
                "--retry", "2", "--max-filesize", String(limit), "-o", out.path]
    if let range { args += ["--range", range] }
    curl.arguments = args + ["--", url.absoluteString]
    try curl.run()
    while curl.isRunning {
        if FileManager.default.fileExists(atPath: stop.path) {
            curl.terminate()
            curl.waitUntilExit()
            throw Failure.interrupted
        }
        Thread.sleep(forTimeInterval: 0.05)
    }
    curl.waitUntilExit()
    if curl.terminationStatus == 63 { throw Failure.unsupported }
    if curl.terminationStatus != 0 { throw Failure.network }
}
func prepare() async throws {
    let fm = FileManager.default
    let args = CommandLine.arguments
    guard args.count == 6, ["plan","fetch","pause","cancel","install","estimate"].contains(args[1]),
          args[3].count == 64 else { throw Failure.arguments }
    let bundled = args[4] == "bundled"
    guard let base = bundled
        ? URL(fileURLWithPath: args[2]).deletingLastPathComponent().appendingPathComponent("artifacts")
        : URL(string: args[4]), ["https", "file"].contains(base.scheme)
        else { throw Failure.arguments }
    let raw = try Data(contentsOf: URL(fileURLWithPath: args[2]))
    guard hash(raw) == args[3] else { throw Failure.integrity }
    let catalog = try JSONDecoder().decode(Catalog.self, from: raw)
    guard Set(catalog.files.map { $0.sha256 }).count == catalog.files.count else { throw Failure.integrity }
    let root = URL(fileURLWithPath: args[5], isDirectory: true)
    let work = root.appendingPathComponent(".partial-" + hash(raw))
    guard catalog.blockSize > 0, catalog.files.allSatisfy({
        $0.name.range(of: "^[a-zA-Z0-9][a-zA-Z0-9._-]+$", options: .regularExpression) != nil &&
        $0.size > 0 && $0.parts.count == 1 + ($0.size - 1) / catalog.blockSize &&
        $0.sha256.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil
    }) else { throw Failure.integrity }
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    let stop = root.appendingPathComponent(".stop-" + hash(raw))
    let lockPath = root.appendingPathComponent(".lock").path
    let stopping = args[1] == "cancel" || args[1] == "pause"
    if stopping { try Data().write(to: stop, options: .atomic) }
    let lock = open(lockPath, O_CREAT | O_EXLOCK | (stopping ? 0 : O_NONBLOCK) | O_RDWR, 0o600)
    guard lock >= 0 else { throw Failure.busy }
    defer { close(lock) }
    if stopping {
        defer { try? fm.removeItem(at: stop) }
        if args[1] == "cancel" && fm.fileExists(atPath: work.path) { try fm.removeItem(at: work) }
        return
    }
    @Sendable func checkStop() throws {
        if FileManager.default.fileExists(atPath: stop.path) { throw Failure.interrupted }
    }
    try checkStop()
    let installing = args[1] == "install" || args[1] == "estimate"
    if installing {
        let volume = try root.resourceValues(forKeys: [.volumeSupportsFileCloningKey])
        guard volume.volumeSupportsFileCloning == true else { throw Failure.unsupported }
    }
    var plans: [(Component, [Int])] = []
    var needed = 0
    for f in catalog.files {
        try checkStop()
        let target = root.appendingPathComponent(f.sha256)
        let missing: [Int]
        if installing && f.name == "model.safetensors" {
            missing = try Qwen(root, f, catalog.blockSize).missing(stop: stop)
        } else {
            if try verify(target, f.sha256) { print("cached", f.name); continue }
            missing = try f.parts.indices.filter { i in
                try checkStop()
                return try !verify(work.appendingPathComponent(f.sha256 + ".\(i)"), f.parts[i])
            }
        }
        let bytes = missing.reduce(0) { $0 + min(catalog.blockSize, f.size - $1 * catalog.blockSize) }
        needed += bytes
        FileHandle.standardOutput.write(Data("\(f.name) \(bytes) bytes\n".utf8))
        plans.append((f, missing))
    }
    // No model assembly copy. Allow 6 GiB for unpacked binaries, sparse Linux,
    // small archive assembly, APFS metadata and space for the first VM.
    let extra = installing ? 6 << 30 : (plans.map { $0.0.size }.max() ?? 0)
    let required = needed + extra
    let network = plans.reduce(0) { count, plan in
        let (f, missing) = plan
        if base.isFileURL && !(bundled && f.name == "model.safetensors") { return count }
        return count + missing.reduce(0) { $0 + min(catalog.blockSize, f.size - $1 * catalog.blockSize) }
    }
    print(String(format: "Из сети %.2f ГиБ · нужно свободно %.2f ГиБ",
                 Double(network) / 1073741824, Double(required) / 1073741824))
    guard args[1] == "fetch" || args[1] == "install" else { return }
    let info = try fm.attributesOfFileSystem(forPath: root.path)
    guard (info[.systemFreeSize] as? NSNumber)?.intValue ?? 0 >= required else { throw Failure.diskSpace }
    guard !plans.isEmpty else { return }
    try fm.createDirectory(at: work, withIntermediateDirectories: true)
    for (f, missing) in plans {
        let source: URL
        if (bundled || !base.isFileURL) && f.name == "model.safetensors" {
            guard f.sha256 == "42035f6c0544fac44b3aebed1407c71d4528b13b0bcc540eac927265b1e7ce37" else {
                throw Failure.integrity
            }
            source = URL(string: "https://huggingface.co/trymirai/Qwen4-35B-A3B-M/resolve/69bf4e305a6821fe5b70f55457fcb4592cc8991e/model.safetensors")!
        } else {
            source = base.appendingPathComponent(f.name)
        }
        let model = installing && f.name == "model.safetensors" ? try Qwen(root, f, catalog.blockSize) : nil
        let packed = try model.map { m in
            if !fm.fileExists(atPath: m.file.path) {
                guard fm.createFile(atPath: m.file.path, contents: nil) else { throw Failure.diskSpace }
            }
            return try FileHandle(forWritingTo: m.file)
        }
        defer { try? packed?.close() }
        let tmp = work.appendingPathComponent("assembled")
        @Sendable func part(_ i: Int) -> URL { work.appendingPathComponent(f.sha256 + ".\(i)") }
        do {
            for start in stride(from: 0, to: missing.count, by: 3) {
                try checkStop()
                FileHandle.standardOutput.write(Data("\(f.name) \(start) / \(missing.count)\n".utf8))
                let batch = missing[start..<min(start + 3, missing.count)]
                let tasks = batch.map { i in
                    Task.detached {
                        let lo = i * catalog.blockSize, hi = min(f.size, lo + catalog.blockSize) - 1
                        let fragment = part(i)
                        try fetch(source, fragment, hi - lo + 1, stop: stop, range: "\(lo)-\(hi)")
                        if model == nil { guard try verify(fragment, f.parts[i]) else { throw Failure.integrity } }
                    }
                }
                var failure: Error?
                for task in tasks {
                    do { try await task.value } catch { failure = error }
                }
                if let failure { throw failure }
                if let model, let packed {
                    for i in batch {
                        try autoreleasepool {
                            try model.store(packed, Data(contentsOf: part(i)), i)
                        }
                        try fm.removeItem(at: part(i))
                    }
                    try model.checkpoint(batch.last!)
                }
            }
            if model == nil {
                fm.createFile(atPath: tmp.path, contents: nil)
                let out = try FileHandle(forWritingTo: tmp)
                defer { try? out.close() }
                for i in f.parts.indices {
                    try checkStop()
                    try autoreleasepool { try out.write(contentsOf: Data(contentsOf: part(i))) }
                }
            }
        } catch Failure.unsupported {
            if let model, let packed {
                print("Сервер не поддерживает диапазоны. Чтение с начала без второй копии на диске.")
                try model.stream(source, to: packed, stop: stop)
            }
            else { try fetch(source, tmp, f.size, stop: stop) }
        }
        if let model, let packed {
            try packed.truncate(atOffset: UInt64(Qwen.packedLength))
            try packed.synchronize()
            if !missing.isEmpty {
                guard try model.missing(stop: stop, final: true).isEmpty else { throw Failure.integrity }
            }
            continue
        }
        guard try verify(tmp, f.sha256) else { throw Failure.integrity }
        try checkStop()
        guard rename(tmp.path, root.appendingPathComponent(f.sha256).path) == 0 else {
            throw Failure.diskSpace
        }
        for i in f.parts.indices where fm.fileExists(atPath: part(i).path) { try fm.removeItem(at: part(i)) }
    }
    try fm.removeItem(at: work)
}
@main struct Fetch {
    static func main() async {
        do {
            let args = CommandLine.arguments
            if args.count == 4 && args[1] == "exchange" {
                guard renamex_np(args[2], args[3], UInt32(RENAME_SWAP)) == 0 else { throw Failure.unsupported }
                return
            }
            if args.count == 4 && args[1] == "clone" {
                guard clonefile(args[2], args[3], 0) == 0 else { throw Failure.unsupported }
                return
            }
            try await prepare()
        } catch Failure.diskSpace {
            print("Helm: недостаточно свободного места.")
            exit(1)
        } catch Failure.unsupported {
            print("Helm: требуется файловая система с клонированием файлов (APFS).")
            exit(1)
        } catch { print("Helm:", error); exit(1) }
    }
}
