import Foundation

/// Spots requests to find a file by what's in it ("find the PDF about my lease", "dig up that
/// screenshot with the error", "search my files for INV-20931") and returns what to search for.
/// Narrow on purpose: "find flights to Tokyo" is a job for the agent, not file search.
public enum FileQuery {
    static let fileWords = ["file", "files", "pdf", "pdfs", "document", "documents", "doc", "docs", "screenshot", "screenshots",
                            "photo", "photos", "picture", "pictures", "image", "images", "note", "notes", "spreadsheet", "invoice",
                            "invoices", "receipt", "receipts", "presentation", "slides", "contract", "statement", "resume", "scan"]

    public static func detect(_ raw: String) -> String? {
        var s = String(Intent.stripLead(raw)).lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: " .!?"))
        let direct = ["search my files for ", "search my computer for ", "search my mac for ", "search files for ",
                      "look in my files for ", "dig up ", "search my files ", "find in my files "]
        if let p = direct.first(where: { s.hasPrefix($0) }) { return clean(String(s.dropFirst(p.count))) }
        let verbs = ["find ", "where is ", "where's ", "where are ", "locate ", "look for ", "search for ", "show me ", "get me ", "open "]
        guard let v = verbs.first(where: { s.hasPrefix($0) }) else { return nil }
        s = String(s.dropFirst(v.count))
        let words = s.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        guard words.contains(where: fileWords.contains) || s.contains(" in my files") || s.contains(" on my mac") else { return nil }
        // "open the X app" stays a quick command; "open" only counts with a file word and a description.
        if v == "open ", words.count < 3 { return nil }
        return clean(s)
    }

    static func clean(_ s: String) -> String? {
        var t = " " + s + " "
        for filler in [" in my files ", " on my mac ", " on my computer ", " that i ", " the one ", " my ", " the ", " a ", " that ", " which ",
                       " about ", " with ", " from ", " called ", " named ", " for "] {
            t = t.replacingOccurrences(of: filler, with: " ")
        }
        let out = t.trimmingCharacters(in: .whitespaces)
        return out.isEmpty ? nil : out
    }
}
