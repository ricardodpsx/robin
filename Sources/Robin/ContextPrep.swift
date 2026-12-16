import AppKit
import CryptoKit
import Foundation
import PDFKit

/// Everything Robin knows about the session before it starts listening.
struct SessionContext: Codable {
    var situation: Situation
    var situationText: String
    var aboutMe: String
    var briefing: String                 // prepared by Claude from the context files
    var documents: [Document]            // extracted text, for reference in the prompt
    var vocabulary: [String]             // names/jargon for speech recognition
    var files: [String]                  // file names that were read

    struct Document: Codable { var name: String; var text: String }

    static func bare(situation: Situation, situationText: String, aboutMe: String) -> SessionContext {
        SessionContext(situation: situation, situationText: situationText, aboutMe: aboutMe,
                       briefing: "", documents: [], vocabulary: [], files: [])
    }
}

/// Reads a context folder (resume, job post, slides, notes…) and has Claude condense it into a
/// briefing for live hinting. Results are cached by file contents + setup text.
@MainActor
final class ContextPreparer {
    enum Kind { case text, rich, pdf, image }

    struct FileInfo: Identifiable {
        let url: URL
        let kind: Kind
        var id: URL { url }
        var name: String { url.lastPathComponent }
    }

    static let textExts: Set<String> = ["txt", "md", "markdown", "csv", "json", "yaml", "yml", "html", "htm", "xml",
                                        "py", "swift", "js", "ts", "go", "java", "kt", "rb", "rs", "sql", "c", "cpp", "h", "sh"]
    static let richExts: Set<String> = ["docx", "doc", "rtf", "odt"]
    static let imageExts: Set<String> = ["png", "jpg", "jpeg", "gif", "webp"]

    private let config: Config
    init(config: Config) { self.config = config }

    // MARK: scanning

