import Darwin
import Foundation

/// Fast parser for ISO-8601 UTC timestamps like "2026-10-09T06:59:47.669Z".
/// Uses integer civil-from-days arithmetic directly on UTF-8 bytes (no Array copy, no libc timegm lock).
@inline(__always)
func parseISO(_ ptr: UnsafePointer<UInt8>, count: Int) -> Double? {
    guard count >= 20, ptr[4] == 45, ptr[7] == 45, ptr[10] == 84, ptr[13] == 58, ptr[16] == 58 else { return nil }
    @inline(__always) func d2(_ i: Int) -> Int? {
        let a = ptr[i] &- 48
        let b = ptr[i + 1] &- 48
        guard a <= 9, b <= 9 else { return nil }
        return Int(a) * 10 + Int(b)
    }
    guard let yHi = d2(0), let yLo = d2(2),
          let month = d2(5), month >= 1, month <= 12,
          let day = d2(8), day >= 1, day <= 31,
          let hour = d2(11), hour <= 23,
          let min = d2(14), min <= 59,
          let sec = d2(17), sec <= 60 else { return nil }
    let year = yHi * 100 + yLo

    // Howard Hinnant's civil-to-days algorithm (exact Gregorian calendar, matches timegm).
    let y = year - (month <= 2 ? 1 : 0)
    let era = (y >= 0 ? y : y - 399) / 400
    let yoe = y - era * 400
    let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
    let days = era * 146097 + doe - 719468
    let whole = Double(days * 86400 + hour * 3600 + min * 60 + sec)

    var frac = 0.0
    if ptr[19] == 46 {
        var i = 20
        var scale = 0.1
        while i < count {
            let c = ptr[i]
            guard c >= 48, c <= 57 else { break }
            frac += Double(c - 48) * scale
            scale /= 10   // same accumulation as the original parser, so results are bit-identical
            i += 1
        }
    }
    return whole + frac
}

/// Fast parser for "2026-10-09T06:59:47.669Z".
func parseISO(_ s: String) -> Double? {
    if let v = s.utf8.withContiguousStorageIfAvailable({ buf -> Double? in
        guard let base = buf.baseAddress else { return nil }
        return parseISO(base, count: buf.count)
    }) {
        return v
    }
    let u = Array(s.utf8)
    return u.withUnsafeBufferPointer { buf in
        guard let base = buf.baseAddress else { return nil }
        return parseISO(base, count: buf.count)
    }
}

/// Reusable per-worker byte buffer for `forEachLine`, avoiding per-file `mmap`/`munmap` and page-fault churn.
final class LineBuffer {
    static let defaultCapacity = 2 << 20     // 2 MB per worker (10 workers = 20 MB total, 8x fewer read() syscalls)
    static let shrinkThreshold = 8 << 20     // shrink back after an outlier >8 MB single line
    static let maxCapacity = 512 << 20       // safety cap for corrupt newline-less files

    var ptr: UnsafeMutablePointer<UInt8>
    var cap: Int

    init(capacity: Int = LineBuffer.defaultCapacity) {
        self.cap = capacity
        self.ptr = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
    }

    deinit {
        ptr.deallocate()
    }

    func grow(preserving count: Int) -> Bool {
        guard cap <= LineBuffer.maxCapacity / 2 else { return false }
        let newCap = cap * 2
        let newPtr = UnsafeMutablePointer<UInt8>.allocate(capacity: newCap)
        if count > 0 {
            newPtr.update(from: ptr, count: count)
        }
        ptr.deallocate()
        ptr = newPtr
        cap = newCap
        return true
    }

    func shrinkIfOversized() {
        guard cap > LineBuffer.shrinkThreshold else { return }
        ptr.deallocate()
        cap = LineBuffer.defaultCapacity
        ptr = UnsafeMutablePointer<UInt8>.allocate(capacity: cap)
    }
}

