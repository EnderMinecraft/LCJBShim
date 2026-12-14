import SwiftUI
import UniformTypeIdentifiers

private extension UTType {
    static let p12Cert = UTType(filenameExtension: "p12") ?? .data
}

@MainActor
final class PatcherViewModel: ObservableObject {
    @Published var certStatus: String = "No certificate loaded"
    @Published var certValid: Bool = false
    @Published var tweaksFolderURL: URL?
    @Published var lcDocsURL: URL?
    @Published var forceUsrLib: Bool = false
    @Published var forceResign: Bool = false
    @Published var isBusy: Bool = false
    @Published var logs: [String] = []

    @Published var pendingP12Data: Data?
    @Published var showPasswordPrompt: Bool = false
    @Published var passwordInput: String = ""

    private let savedP12URL: URL = {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("saved_cert.p12")
    }()

    private let savedPassKey = "TweakPatcher.CertPassword"

    init() {
        detectLiveContainerPaths()
        loadSavedCertificate()
    }

    func log(_ line: String) {
        logs.append(line)
    }

    func detectLiveContainerPaths() {
        let fm = FileManager.default
        if let lcHome = ProcessInfo.processInfo.environment["LC_HOME_PATH"], !lcHome.isEmpty {
            let docs = URL(fileURLWithPath: lcHome).appendingPathComponent("Documents")
            lcDocsURL = docs
            let tweaks = docs.appendingPathComponent("Tweaks")
            if fm.fileExists(atPath: tweaks.path) {
                tweaksFolderURL = tweaks
            }
        }

        let defaultsCls: AnyClass = UserDefaults.self
        let groupSel = NSSelectorFromString("lcAppGroupPath")
        if defaultsCls.responds(to: groupSel),
           let groupPath = (defaultsCls as AnyObject).perform(groupSel)?.takeUnretainedValue() as? String,
           !groupPath.isEmpty {
            let sharedTweaks = URL(fileURLWithPath: groupPath).appendingPathComponent("LiveContainer/Tweaks")
            if tweaksFolderURL == nil || fm.fileExists(atPath: sharedTweaks.appendingPathComponent("RootFS").path) {
                if fm.fileExists(atPath: sharedTweaks.path) {
                    tweaksFolderURL = sharedTweaks
                }
            }
        }

        if let t = tweaksFolderURL {
            log("Detected Tweaks: \(t.path)")
        } else {
            log("LiveContainer Tweaks folder not auto-detected (use Pick File/Folder).")
        }
    }

    func loadSavedCertificate() {
        guard let data = try? Data(contentsOf: savedP12URL) else { return }
        let pass = UserDefaults.standard.string(forKey: savedPassKey) ?? ""
        validateAndStore(data: data, password: pass, persist: false)
    }

