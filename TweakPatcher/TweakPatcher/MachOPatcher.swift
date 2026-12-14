import Foundation

struct PatchResult {
    let url: URL
    let changed: Bool
    let logs: [String]
}

enum MachOPatcher {
    private static let lcDylibCmds: Set<UInt32> = [
        0xC,         // LC_LOAD_DYLIB
        0x80000018,  // LC_LOAD_WEAK_DYLIB
        0x1F,        // LC_REEXPORT_DYLIB
        0x20,        // LC_LAZY_LOAD_DYLIB
        0x80000023,  // LC_LOAD_UPWARD_DYLIB
    ]
    private static let lcSegment64: UInt32 = 0x19
    private static let lcRpath: UInt32 = 0x8000001C

    private static let injectRpaths = [
        "@loader_path",
        "@loader_path/../../../..",
    ]

    private static let systemUsrLibPrefixes = [
        "/usr/lib/system/",
        "/usr/lib/swift/",
        "/usr/lib/closure/",
    ]

    private static let systemUsrLibNames = [
        "libsystem", "libobjc", "libc++", "libsqlite3", "libz.", "libxml2",
        "libicucore", "libarchive", "libbz2", "libiconv", "libcharset", "libresolv",
        "libnetwork", "libmobilegestalt", "libbsm", "libcompression", "libcoretls",
        "libcurl", "libenergytrace", "liblangid", "liblzma", "libpcap", "libpthread",
        "libsandbox", "libtidy", "libutil", "libxar", "libxslt", "libcrfsuite",
        "libaudiotoolboxutility", "libmatch", "libaccessibility", "libncurses",
        "libedit", "libffi", "libstdc++", "libgmalloc",
    ]

    private static let knownJBUsrLibs = [
        "libsubstrate", "libhooker", "libellekit", "libsubstitute", "libblackjack",
        "libcolorpicker", "libsparkcolourpicker", "libskittycolor", "libcephei",
        "librocketbootstrap", "libapplist", "libprefs", "libsandy", "libactivator",
        "libhdev", "libgsfont", "libmryipc", "libflora", "libkrw", "libiosexec",
    ]

    private static func readU32LE(_ data: Data, _ off: Int) -> UInt32 {
        UInt32(data[off])
            | (UInt32(data[off + 1]) << 8)
            | (UInt32(data[off + 2]) << 16)
            | (UInt32(data[off + 3]) << 24)
    }

    private static func readU32BE(_ data: Data, _ off: Int) -> UInt32 {
        (UInt32(data[off]) << 24)
            | (UInt32(data[off + 1]) << 16)
            | (UInt32(data[off + 2]) << 8)
            | UInt32(data[off + 3])
    }

    private static func writeU32LE(_ data: inout Data, _ off: Int, _ val: UInt32) {
        data[off] = UInt8(val & 0xFF)
        data[off + 1] = UInt8((val >> 8) & 0xFF)
        data[off + 2] = UInt8((val >> 16) & 0xFF)
        data[off + 3] = UInt8((val >> 24) & 0xFF)
    }

    static func isMachO(_ data: Data) -> Bool {
        guard data.count >= 32 else { return false }
        let mLE = readU32LE(data, 0)
        if mLE == 0xFEEDFACF { return true }
        let mBE = readU32BE(data, 0)
        if mBE == 0xCAFEBABE {
            let nfat = Int(readU32BE(data, 4))
            return nfat >= 1 && nfat <= 16 && data.count >= 8 + nfat * 20
        }
        return false
    }