/// Calls `body` for each complete line starting at `offset`; returns the offset after the last newline.
/// Uses POSIX read into a caller-supplied reusable `LineBuffer` and drains autorelease pools per chunk.
func forEachLine(path: String, from offset: UInt64, buffer: LineBuffer, _ body: (UnsafeRawBufferPointer) -> Void) -> UInt64 {
    let fd = Darwin.open(path, O_RDONLY)
    guard fd >= 0 else { return offset }
    defer {
        Darwin.close(fd)
        buffer.shrinkIfOversized()
    }
    _ = Darwin.fcntl(fd, F_RDAHEAD, 1)
    if offset > 0 {
        guard Darwin.lseek(fd, off_t(offset), SEEK_SET) == off_t(offset) else { return offset }
    }

    var pos = offset
    var carry = 0

    while true {
        if carry == buffer.cap {
            guard buffer.grow(preserving: carry) else { break }
        }
        let n = Darwin.read(fd, buffer.ptr + carry, buffer.cap - carry)
        if n < 0 {
            if errno == EINTR { continue }
            break
        }
        if n == 0 { break }
        let total = carry + n
        var start = 0
        let buf = buffer.ptr
        autoreleasepool {
            while start < total, let nl = memchr(buf + start, 0x0A, total - start) {
                let end = UnsafeRawPointer(nl) - UnsafeRawPointer(buf)
                if end > start {
                    body(UnsafeRawBufferPointer(start: buf + start, count: end - start))
                }
                start = end + 1
            }
        }
        pos += UInt64(start)
        carry = total - start
        if carry > 0 && start > 0 {
            memmove(buf, buf + start, carry)
        }
    }
    return pos
}

/// Convenience overload allocating a single `LineBuffer` for one-off calls and tests.
func forEachLine(path: String, from offset: UInt64, _ body: (UnsafeRawBufferPointer) -> Void) -> UInt64 {
    let buffer = LineBuffer()
    return forEachLine(path: path, from: offset, buffer: buffer, body)
}

// MARK: Raw byte helpers (zero-allocation prefix filtering)

@inline(__always)
func bytesContains(_ haystack: UnsafeRawBufferPointer, _ needle: StaticString) -> Bool {
    guard let hBase = haystack.baseAddress, haystack.count >= needle.utf8CodeUnitCount else { return false }
    return memmem(hBase, haystack.count, needle.utf8Start, needle.utf8CodeUnitCount) != nil
}

@inline(__always)
func bytesEqual(_ slice: UnsafeRawBufferPointer, _ lit: StaticString) -> Bool {
    guard slice.count == lit.utf8CodeUnitCount else { return false }
    guard slice.count > 0, let base = slice.baseAddress else { return true }
    return memcmp(base, lit.utf8Start, slice.count) == 0
}

/// Finds `marker` in `haystack` and returns the bytes up to the next `"`.
@inline(__always)
func bytesValue(after marker: StaticString, in haystack: UnsafeRawBufferPointer) -> UnsafeRawBufferPointer? {
    guard let hBase = haystack.baseAddress, haystack.count >= marker.utf8CodeUnitCount else { return nil }
    guard let hit = memmem(hBase, haystack.count, marker.utf8Start, marker.utf8CodeUnitCount) else { return nil }
    let valStart = UnsafeRawPointer(hit.advanced(by: marker.utf8CodeUnitCount))
    let remaining = (hBase + haystack.count) - valStart
    guard remaining > 0, let quote = memchr(valStart, 0x22, remaining) else { return nil }
    return UnsafeRawBufferPointer(start: valStart, count: UnsafeRawPointer(quote) - valStart)
}

@inline(__always)
func stringFromBytes(_ slice: UnsafeRawBufferPointer) -> String {
    guard let base = slice.baseAddress, slice.count > 0 else { return "" }
    return String(decoding: UnsafeBufferPointer(start: base.assumingMemoryBound(to: UInt8.self), count: slice.count), as: UTF8.self)
}

// MARK: Zero-allocation RFC-8259 top-level JSON object scanner

/// Advances `idx` past a JSON string starting at `base[idx] == '"'`.
/// Uses NEON-accelerated `memchr` to jump directly between quotes.
@inline(__always)
private func skipJSONString(_ base: UnsafePointer<UInt8>, _ end: Int, _ idx: inout Int) -> Bool {
    idx += 1 // skip opening '"'
    while idx < end {
        guard let q = memchr(base + idx, 0x22, end - idx) else { return false }
        let pos = UnsafePointer<UInt8>(q.assumingMemoryBound(to: UInt8.self)) - base
        var bs = 0
        var k = pos - 1
        while k >= idx && base[k] == 0x5C {
            bs += 1
            k -= 1
        }
        idx = pos + 1
        if (bs & 1) == 0 { return true }
    }
    return false
}