    static func scan(_ folder: URL) -> [FileInfo] {
        guard let e = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                                                     options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        var out: [FileInfo] = []
        for case let url as URL in e {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  ((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) < 25_000_000 else { continue }
            let ext = url.pathExtension.lowercased()
            let kind: Kind? = textExts.contains(ext) ? .text : richExts.contains(ext) ? .rich
                : ext == "pdf" ? .pdf : imageExts.contains(ext) ? .image : nil
            if let kind { out.append(FileInfo(url: url, kind: kind)) }
            if out.count >= 40 { break }
        }
        return out.sorted { $0.url.path < $1.url.path }
    }

    // MARK: prepare

    func prepare(folder: URL?, situation: Situation, situationText: String, aboutMe: String,
                 progress: (String) -> Void) async throws -> SessionContext {
        let files = folder.map(Self.scan) ?? []
        var session = SessionContext.bare(situation: situation, situationText: situationText, aboutMe: aboutMe)
        session.files = files.map(\.name)
        guard !files.isEmpty || !situationText.isEmpty || !aboutMe.isEmpty else { return session }

        // Cache hit?
        let key = cacheKey(files: files, situation: situation, situationText: situationText, aboutMe: aboutMe)
        let cacheURL = Config.directory.appendingPathComponent("cache/briefing-\(key).json")
        if let data = try? Data(contentsOf: cacheURL), let cached = try? JSONDecoder().decode(SessionContext.self, from: data) {
            progress("Using prepared briefing (\(files.count) files)")
            return cached
        }

        // Extract.
        var blocks: [[String: Any]] = []
        var docs: [SessionContext.Document] = []
        for (i, f) in files.enumerated() {
            progress("Reading \(i + 1)/\(files.count): \(f.name)")
            switch f.kind {
            case .text:
                if let t = try? String(contentsOf: f.url, encoding: .utf8) { docs.append(.init(name: f.name, text: t)) }
            case .rich:
                if let a = try? NSAttributedString(url: f.url, options: [:], documentAttributes: nil) {
                    docs.append(.init(name: f.name, text: a.string))
                }
            case .pdf:
                let text = PDFDocument(url: f.url)?.string ?? ""
                if text.trimmingCharacters(in: .whitespacesAndNewlines).count > 200 {
                    docs.append(.init(name: f.name, text: text))
                } else if let data = try? Data(contentsOf: f.url), data.count < 20_000_000 {
                    // Scanned/visual PDF: let Claude read it directly.
                    blocks.append(["type": "text", "text": "=== File: \(f.name) (PDF) ==="])
                    blocks.append(["type": "document", "source": ["type": "base64", "media_type": "application/pdf",
                                                                  "data": data.base64EncodedString()]])
                }
            case .image:
                if let data = try? Data(contentsOf: f.url), data.count < 4_500_000 {
                    let ext = f.url.pathExtension.lowercased()
                    let mime = ext == "png" ? "image/png" : ext == "gif" ? "image/gif" : ext == "webp" ? "image/webp" : "image/jpeg"
                    blocks.append(["type": "text", "text": "=== File: \(f.name) (image) ==="])
                    blocks.append(["type": "image", "source": ["type": "base64", "media_type": mime,
                                                               "data": data.base64EncodedString()]])
                }
            }
        }
        var budget = 400_000
        var docBlocks: [[String: Any]] = []
        for d in docs where budget > 0 {
            let t = String(d.text.prefix(budget))
            budget -= t.count
            docBlocks.append(["type": "text", "text": "=== File: \(d.name) ===\n\(t)"])
        }
        blocks = docBlocks + blocks

        progress("Preparing briefing with Claude…")
        let result = try await briefing(blocks: blocks, situation: situation, situationText: situationText, aboutMe: aboutMe)
        session.briefing = result.briefing
        session.vocabulary = result.vocabulary
        if situation == .auto, let s = Situation(rawValue: result.situation) { session.situation = s }
        session.documents = Self.excerpts(docs, totalChars: 40_000)

        try? FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(session) { try? data.write(to: cacheURL) }
        return session
    }

    /// Keeps the prompt bounded: each document gets a share of the budget.
    private static func excerpts(_ docs: [SessionContext.Document], totalChars: Int) -> [SessionContext.Document] {
        guard !docs.isEmpty else { return [] }
        let share = totalChars / docs.count
        return docs.map { d in
            d.text.count <= share ? d : .init(name: d.name, text: String(d.text.prefix(share)) + "\n[…truncated]")
        }
    }

    private func cacheKey(files: [FileInfo], situation: Situation, situationText: String, aboutMe: String) -> String {
        var h = SHA256()
        for f in files {
            let v = try? f.url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            h.update(data: Data("\(f.url.path)|\(v?.fileSize ?? 0)|\(v?.contentModificationDate?.timeIntervalSince1970 ?? 0)\n".utf8))
        }
        h.update(data: Data("\(situation.rawValue)|\(situationText)|\(aboutMe)|\(config.prepModel)|v1".utf8))
        return h.finalize().prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Claude

    private struct Briefing { var briefing: String; var vocabulary: [String]; var situation: String }

    private func briefing(blocks: [[String: Any]], situation: Situation, situationText: String, aboutMe: String) async throws -> Briefing {
        let instructions = """
        You are preparing a briefing for Robin, a live hint assistant that will help the user (ME) during an \
        upcoming \(situation == .auto ? "conversation (interview, presentation or meeting)" : situation.label.lowercased()). \
        During the conversation Robin shows ME tiny keyword hints; it will rely on this briefing for facts.

        Situation described by ME: \(situationText.isEmpty ? "(none)" : situationText)
        About ME, from ME: \(aboutMe.isEmpty ? "(none)" : aboutMe)

        Using the files above (if any), write `briefing` as terse plain text with these sections:
        ME — roles, years, skills, achievements with numbers; 3–8 stories usable as examples, one line each \
        (situation → action → result).
        THE SITUATION — who is involved, goals, agenda/audience, company/product/topic facts.
        LIKELY QUESTIONS — up to 15, each followed by 2–4 keyword cues for a strong answer grounded in the files.
        KEY FACTS & NUMBERS — things ME may need to recall instantly.
        Only use facts from the files and ME's notes; never invent. At most ~1500 words.

        `vocabulary`: up to 60 names, product names, acronyms and jargon likely to be spoken (for speech recognition).
        `situation`: interview, presentation, meeting, or auto if unclear.
        """
        let schema: [String: Any] = [
            "type": "object", "additionalProperties": false,
            "required": ["briefing", "vocabulary", "situation"],
            "properties": [
                "briefing": ["type": "string"],
                "vocabulary": ["type": "array", "items": ["type": "string"]],
                "situation": ["type": "string", "enum": ["interview", "presentation", "meeting", "auto"]],
            ]]
        var body: [String: Any] = [
            "model": config.prepModel,
            "max_tokens": 16000,
            "output_config": ["effort": "medium", "format": ["type": "json_schema", "schema": schema]],
            "messages": [["role": "user", "content": blocks + [["type": "text", "text": instructions]]]],
        ]
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 300
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.setValue(config.apiKey, forHTTPHeaderField: "x-api-key")
        req.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
        if ["claude-opus-5-5", "claude-opus-5", "claude-sonnet-5-5", "claude-fable-5-1"].contains(config.prepModel) {
            body["fallbacks"] = "default"
            req.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta")
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200, let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ClaudeClient.Failure.http(code, String(data: data, encoding: .utf8) ?? "")
        }
        if json["stop_reason"] as? String == "refusal" { throw ClaudeClient.Failure.api("Briefing request was declined") }
        let text = (json["content"] as? [[String: Any]])?
            .compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined() ?? ""
        guard let out = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            throw ClaudeClient.Failure.api("Briefing was not valid JSON")
        }
        return Briefing(briefing: out["briefing"] as? String ?? "",
                        vocabulary: out["vocabulary"] as? [String] ?? [],
                        situation: out["situation"] as? String ?? "auto")
    }
}