    private static func mapDylibPath(_ oldPath: String, forceUsrLib: Bool) -> (String?, String) {
        var norm = oldPath
        var wasRootless = false
        if norm.hasPrefix("/var/jb/") {
            norm = String(norm.dropFirst(7))
            wasRootless = true
        }

        if norm.hasPrefix("/Library/Frameworks/") {
            return ("@rpath/" + norm.dropFirst("/Library/Frameworks/".count), "patch")
        }
        if norm.hasPrefix("/Library/MobileSubstrate/DynamicLibraries/") {
            return ("@rpath/" + norm.dropFirst("/Library/MobileSubstrate/DynamicLibraries/".count), "patch")
        }
        if norm.hasPrefix("/usr/lib/") {
            if systemUsrLibPrefixes.contains(where: { norm.hasPrefix($0) }) {
                return (nil, "system")
            }
            let fileName = (norm as NSString).lastPathComponent
            let lower = fileName.lowercased()
            if systemUsrLibNames.contains(where: { lower.hasPrefix($0) }) {
                return (nil, "system")
            }
            if wasRootless || forceUsrLib || knownJBUsrLibs.contains(where: { lower.hasPrefix($0) }) {
                return ("@rpath/" + fileName, "patch")
            }
            return (nil, "unknown_usr_lib")
        }
        if wasRootless {
            return ("@rpath/" + (norm as NSString).lastPathComponent, "patch")
        }
        return (nil, "keep")
    }

    private static func addRpathIfMissing(
        _ data: inout Data,
        base: Int,
        rpath: String,
        existingRpaths: inout Set<String>,
        minSectOff: Int
    ) -> Bool {
        if existingRpaths.contains(rpath) { return false }
        let ncmds = readU32LE(data, base + 16)
        let sizeofcmds = readU32LE(data, base + 20)
        let endOfCmds = base + 32 + Int(sizeofcmds)

        var rawPath = Data(rpath.utf8)
        rawPath.append(0)
        let cmdsize = (12 + rawPath.count + 7) & ~7

        guard endOfCmds + cmdsize <= base + minSectOff else { return false }
        for i in endOfCmds..<(endOfCmds + cmdsize) {
            if data[i] != 0 { return false }
        }

        writeU32LE(&data, endOfCmds, lcRpath)
        writeU32LE(&data, endOfCmds + 4, UInt32(cmdsize))
        writeU32LE(&data, endOfCmds + 8, 12)
        data.replaceSubrange((endOfCmds + 12)..<(endOfCmds + 12 + rawPath.count), with: rawPath)
        for i in (endOfCmds + 12 + rawPath.count)..<(endOfCmds + cmdsize) {
            data[i] = 0
        }

        writeU32LE(&data, base + 16, ncmds + 1)
        writeU32LE(&data, base + 20, sizeofcmds + UInt32(cmdsize))
        existingRpaths.insert(rpath)
        return true
    }

    static func patchFile(at url: URL, forceUsrLib: Bool = false) throws -> PatchResult {
        var data = try Data(contentsOf: url)
        guard isMachO(data) else {
            return PatchResult(url: url, changed: false, logs: [])
        }

        var offsets: [Int] = []
        if readU32BE(data, 0) == 0xCAFEBABE {
            let nfat = Int(readU32BE(data, 4))
            for i in 0..<nfat {
                let off = Int(readU32BE(data, 8 + i * 20 + 8))
                offsets.append(off)
            }
        } else {
            offsets.append(0)
        }

        var changed = false
        var logs: [String] = []

        for base in offsets {
            guard base + 32 <= data.count else { continue }
            guard readU32LE(data, base) == 0xFEEDFACF else { continue }

            let ncmds = Int(readU32LE(data, base + 16))
            var pos = base + 32
            var existingRpaths = Set<String>()
            var minSectOff = data.count - base
            var needsRpath = false

            for _ in 0..<ncmds {
                guard pos + 8 <= data.count else { break }
                let cmd = readU32LE(data, pos)
                let cmdsize = Int(readU32LE(data, pos + 4))
                guard cmdsize >= 8, pos + cmdsize <= data.count else { break }

                if lcDylibCmds.contains(cmd) && cmdsize >= 24 {
                    let stroff = Int(readU32LE(data, pos + 8))
                    if stroff < cmdsize {
                        let slice = data[(pos + stroff)..<(pos + cmdsize)]
                        let strData = slice.prefix(while: { $0 != 0 })
                        let oldPath = String(data: strData, encoding: .utf8) ?? ""
                        if oldPath.hasPrefix("@rpath/") {
                            needsRpath = true
                        }
                        let (newPathOpt, status) = mapDylibPath(oldPath, forceUsrLib: forceUsrLib)
                        if status == "patch", let newPath = newPathOpt, newPath != oldPath {
                            let newBytes = Data(newPath.utf8)
                            let maxSpace = cmdsize - stroff
                            if newBytes.count < maxSpace {
                                data.replaceSubrange((pos + stroff)..<(pos + stroff + newBytes.count), with: newBytes)
                                for i in (pos + stroff + newBytes.count)..<(pos + cmdsize) {
                                    data[i] = 0
                                }
                                changed = true
                                needsRpath = true
                                logs.append("[PATCH] \(oldPath) -> \(newPath)")
                            } else {
                                logs.append("[ERROR] No space: \(oldPath)")
                            }
                        } else if status == "unknown_usr_lib" {
                            logs.append("[SKIP?] \(oldPath)")
                        }
                    }
                } else if cmd == lcRpath && cmdsize >= 12 {
                    let stroff = Int(readU32LE(data, pos + 8))
                    if stroff < cmdsize {
                        let slice = data[(pos + stroff)..<(pos + cmdsize)]
                        let rp = String(data: slice.prefix(while: { $0 != 0 }), encoding: .utf8) ?? ""
                        existingRpaths.insert(rp)
                    }
                } else if cmd == lcSegment64 && cmdsize >= 72 {
                    let nsects = Int(readU32LE(data, pos + 64))
                    for s in 0..<nsects {
                        let sp = pos + 72 + s * 80
                        if sp + 80 <= pos + cmdsize {
                            let sectOff = Int(readU32LE(data, sp + 48))
                            if sectOff > 0 {
                                minSectOff = min(minSectOff, sectOff)
                            }
                        }
                    }
                }

                pos += cmdsize
            }

            if needsRpath {
                for rp in injectRpaths {
                    if addRpathIfMissing(&data, base: base, rpath: rp, existingRpaths: &existingRpaths, minSectOff: minSectOff) {
                        changed = true
                        logs.append("[RPATH] +\(rp)")
                    }
                }
            }
        }

        if changed {
            try data.write(to: url, options: .atomic)
        }
        return PatchResult(url: url, changed: changed, logs: Array(NSOrderedSet(array: logs)) as? [String] ?? logs)
    }