@inline(__always)
private func skipJSONWS(_ base: UnsafePointer<UInt8>, _ end: Int, _ idx: inout Int) {
    while idx < end {
        let c = base[idx]
        if c == 0x20 || c == 0x09 || c == 0x0D || c == 0x0A {
            idx += 1
        } else {
            break
        }
    }
}

/// Advances `idx` past any JSON value starting at `base[idx]`.
private func skipJSONValue(_ base: UnsafePointer<UInt8>, _ end: Int, _ idx: inout Int) -> Bool {
    skipJSONWS(base, end, &idx)
    guard idx < end else { return false }
    let c = base[idx]
    if c == 0x22 { // '"'
        return skipJSONString(base, end, &idx)
    }
    if c == 0x7B || c == 0x5B { // '{' or '['
        var depth = 1
        idx += 1
        while idx < end {
            let b = base[idx]
            if b == 0x22 {
                guard skipJSONString(base, end, &idx) else { return false }
            } else if b == 0x7B || b == 0x5B {
                depth += 1
                idx += 1
            } else if b == 0x7D || b == 0x5D {
                depth -= 1
                idx += 1
                if depth == 0 { return true }
            } else {
                idx += 1
            }
        }
        return false
    }
    // Primitive: number, true, false, null
    while idx < end {
        let b = base[idx]
        if b == 0x2C || b == 0x7D || b == 0x5D || b == 0x20 || b == 0x09 || b == 0x0D || b == 0x0A {
            break
        }
        idx += 1
    }
    return true
}

/// Iterates top-level `"key": value` pairs of a JSON object without heap allocations.
/// Passes raw key bytes (without quotes) and raw value bytes (with quotes/braces intact).
/// Visitor returns `false` to stop scanning early once all required fields have been extracted.
/// Returns `false` if the input isn't a clean JSON object or contains an escaped key (caller falls back to JSONSerialization).
func scanJSONObjectUntil(
    _ raw: UnsafeRawBufferPointer,
    _ visit: (_ key: UnsafeRawBufferPointer, _ value: UnsafeRawBufferPointer) -> Bool
) -> Bool {
    guard let rawBase = raw.baseAddress else { return false }
    let base = rawBase.assumingMemoryBound(to: UInt8.self)
    let end = raw.count
    var idx = 0
    skipJSONWS(base, end, &idx)
    guard idx < end, base[idx] == 0x7B else { return false } // '{'
    idx += 1
    skipJSONWS(base, end, &idx)
    if idx < end, base[idx] == 0x7D { return true } // '{}'

    while idx < end {
        skipJSONWS(base, end, &idx)
        guard idx < end, base[idx] == 0x22 else { return false }
        let keyStart = idx + 1
        guard skipJSONString(base, end, &idx) else { return false }
        let keyEnd = idx - 1
        // If key contains a backslash escape, fall back to full JSON parser for exactness.
        if keyEnd > keyStart, memchr(base + keyStart, 0x5C, keyEnd - keyStart) != nil {
            return false
        }
        skipJSONWS(base, end, &idx)
        guard idx < end, base[idx] == 0x3A else { return false } // ':'
        idx += 1
        skipJSONWS(base, end, &idx)
        let valStart = idx
        guard skipJSONValue(base, end, &idx) else { return false }
        let valEnd = idx
        if !visit(
            UnsafeRawBufferPointer(start: base + keyStart, count: keyEnd - keyStart),
            UnsafeRawBufferPointer(start: base + valStart, count: valEnd - valStart)
        ) {
            return true
        }
        skipJSONWS(base, end, &idx)
        guard idx < end else { return false }
        let sep = base[idx]
        if sep == 0x2C { // ','
            idx += 1
        } else if sep == 0x7D { // '}'
            return true
        } else {
            return false
        }
    }
    return false
}

/// Convenience overload visiting all top-level keys.
func scanJSONObject(
    _ raw: UnsafeRawBufferPointer,
    _ visit: (_ key: UnsafeRawBufferPointer, _ value: UnsafeRawBufferPointer) -> Void
) -> Bool {
    scanJSONObjectUntil(raw) { k, v in visit(k, v); return true }
}

