import Foundation
import Darwin

/// Tokenizes arguments, not shell programs. Nothing is evaluated or expanded by a shell.
enum ArgumentLexer {
    static func split(_ text: String, comments: Bool = false) throws -> [String] {
        var result: [String] = [], token = "", quote: Character?, escaped = false, started = false
        for c in text {
            if escaped { token.append(c); escaped = false; started = true; continue }
            if c == "\\", quote != "'" { escaped = true; started = true; continue }
            if let current = quote {
                if c == current { quote = nil } else { token.append(c) }
                started = true
            } else if c == "\"" || c == "'" { quote = c; started = true
            } else if c == "#", comments { break
            } else if c.isWhitespace {
                if started { result.append(token); token = ""; started = false }
            } else { token.append(c); started = true }
        }
        guard quote == nil, !escaped else { throw RopeError("Close the quote or trailing escape in the SSH arguments.") }
        if started { result.append(token) }
        return result
    }
}

struct SSHConnection: Equatable {
    let destination: String
    let options: [String]

    static func parse(_ command: String) throws -> SSHConnection {
        var tokens = try ArgumentLexer.split(command)
        if tokens.first == "ssh" || tokens.first == "/usr/bin/ssh" { tokens.removeFirst() }
        var options: [String] = [], destination: String?
        var i = 0
        while i < tokens.count {
            let token = tokens[i]
            if !token.hasPrefix("-") {
                guard destination == nil, i == tokens.count - 1 else {
                    throw RopeError("Enter SSH connection arguments and a server, without a remote command.")
                }
                destination = token; i += 1; continue
            }
            if ["-4", "-6", "-C", "-A", "-a", "-v", "-vv", "-vvv"].contains(token) {
                options.append(token); i += 1; continue
            }
            guard token.count >= 2 else { throw RopeError("An SSH option is incomplete.") }
            let flag = String(token.prefix(2))
            guard ["-p", "-i", "-J", "-l", "-F", "-o", "-c"].contains(flag) else {
                throw RopeError("\(token) is not a connection option. Use -p, -i, -J, -l, -F, -o, -c, -4, -6, -A, or -C.")
            }
            let value: String
            if token.count > 2 { value = String(token.dropFirst(2)) }
            else {
                i += 1
                guard i < tokens.count else { throw RopeError("\(flag) needs a value.") }
                value = tokens[i]
            }
            guard !value.isEmpty, !value.contains("\0"), !value.contains("\n") else {
                throw RopeError("\(flag) needs a valid value.")
            }
            if flag == "-p", !(Int(value).map { (1...65535).contains($0) } ?? false) {
                throw RopeError("The SSH port must be between 1 and 65535.")
            }
            if flag == "-o" {
                let key = value.split(whereSeparator: { $0 == "=" || $0.isWhitespace }).first?.lowercased() ?? ""
                guard !["remotecommand", "sessiontype", "requesttty", "controlpath", "controlmaster", "controlpersist"].contains(key) else {
                    throw RopeError("Rope manages \(key) for file transfers. Keep it out of the connection arguments.")
                }
            }
            options += [flag, ["-i", "-F"].contains(flag) ? (value as NSString).expandingTildeInPath : value]
            i += 1
        }
        guard let destination, !destination.isEmpty,
              destination.range(of: #"^[A-Za-z0-9_\[][A-Za-z0-9_.@:\[\]%+\-]*$"#, options: .regularExpression) != nil,
              !destination.contains("://") else {
            throw RopeError("Enter a host alias or user@host. For a custom port, use -p before the host.")
        }
        return SSHConnection(destination: destination, options: options)
    }

    func arguments(socketDirectory: String) -> [String] {
        ["-T", "-o", "ConnectTimeout=12", "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3",
         "-o", "RemoteCommand=none", "-o", "RequestTTY=no", "-o", "ControlMaster=auto",
         "-o", "ControlPersist=60", "-o", "ControlPath=\(socketDirectory)/%C"] + options
    }
}

enum SSHConfigReader {
    static func aliases(at url: URL = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".ssh/config")) -> [String] {
        var visited = Set<String>(), aliases = Set<String>()
        read(url, depth: 0, visited: &visited, aliases: &aliases)
        return aliases.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private static func read(_ url: URL, depth: Int, visited: inout Set<String>, aliases: inout Set<String>) {
        guard depth < 16, visited.insert(url.standardizedFileURL.path).inserted,
              let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        for line in text.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            let divider = trimmed.firstIndex { $0.isWhitespace || $0 == "=" } ?? trimmed.endIndex
            let key = trimmed[..<divider].lowercased()
            let remainder = trimmed[divider...].drop(while: { $0.isWhitespace || $0 == "=" })
            guard let values = try? ArgumentLexer.split(String(remainder), comments: true) else { continue }
            if key == "host" {
                for value in values where !value.contains(where: { "*?![".contains($0) }) {
                    if (try? SSHConnection.parse(value)) != nil { aliases.insert(value) }
                }
            } else if key == "include" {
                for value in values {
                    let expanded = (value as NSString).expandingTildeInPath
                    // OpenSSH resolves relative user includes against ~/.ssh, even from nested includes.
                    let path = expanded.hasPrefix("/") ? expanded : NSHomeDirectory() + "/.ssh/" + expanded
                    for match in matches(path) { read(URL(fileURLWithPath: match), depth: depth + 1, visited: &visited, aliases: &aliases) }
                }
            }
        }
    }

    private static func matches(_ pattern: String) -> [String] {
        var value = glob_t()
        defer { globfree(&value) }
        guard glob(pattern, 0, nil, &value) == 0, let paths = value.gl_pathv else { return [] }
        return (0..<Int(value.gl_pathc)).compactMap { paths[$0].map { String(cString: $0) } }
    }
}