    static func bundleExecutableURL(for bundleURL: URL) -> URL? {
        let infoURL = bundleURL.appendingPathComponent("Info.plist")
        if let dict = NSDictionary(contentsOf: infoURL),
           let execName = dict["CFBundleExecutable"] as? String, !execName.isEmpty {
            let candidate = bundleURL.appendingPathComponent(execName)
            if FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        let fallback = bundleURL.appendingPathComponent(bundleURL.deletingPathExtension().lastPathComponent)
        if FileManager.default.fileExists(atPath: fallback.path) {
            return fallback
        }
        return nil
    }

    static func collectTweaksFolderBinaries(tweaksRoot: URL) -> [URL] {
        let fm = FileManager.default
        var results: [URL] = []

        if let items = try? fm.contentsOfDirectory(at: tweaksRoot, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            for item in items {
                let ext = item.pathExtension.lowercased()
                if ext == "dylib" {
                    results.append(item)
                } else if ext == "framework", let exec = bundleExecutableURL(for: item) {
                    results.append(exec)
                }
            }
        }

        let prefBundles = tweaksRoot
            .appendingPathComponent("RootFS/Library/PreferenceBundles")
        if let bundles = try? fm.contentsOfDirectory(at: prefBundles, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            for b in bundles {
                let ext = b.pathExtension.lowercased()
                if (ext == "bundle" || ext == "framework"), let exec = bundleExecutableURL(for: b) {
                    results.append(exec)
                }
            }
        }

        return results
    }

    static func collectBinaries(at url: URL) -> [URL] {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return [] }
        if !isDir.boolValue {
            if let data = try? Data(contentsOf: url, options: .mappedIfSafe), isMachO(data) {
                return [url]
            }
            return []
        }

        let ext = url.pathExtension.lowercased()
        if (ext == "bundle" || ext == "framework"), let exec = bundleExecutableURL(for: url) {
            return [exec]
        }

        var found: [URL] = []
        if let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) {
            for case let fileURL as URL in enumerator {
                let isRegular = (try? fileURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? false
                if isRegular, let data = try? Data(contentsOf: fileURL, options: .mappedIfSafe), isMachO(data) {
                    found.append(fileURL)
                }
            }
        }
        return found
    }
}
