import Foundation

/// Judges a shell command another AI agent wants to run. Only destructive or hard-to-undo
/// commands are flagged; everything else passes without bothering the user.
public enum CommandRisk {
    public struct Finding: Equatable, Sendable {
        /// Plain words for the alert: "deletes files", "force-pushes over remote history".
        public let what: String
    }

    /// The first dangerous thing the command does, or nil if it looks safe.
    public static func check(_ command: String) -> Finding? {
        // Each part of a pipeline or chain is checked on its own: `cd x && rm -rf y`.
        for part in split(command) {
            if let f = checkOne(part) { return f }
        }
        // Downloads piped straight into a shell run code nobody has read.
        let c = command.lowercased()
        if c.range(of: #"(curl|wget)[^|]*\|\s*(sudo\s+)?(ba|z|da)?sh\b"#, options: .regularExpression) != nil {
            return Finding(what: "runs a script straight from the internet")
        }
        return nil
    }

    static func checkOne(_ part: String) -> Finding? {
        var words = tokens(part)
        // Look through wrappers: sudo, env VAR=1, nohup, time, xargs.
        var sudo = false
        while let w = words.first, ["sudo", "doas", "env", "nohup", "time", "command", "exec", "xargs", "nice"].contains(w) || w.contains("=") && !w.hasPrefix("-") {
            if w == "sudo" || w == "doas" { sudo = true }
            words.removeFirst()
        }
        guard let cmd = words.first.map({ ($0 as NSString).lastPathComponent }) else { return nil }
        let args = Array(words.dropFirst())
        let flags = Set(args.filter { $0.hasPrefix("-") })
        let joined = args.joined(separator: " ")

        switch cmd {
        case "rm", "rmdir", "unlink", "srm", "shred":
            let recursive = flags.contains { $0.hasPrefix("-") && !$0.hasPrefix("--") && ($0.contains("r") || $0.contains("R")) } || flags.contains("--recursive")
            return Finding(what: recursive ? "deletes folders and everything in them" : "deletes files")
        case "trash": return Finding(what: "moves files to the Trash")
        case "find" where args.contains("-delete") || joined.contains("-exec rm"): return Finding(what: "finds and deletes files")
        case "git":
            let sub = args.first ?? ""
            if sub == "push", flags.contains("-f") || flags.contains("--force") || flags.contains("--force-with-lease") || args.contains(where: { $0.hasPrefix("+") }) {
                return Finding(what: "force-pushes over the remote history")
            }
            if sub == "push", flags.contains("--delete") || args.contains(where: { $0.hasPrefix(":") }) { return Finding(what: "deletes a remote branch") }
            if sub == "reset", flags.contains("--hard") { return Finding(what: "throws away uncommitted changes (git reset --hard)") }
            if sub == "clean", flags.contains(where: { $0.contains("f") }) { return Finding(what: "deletes untracked files (git clean)") }
            if sub == "checkout", args.contains("--") || args.contains(".") { return Finding(what: "discards changes to files (git checkout)") }
            if sub == "restore", !flags.contains("--staged") { return Finding(what: "discards changes to files (git restore)") }
            if sub == "branch", flags.contains("-D") { return Finding(what: "deletes a branch") }
            if sub == "stash", args.dropFirst().first == "drop" || args.dropFirst().first == "clear" { return Finding(what: "deletes stashed work") }
            if sub == "filter-branch" || sub == "filter-repo" { return Finding(what: "rewrites the repository history") }
            return nil
        case "dd" where joined.contains("of="): return Finding(what: "writes raw data to a disk or file")
        case "mkfs", "newfs", "fdisk", "gpt": return Finding(what: "formats or repartitions a disk")
        case "diskutil" where ["erasedisk", "erasevolume", "partitiondisk", "zerodisk", "secureerase", "reformat", "apfs"].contains(args.first?.lowercased() ?? ""):
            return Finding(what: "erases or repartitions a disk")
        case "chmod", "chown", "chgrp":
            if flags.contains("-R") || joined.contains(" / ") || args.last == "/" || args.contains("777") { return Finding(what: "changes permissions on many files") }
            return nil
        case "kill", "killall", "pkill":
            return flags.contains("-9") || flags.contains("-KILL") ? Finding(what: "force-quits running programs") : nil
        case "shutdown", "reboot", "halt": return Finding(what: "shuts down or restarts the Mac")
        case "launchctl" where ["unload", "remove", "bootout", "disable"].contains(args.first ?? ""): return Finding(what: "removes a background service")
        case "crontab" where flags.contains("-r"): return Finding(what: "deletes all scheduled jobs")
        case "truncate": return Finding(what: "empties files")
        case "mv" where args.last == "/dev/null": return Finding(what: "destroys a file")
        case "security" where (args.first ?? "").hasPrefix("delete"): return Finding(what: "deletes Keychain items")
        case "defaults" where args.first == "delete": return Finding(what: "deletes app settings")
        case "tmutil" where args.first == "delete": return Finding(what: "deletes Time Machine backups")
        case "csrutil", "spctl": return Finding(what: "changes macOS security protection")
        case "docker", "podman":
            if ["rm", "rmi", "prune"].contains(args.first ?? "") || joined.contains("system prune") || joined.contains("volume rm") { return Finding(what: "deletes containers, images or volumes") }
            return nil
        case "kubectl" where args.first == "delete": return Finding(what: "deletes Kubernetes resources")
        case "terraform" where args.first == "destroy" || joined.contains("-auto-approve"): return Finding(what: "destroys or changes cloud infrastructure")
        case "npm", "pnpm", "yarn":
            // (A where clause would only bind to the last pattern, so check inside.)
            return args.first == "publish" ? Finding(what: "publishes a package") : nil
        case "psql", "mysql", "sqlite3", "mongo", "mongosh", "redis-cli":
            let u = joined.uppercased()
            if u.contains("DROP ") || u.contains("TRUNCATE ") || u.contains("DELETE FROM") || u.contains("FLUSHALL") || u.contains("DROPDATABASE") {
                return Finding(what: "deletes database data")
            }
            return nil
        default: break
        }
        // Writing over a file with > is easy to miss; only flag it for files outside the project, like dotfiles.
        if part.range(of: #"(^|[^>])>\s*~?/?(\.|etc/|usr/|System/)"#, options: .regularExpression) != nil {
            return Finding(what: "overwrites a system or settings file")
        }
        if sudo { return Finding(what: "runs a command as administrator") }
        return nil
    }

