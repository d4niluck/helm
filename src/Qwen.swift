import Foundation
import CryptoKit

// Fixed to the byte-verified Mirai revision below. Offsets come from the three
// safetensors headers. Decoder tensors go directly to their text-file offsets.
// The input header fits in the unused gap before the vision tensors, so even
// the original first block can be reconstructed and rechecked after a crash.
struct Qwen {
    static let digest = "42035f6c0544fac44b3aebed1407c71d4528b13b0bcc540eac927265b1e7ce37"
    static let ranges: [(Range<Int>, Int)] = [
        (0..<841240, 30937916870),
        (841240..<146433048, 720896),
        (146433048..<148949528, 30938918342),
        (148949528..<1290431000, 146312704),
        (1290431000..<1310254104, 30941434822),
        (1310254104..<30960376798, 1287794176),
        (30960376798..<31406873566, 30961257926)
    ]
    static let packedLength = ranges.map { $0.1 + $0.0.count }.max()!
    let file: URL
    let progress: URL
    let block: Int
    let component: Component

    init(_ root: URL, _ f: Component, _ size: Int) throws {
        guard f.sha256 == Self.digest, f.size == Self.ranges.last?.0.upperBound,
              size == 16 << 20 else { throw Failure.integrity }
        file = root.appendingPathComponent(f.sha256 + ".packed")
        progress = file.appendingPathExtension("progress")
        component = f
        block = size
    }

    private func pieces(_ index: Int, _ body: (UInt64, Int) throws -> Void) throws {
        let span = (index * block)..<min(component.size, (index + 1) * block)
        for (src, dest) in Self.ranges where src.overlaps(span) {
            let slice = src.clamped(to: span)
            try body(UInt64(dest + slice.lowerBound - src.lowerBound), slice.count)
        }
    }

    // Progress is only a hint. Never trust a block without checking its hash.
    func missing(stop: URL, final: Bool = false) throws -> [Int] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: file.path) else { return Array(component.parts.indices) }
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        let limit = final ? component.parts.count : Int((try? String(contentsOf: progress, encoding: .utf8)) ?? "") ?? 0
        var missing = [Int]()
        var total = SHA256()
        for i in component.parts.indices {
            if fm.fileExists(atPath: stop.path) { throw Failure.interrupted }
            if i >= limit { missing.append(i); continue }
            try autoreleasepool {
                var hash = SHA256()
                try pieces(i) { offset, count in
                    try input.seek(toOffset: offset)
                    let bytes = try input.read(upToCount: count) ?? Data()
                    hash.update(data: bytes)
                    if final || limit >= component.parts.count { total.update(data: bytes) }
                }
                if hex(hash.finalize()) != component.parts[i] { missing.append(i) }
            }
        }
        if missing.isEmpty && hex(total.finalize()) != component.sha256 { throw Failure.integrity }
        return missing
    }

    func store(_ output: FileHandle, _ bytes: Data, _ i: Int) throws {
        guard hash(bytes) == component.parts[i] else { throw Failure.integrity }
        var pos = 0
        try pieces(i) { offset, count in
            try output.seek(toOffset: offset)
            try output.write(contentsOf: bytes[pos..<(pos + count)])
            pos += count
        }
    }

    func stream(_ source: URL, to output: FileHandle, stop: URL) throws {
        let pipe = Pipe(), curl = Process()
        curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        curl.arguments = ["-q", "--proto", "=file,https", "-fsSL", "--proto-redir", "=https",
                          "--connect-timeout", "15", "--speed-limit", "1024", "--speed-time", "45",
                          "--", source.absoluteString]
        curl.standardOutput = pipe
        try curl.run()
        defer {
            try? pipe.fileHandleForReading.close()
            if curl.isRunning { curl.terminate() }
            curl.waitUntilExit()
        }
        for i in component.parts.indices {
            try autoreleasepool {
                var bytes = Data()
                let n = min(block, component.size - i * block)
                while bytes.count < n {
                    if FileManager.default.fileExists(atPath: stop.path) { throw Failure.interrupted }
                    guard let part = try pipe.fileHandleForReading.read(upToCount: n - bytes.count),
                          !part.isEmpty else { throw Failure.network }
                    bytes.append(part)
                }
                try store(output, bytes, i)
            }
            try checkpoint(i)
        }
    }

    func checkpoint(_ index: Int) throws {
        let current = Int((try? String(contentsOf: progress, encoding: .utf8)) ?? "") ?? 0
        if current <= index { try String(index + 1).write(to: progress, atomically: true, encoding: .utf8) }
    }
}