    func autoLoadFromLiveContainer() {
        let fm = FileManager.default
        var candidates: [URL] = []
        if let docs = lcDocsURL {
            candidates.append(docs)
        }
        if let tweaks = tweaksFolderURL {
            candidates.append(tweaks.deletingLastPathComponent())
        }

        for dir in candidates {
            let p12URL = dir.appendingPathComponent("cert.p12")
            if fm.fileExists(atPath: p12URL.path), let data = try? Data(contentsOf: p12URL) {
                let passURL = dir.appendingPathComponent("pass.txt")
                let pass = (try? String(contentsOf: passURL, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                validateAndStore(data: data, password: pass, persist: true)
                return
            }
        }
        log("[CERT] cert.p12 not found in LiveContainer Documents. Use Settings -> Export Certificate in LiveContainer, or Import .p12 manually.")
    }

    func handleImportedP12(url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else {
            log("[CERT] Failed to read selected .p12 file.")
            return
        }
        if validateSilently(data: data, password: "") {
            validateAndStore(data: data, password: "", persist: true)
        } else {
            pendingP12Data = data
            passwordInput = ""
            showPasswordPrompt = true
        }
    }

    func confirmPendingP12() {
        guard let data = pendingP12Data else { return }
        pendingP12Data = nil
        validateAndStore(data: data, password: passwordInput, persist: true)
    }

    private func validateSilently(data: Data, password: String) -> Bool {
        (try? LCCertWrapper.certificate(withPKCS12Data: data, password: password)) != nil
    }

    private func validateAndStore(data: Data, password: String, persist: Bool) {
        do {
            let wrapper = try LCCertWrapper.certificate(withPKCS12Data: data, password: password)
            try wrapper.checkValidity()
            if persist {
                try data.write(to: savedP12URL, options: .atomic)
                UserDefaults.standard.set(password, forKey: savedPassKey)
            }
            let fmt = DateFormatter()
            fmt.dateStyle = .medium
            let ou = wrapper.organizationalUnit ?? "Certificate"
            certStatus = "\(ou) (Expires: \(fmt.string(from: wrapper.notValidAfter)))"
            certValid = true
            log("[CERT] Loaded: \(certStatus)")
        } catch {
            certStatus = "Invalid or expired certificate"
            certValid = false
            log("[CERT] Error: \(error.localizedDescription)")
        }
    }

    func patchAndSignAllTweaks() {
        guard let tweaksURL = tweaksFolderURL else {
            log("[ERR] Tweaks folder not found.")
            return
        }
        let targets = MachOPatcher.collectTweaksFolderBinaries(tweaksRoot: tweaksURL)
        if targets.isEmpty {
            log("[INFO] No .dylib, .framework, or .bundle binaries found in Tweaks/.")
            return
        }
        runPatchAndSign(urls: targets)
    }

    func patchAndSignPicked(url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        let binaries = MachOPatcher.collectBinaries(at: url)
        if binaries.isEmpty {
            if scoped { url.stopAccessingSecurityScopedResource() }
            log("[INFO] No Mach-O binaries found at \(url.lastPathComponent).")
            return
        }
        runPatchAndSign(urls: binaries, onComplete: {
            if scoped { url.stopAccessingSecurityScopedResource() }
        })
    }

    private func runPatchAndSign(urls: [URL], onComplete: (() -> Void)? = nil) {
        guard let certData = try? Data(contentsOf: savedP12URL), certValid else {
            log("[ERR] Import a valid .p12 certificate first.")
            onComplete?()
            return
        }
        let pass = UserDefaults.standard.string(forKey: savedPassKey) ?? ""
        let force = forceUsrLib
        let forceSign = forceResign
        isBusy = true
        log("--- Scanning \(urls.count) binary/binaries ---")

        DispatchQueue.global(qos: .userInitiated).async {
            var toSign: [URL] = []
            for fileURL in urls {
                do {
                    let res = try MachOPatcher.patchFile(at: fileURL, forceUsrLib: force)
                    let sigValid = !res.changed && SecuritySigner.isSignatureValid(at: fileURL)
                    if forceSign || res.changed || !sigValid {
                        toSign.append(fileURL)
                    }
                    DispatchQueue.main.async {
                        if res.changed || !res.logs.isEmpty {
                            self.log("File: \(fileURL.lastPathComponent)")
                            res.logs.forEach { self.log("  \($0)") }
                        } else if sigValid && !forceSign {
                            self.log("[SKIP] \(fileURL.lastPathComponent) (already signed & valid)")
                        }
                    }
                } catch {
                    DispatchQueue.main.async {
                        self.log("[PATCH ERR] \(fileURL.lastPathComponent): \(error.localizedDescription)")
                    }
                }
            }

            if toSign.isEmpty {
                DispatchQueue.main.async {
                    self.log("[DONE] All binaries are already patched and validly signed.")
                    self.isBusy = false
                    onComplete?()
                }
                return
            }

            SecuritySigner.sign(withFileURLs: toSign, key: certData, pass: pass) { success, error in
                DispatchQueue.main.async {
                    if success {
                        self.log("[SIGN] Success! Signed \(toSign.count) binary/binaries (including .bundle executables).")
                    } else {
                        self.log("[SIGN ERR] \(error?.localizedDescription ?? "Unknown error")")
                    }
                    self.isBusy = false
                    onComplete?()
                }
            }
        }
    }
}

struct ContentView: View {
    @StateObject private var vm = PatcherViewModel()
    @State private var showP12Picker = false
    @State private var showTargetPicker = false

    var body: some View {
        NavigationView {
            List {
                Section("Signing Certificate (.p12)") {
                    HStack {
                        Image(systemName: vm.certValid ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                            .foregroundColor(vm.certValid ? .green : .orange)
                        Text(vm.certStatus)
                            .font(.subheadline)
                    }

                    Button("Load cert.p12 from LiveContainer") {
                        vm.autoLoadFromLiveContainer()
                    }
                    .disabled(vm.isBusy)

                    Button("Import .p12 File...") {
                        showP12Picker = true
                    }
                    .disabled(vm.isBusy)
                }

                Section("Patch & Sign Tweaks") {
                    Toggle("Force patch unknown /usr/lib/", isOn: $vm.forceUsrLib)
                    Toggle("Force re-sign already valid files", isOn: $vm.forceResign)

                    Button {
                        vm.patchAndSignAllTweaks()
                    } label: {
                        Label("Patch & Sign All in Tweaks/ (+ .bundle)", systemImage: "wand.and.stars")
                    }
                    .disabled(vm.isBusy || !vm.certValid || vm.tweaksFolderURL == nil)

                    Button {
                        showTargetPicker = true
                    } label: {
                        Label("Pick File / .bundle / Folder...", systemImage: "folder")
                    }
                    .disabled(vm.isBusy || !vm.certValid)
                }

                Section {
                    if vm.logs.isEmpty {
                        Text("Logs will appear here.")
                            .foregroundColor(.secondary)
                            .font(.caption)
                    } else {
                        ForEach(Array(vm.logs.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(.caption2, design: .monospaced))
                                .textSelection(.enabled)
                        }
                    }
                } header: {
                    HStack {
                        Text("Log")
                        Spacer()
                        if !vm.logs.isEmpty {
                            Button("Clear") { vm.logs.removeAll() }
                                .font(.caption)
                        }
                    }
                }
            }
            .navigationTitle("TweakPatcher")
            .fileImporter(isPresented: $showP12Picker, allowedContentTypes: [.p12Cert, .data]) { result in
                if case .success(let url) = result {
                    vm.handleImportedP12(url: url)
                }
            }
            .fileImporter(isPresented: $showTargetPicker, allowedContentTypes: [.item, .folder, .bundle]) { result in
                if case .success(let url) = result {
                    vm.patchAndSignPicked(url: url)
                }
            }
            .alert("Enter .p12 Password", isPresented: $vm.showPasswordPrompt) {
                SecureField("Password", text: $vm.passwordInput)
                Button("OK") { vm.confirmPendingP12() }
                Button("Cancel", role: .cancel) { vm.pendingP12Data = nil }
            }
        }
    }
}