/// Unquotes a raw JSON string value slice if it contains no backslash escapes.
/// Returns `nil` if not a JSON string; sets `needsFallback = true` if it contains `\` escapes.
@inline(__always)
func unescapedJSONString(_ val: UnsafeRawBufferPointer, needsFallback: inout Bool) -> UnsafeRawBufferPointer? {
    guard val.count >= 2, let base = val.baseAddress else { return nil }
    let p = base.assumingMemoryBound(to: UInt8.self)
    guard p[0] == 0x22, p[val.count - 1] == 0x22 else { return nil }
    let innerCount = val.count - 2
    if innerCount > 0, memchr(p + 1, 0x5C, innerCount) != nil {
        needsFallback = true
        return nil
    }
    return UnsafeRawBufferPointer(start: p + 1, count: innerCount)
}

/// Parses a non-negative integer directly from a raw JSON number slice (overflow-safe).
@inline(__always)
func parseJSONInt(_ val: UnsafeRawBufferPointer) -> Int? {
    guard val.count > 0, let base = val.baseAddress else { return nil }
    let p = base.assumingMemoryBound(to: UInt8.self)
    var n = 0
    for i in 0..<val.count {
        let c = p[i]
        guard c >= 48, c <= 57 else { return nil }
        let (mul, ov1) = n.multipliedReportingOverflow(by: 10)
        if ov1 { return nil }
        let (sum, ov2) = mul.addingReportingOverflow(Int(c - 48))
        if ov2 { return nil }
        n = sum
    }
    return n
}

/// Parses a non-negative integer or simple decimal number directly from a raw JSON number slice.
/// Exact: the digits form an integer mantissa below 2^53 divided by an exact power of ten, which IEEE
/// rounds correctly (the same double `strtod` gives). Returns `nil` for anything else (negative,
/// exponent, more than 15 significant digits) so the caller falls back to JSONSerialization.
@inline(__always)
func parseJSONDouble(_ val: UnsafeRawBufferPointer) -> Double? {
    guard val.count > 0, let base = val.baseAddress else { return nil }
    let p = base.assumingMemoryBound(to: UInt8.self)
    var i = 0
    var mantissa: UInt64 = 0
    var digits = 0
    while i < val.count, p[i] >= 48, p[i] <= 57 {
        mantissa = mantissa * 10 + UInt64(p[i] - 48)
        digits += 1
        i += 1
        if digits > 15 { return nil }
    }
    guard digits > 0 else { return nil }
    if i == val.count { return Double(mantissa) }
    guard p[i] == 46 else { return nil } // '.'
    i += 1
    var fracDigits = 0
    while i < val.count {
        let c = p[i]
        guard c >= 48, c <= 57 else { return nil }
        mantissa = mantissa * 10 + UInt64(c - 48)
        digits += 1
        fracDigits += 1
        i += 1
        if digits > 15 { return nil }
    }
    guard fracDigits > 0 else { return nil }
    return Double(mantissa) / pow10Exact[fracDigits]
}

private let pow10Exact: [Double] = (0...15).map { n in (0..<n).reduce(1.0) { acc, _ in acc * 10 } }

// MARK: Fast POSIX filesystem walking and stat

struct StatInfo {
    var size: UInt64
    var mtime: Double
}

@inline(__always)
func fastStat(_ path: String) -> StatInfo? {
    var sb = Darwin.stat()
    guard stat(path, &sb) == 0 else { return nil }
    let mt = Double(sb.st_mtimespec.tv_sec) + Double(sb.st_mtimespec.tv_nsec) * 1e-9
    return StatInfo(size: UInt64(max(0, sb.st_size)), mtime: mt)
}

@inline(__always)
func fastMtime(_ path: String) -> Double? {
    var sb = Darwin.stat()
    guard stat(path, &sb) == 0 else { return nil }
    return Double(sb.st_mtimespec.tv_sec) + Double(sb.st_mtimespec.tv_nsec) * 1e-9
}

struct DiscoveredFile {
    var path: String
    var name: String
    var size: UInt64
    var mtime: Double
}

