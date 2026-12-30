import AppKit

struct Project: Identifiable {
    var id: String { path }
    var path: String, branch: String
    var changed: Int, unpushed: Int, stashes: Int
    var hasRemote: Bool
    var lastCommit: Date?
    var inspectionError: String?
    var name: String { (path as NSString).lastPathComponent }
    var isLoose: Bool { changed > 0 || unpushed > 0 || stashes > 0 }
    var problems: String {
        if let inspectionError { return inspectionError }
        var p: [String] = []
        if changed > 0 { p.append("\(changed) uncommitted file\(changed == 1 ? "" : "s")") }
        if unpushed > 0 && hasRemote { p.append("\(unpushed) unpushed commit\(unpushed == 1 ? "" : "s")") }
        if stashes > 0 { p.append("\(stashes) stash\(stashes == 1 ? "" : "es")") }
        if !hasRemote { p.append("only on this Mac") }
        return p.isEmpty ? "All committed and pushed" : p.joined(separator: ", ")
    }
}

final class ProjectsModel: Tool {
    @Published var list: [Project] = []
    /// Each is a project, or holds projects.
    @Published var folders = Sample.enabled ? ["~/Projects"] : ProjectsModel.saved(
        UserDefaults.standard.stringArray(forKey: "projectFolders"), legacy: UserDefaults.standard.string(forKey: "projectsFolder")) {
        didSet { UserDefaults.standard.set(folders, forKey: "projectFolders"); refresh() }
    }
    /// The shell for new Rex sessions. Empty for the login shell. Rex's command line doesn't use the shell set in the Rex app.
    @Published var shell = Sample.defaults?.string(forKey: "projectShell") ?? "" {
        didSet { UserDefaults.standard.set(shell, forKey: "projectShell") }
    }
    /// The ones macOS lists, and others that are installed, such as fish from Homebrew.
    static let shells: [String] = {
        if Sample.enabled { return ["/bin/zsh"] }
        let listed = ((try? String(contentsOfFile: "/etc/shells", encoding: .utf8)) ?? "").split(separator: "\n").map(String.init).filter { $0.hasPrefix("/") }
        let others = Shell.path.flatMap { p in ["fish", "nu", "bash", "zsh"].map { "\(p)/\($0)" } }
        return Set(listed + others).filter { FileManager.default.isExecutableFile(atPath: $0) }
            .sorted { (($0 as NSString).lastPathComponent, $0) < (($1 as NSString).lastPathComponent, $1) }
    }()
    var loose: Int { list.filter(\.isLoose).count }

    var unread: Int { list.filter { $0.inspectionError != nil }.count }

    static func saved(_ folders: [String]?, legacy: String?) -> [String] {
        if let folders { return folders }
        // Earlier versions had one folder.
        guard let folder = legacy, !folder.isEmpty else { return [] }
        return [folder]
    }
    override func refresh() {
        let f = folders
        load({ ProjectsModel.read(f) }) { if self.folders == f { self.list = $0 } else { self.refresh() } }
    }
    func count(in folder: String) -> Int {
        list.filter { $0.path == folder || ($0.path as NSString).deletingLastPathComponent == folder }.count
    }
    func remove(_ folder: String) { folders.removeAll { $0 == folder } }
    func openInRex(_ folder: String) {
        // A terminal deeper in a project is still in that project. One in a project is not in the folder that holds it.
        let s = shell, project = list.contains { $0.path == folder }
        rex { Rex.open(folder: folder, inside: project, shell: s) }
    }
    func add() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true; p.canChooseFiles = false; p.allowsMultipleSelection = true; p.prompt = "Add"
        p.message = "Choose a project, or a folder that holds projects."
        guard p.runModal() == .OK else { return }
        let new = p.urls.map(\.path).filter { !folders.contains($0) }
        if !new.isEmpty { folders += new }
    }

    static func read(_ folders: [String]) -> [Project] {
        let fm = FileManager.default
        let dirs = Set(folders.flatMap { f in [f] + ((try? fm.contentsOfDirectory(atPath: f)) ?? []).map { "\(f)/\($0)" } })
            .filter { fm.fileExists(atPath: $0 + "/.git") }.sorted()
        var out = [Project?](repeating: nil, count: dirs.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: dirs.count) { i in
            let p = inspect(dirs[i])
            lock.lock(); out[i] = p; lock.unlock()
        }
        return out.compactMap { $0 }.sorted {
            ($0.isLoose ? 0 : $0.hasRemote ? 2 : 1, $0.name.lowercased()) < ($1.isLoose ? 0 : $1.hasRemote ? 2 : 1, $1.name.lowercased())
        }
    }

    private static func inspect(_ dir: String) -> Project {
        func unread(_ reason: String = "Couldn’t be read") -> Project {
            Project(path: dir, branch: "", changed: 0, unpushed: 0, stashes: 0, hasRemote: false,
                    lastCommit: nil, inspectionError: reason)
        }
        func git(_ a: String...) -> String? {
            let options = ["-C", dir, "--no-pager", "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null",
                           "-c", "log.showSignature=false", "-c", "submodule.recurse=false"]
            let r = Shell.run("/usr/bin/git", options + a, timeout: 20, env: [
                "GIT_OPTIONAL_LOCKS": "0", "GIT_NO_LAZY_FETCH": "1", "GIT_ALLOW_PROTOCOL": "",
                "GIT_EXTERNAL_DIFF": "/usr/bin/false"])
            return r.ok ? r.out : nil
        }
        // Status can run a clean or process filter just to compare a tracked file. There is no
        // switch for all drivers, so look for them in the project's own config, with its includes and worktrees.
        // Those in your own config, such as Git LFS, are yours and may run.
        guard let list = git("config", "--includes", "--show-scope", "--list", "--name-only", "-z") else { return unread() }
        let keys = list.split(separator: "\0", omittingEmptySubsequences: false)
        if stride(from: 0, to: keys.count - 1, by: 2).contains(where: { i in
            ["local", "worktree"].contains(keys[i]) && keys[i + 1].hasPrefix("filter.") &&
                [".clean", ".process", ".smudge"].contains { keys[i + 1].hasSuffix($0) }
        }) { return unread("Not inspected (Git content filter)") }

        guard let status = git("status", "--porcelain", "--branch", "--ignore-submodules=all"),
              let header = status.split(separator: "\n").first, header.hasPrefix("## "),
              let remotes = git("remote"), let stashes = git("stash", "list") else { return unread() }
        let head = String(header.dropFirst(3)), remote = !remotes.isEmpty
        guard let commits = remote ? git("log", "--branches", "--not", "--remotes", "--format=%h") : "",
              let date = head.hasPrefix("No commits yet on ") ? "" : git("log", "-1", "--format=%ct") else { return unread() }
        return Project(path: dir, branch: head.components(separatedBy: "...")[0].components(separatedBy: " [")[0],
                       changed: status.split(separator: "\n").count - 1,
                       unpushed: commits.split(separator: "\n").count,
                       stashes: stashes.split(separator: "\n").count, hasRemote: remote,
                       lastCommit: Double(date.trimmingCharacters(in: .whitespacesAndNewlines)).map { Date(timeIntervalSince1970: $0) })
    }
}