    /// Splits on ; && || | and newlines, outside quotes.
    static func split(_ s: String) -> [String] {
        var parts: [String] = [], cur = "", quote: Character?
        var i = s.startIndex
        while i < s.endIndex {
            let c = s[i]
            if let q = quote { if c == q { quote = nil }; cur.append(c) }
            else if c == "'" || c == "\"" { quote = c; cur.append(c) }
            else if c == ";" || c == "\n" || c == "|" || c == "&" { if !cur.trimmingCharacters(in: .whitespaces).isEmpty { parts.append(cur) }; cur = "" }
            else { cur.append(c) }
            i = s.index(after: i)
        }
        if !cur.trimmingCharacters(in: .whitespaces).isEmpty { parts.append(cur) }
        // Commands inside $( ) and bash -c "…" are checked too.
        var nested: [String] = []
        for p in parts {
            if let r = p.range(of: #"(ba|z)?sh\s+-c\s+['"](.+)['"]"#, options: .regularExpression) {
                let inner = String(p[r]).replacingOccurrences(of: #"^(ba|z)?sh\s+-c\s+['"]"#, with: "", options: .regularExpression).dropLast()
                nested += split(String(inner))
            }
            if let r = p.range(of: #"\$\((.+)\)"#, options: .regularExpression) { nested += split(String(p[r].dropFirst(2).dropLast())) }
        }
        return parts + nested
    }

    static func tokens(_ s: String) -> [String] {
        var out: [String] = [], cur = "", quote: Character?
        for c in s {
            if let q = quote { if c == q { quote = nil } else { cur.append(c) } }
            else if c == "'" || c == "\"" { quote = c }
            else if c == " " || c == "\t" { if !cur.isEmpty { out.append(cur); cur = "" } }
            else { cur.append(c) }
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }
}