/// Recursively walks `root` using POSIX opendir/readdir, calling `stat` ONLY on files matching `matchName`.
/// Skips hidden files/directories (leading '.'). `shouldDescend(path, dirName, depth)` can prune entire subtrees (e.g. old Codex YYYY/MM/DD dirs).
func fastWalkFiles(
    root: String,
    shouldDescend: ((_ path: String, _ dirName: String, _ depth: Int) -> Bool)? = nil,
    matchName: (_ fileName: String) -> Bool,
    visit: (_ file: DiscoveredFile) -> Void
) {
    var stack: [(dir: String, depth: Int)] = [(root, 0)]
    while let (dirPath, depth) = stack.popLast() {
        guard let dir = opendir(dirPath) else { continue }
        defer { closedir(dir) }
        while let ent = readdir(dir) {
            let namePtr = withUnsafePointer(to: &ent.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { $0 }
            }
            if namePtr[0] == 0x2E { continue } // skip '.', '..', and hidden entries
            let dType = ent.pointee.d_type
            let name = String(cString: namePtr)
            if dType == DT_DIR {
                let full = dirPath + "/" + name
                if shouldDescend?(full, name, depth) ?? true {
                    stack.append((full, depth + 1))
                }
            } else if dType == DT_REG {
                if matchName(name) {
                    let full = dirPath + "/" + name
                    if let st = fastStat(full) {
                        visit(DiscoveredFile(path: full, name: name, size: st.size, mtime: st.mtime))
                    }
                }
            } else if dType == DT_UNKNOWN {
                let full = dirPath + "/" + name
                var sb = Darwin.stat()
                guard lstat(full, &sb) == 0 else { continue }
                let mode = sb.st_mode & S_IFMT
                if mode == S_IFDIR {
                    if shouldDescend?(full, name, depth) ?? true {
                        stack.append((full, depth + 1))
                    }
                } else if mode == S_IFREG, matchName(name) {
                    let mt = Double(sb.st_mtimespec.tv_sec) + Double(sb.st_mtimespec.tv_nsec) * 1e-9
                    visit(DiscoveredFile(path: full, name: name, size: UInt64(max(0, sb.st_size)), mtime: mt))
                }
            } else if dType == DT_LNK {
                // Match FileManager.DirectoryEnumerator: allow symlinked files, never recurse into symlinked directories (prevents symlink cycles).
                if matchName(name) {
                    let full = dirPath + "/" + name
                    var sb = Darwin.stat()
                    guard stat(full, &sb) == 0, (sb.st_mode & S_IFMT) == S_IFREG else { continue }
                    let mt = Double(sb.st_mtimespec.tv_sec) + Double(sb.st_mtimespec.tv_nsec) * 1e-9
                    visit(DiscoveredFile(path: full, name: name, size: UInt64(max(0, sb.st_size)), mtime: mt))
                }
            }
        }
    }
}

/// Runs `work` across up to `activeProcessorCount` threads using work stealing, giving each worker
/// one reusable `LineBuffer` across all items it processes.
func parallelForWithBuffer(count: Int, _ body: (Int, LineBuffer) -> Void) {
    guard count > 0 else { return }
    if count == 1 {
        body(0, LineBuffer())
        return
    }
    let next = WorkCounter()
    let workers = min(count, max(2, ProcessInfo.processInfo.activeProcessorCount))
    DispatchQueue.concurrentPerform(iterations: workers) { _ in
        let buffer = LineBuffer()
        while case let i = next.take(), i < count {
            body(i, buffer)
        }
    }
}

/// Runs `work` across up to `activeProcessorCount` threads using atomic work stealing.
/// Caller should sort inputs by descending cost (LPT scheduling) to minimize tail latency.
func parallelFor(count: Int, _ body: (Int) -> Void) {
    guard count > 0 else { return }
    if count == 1 {
        body(0)
        return
    }
    let next = WorkCounter()
    let workers = min(count, max(2, ProcessInfo.processInfo.activeProcessorCount))
    DispatchQueue.concurrentPerform(iterations: workers) { _ in
        while case let i = next.take(), i < count {
            body(i)
        }
    }
}

/// Shared next-index counter for work stealing. The lock is heap-allocated so its address is stable.
private final class WorkCounter: @unchecked Sendable {
    private let lock: UnsafeMutablePointer<os_unfair_lock>
    private var value = 0

    init() {
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
    }

    deinit {
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    @inline(__always)
    func take() -> Int {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        let i = value
        value += 1
        return i
    }
}
