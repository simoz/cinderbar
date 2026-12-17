import Foundation

// Google Antigravity CLI (agy) keeps one compact transcript per conversation:
//
//   $AGY_DIR/brain/<conversation id>/.system_generated/logs/transcript.jsonl
//
// AGY_DIR defaults to ~/.gemini/antigravity-cli. Model steps carry created_at,
// model and either top-level input_tokens / output_tokens / cache_read_tokens /
// cache_write_tokens (input already excludes cache reads) or a nested Gemini
// usage dict. Ported from Burn Bar's agy lane. Burn only: Antigravity's plan
// quota is not written to disk, and the OAuth token file is never opened.
public enum Agy {
    public static var home: URL {
        if let env = ProcessInfo.processInfo.environment["AGY_DIR"], !env.isEmpty {
            return URL(fileURLWithPath: (env as NSString).expandingTildeInPath)
        }
        return URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".gemini/antigravity-cli")
    }

    static let transcriptTail = ".system_generated/logs/transcript.jsonl"

    /// "Gemini 4 Neon (High)" -> "gemini-4-neon-high".
    public static func modelKey(_ name: String) -> String {
        let spaced = name.replacingOccurrences(of: #"[()]"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let dashed = spaced.replacingOccurrences(of: #"[\s_]+"#, with: "-", options: .regularExpression)
            .replacingOccurrences(of: #"-+"#, with: "-", options: .regularExpression)
        // cleanAccount drops what must not reach the panel or a terminal: control,
        // zero-width and bidi-override characters.
        let key = String(dashed.trimmingCharacters(in: CharacterSet(charactersIn: "-")).prefix(64))
        return cleanAccount(key, limit: 64) ?? ""
    }

    /// Antigravity writes this line into the user's own step, so it is searched for
    /// in text of any size. The names are bounded: with an open-ended `.+?` a long
    /// line that never ends in a full stop takes quadratic time.
    static let modelSelection = try! NSRegularExpression(pattern: #"Model Selection` (?:from .{1,80}? )?to (.{1,80}?)\.(?:\s|$|<)"#)

    static func selectedModel(_ content: String) -> String? {
        let range = NSRange(content.startIndex..., in: content)
        guard let m = modelSelection.firstMatch(in: content, range: range), let r = Range(m.range(at: 1), in: content) else { return nil }
        let key = modelKey(String(content[r]))
        return key.isEmpty ? nil : key
    }
}

/// A count that is really a count: a bool, a string, a negative, a fraction or
/// anything past 1e12 is not. The bound also keeps the sums from overflowing.
/// A missing or null field is a zero.
private func agyCount(_ v: Any?) -> Int? {
    guard let v, !(v is NSNull) else { return 0 }
    guard let d = plainNumber(v), d >= 0, d == d.rounded(), d < 1e12 else { return nil }
    return Int(d)
}

/// One line of an Antigravity transcript. A model-selection line only updates
/// `state.model`, so later steps that name no model are still attributed.
public func agyExtract(_ line: [String: Any], _ state: inout ExtractState, _ session: String) -> LineYield {
    var model = ""
    for field in ["model", "model_name", "model_id"] {
        if let v = line[field] as? String { let k = Agy.modelKey(v); if !k.isEmpty { model = k; break } }
    }
    if model.isEmpty, line["source"] as? String != "MODEL", let content = line["content"] as? String,
       content.contains("Model Selection"), let picked = Agy.selectedModel(content) {
        model = picked
    }
    if model.isEmpty { model = state.model.isEmpty ? "agy" : state.model } else { state.model = model }

    var split: TokenSplit?
    let sources = ([line["usage"] as? [String: Any]].compactMap { $0 }) + [line]
    for src in sources {
        if src["prompt_token_count"] != nil || src["candidates_token_count"] != nil {
            guard let prompt = agyCount(src["prompt_token_count"]), let cached = agyCount(src["cached_content_token_count"]),
                  let cand = agyCount(src["candidates_token_count"]), let thoughts = agyCount(src["thoughts_token_count"]),
                  cached <= prompt else { return LineYield() }
            split = TokenSplit(input: prompt - cached, output: cand + thoughts, cacheRead: cached)
            break
        }
        if ["input_tokens", "output_tokens", "cache_read_tokens", "cache_write_tokens"].contains(where: { src[$0] != nil }) {
            guard let input = agyCount(src["input_tokens"]), let output = agyCount(src["output_tokens"]),
                  let read = agyCount(src["cache_read_tokens"]), let write = agyCount(src["cache_write_tokens"]) else { return LineYield() }
            split = TokenSplit(input: input, cacheWrite: write, output: output, cacheRead: read)
            break
        }
    }
    guard let split, split.heat > 0 || split.cacheRead > 0,
          let ts = parseTimestamp(line["created_at"]) ?? parseTimestamp(line["timestamp"]) else { return LineYield() }
    // step_index is unique per transcript; a step rewritten in place keeps its largest revision.
    var key: String?
    if let step = line["step_index"], !(step is NSNull), let n = agyCount(step) { key = "\(session):\(n)" }
    return LineYield(points: [UsagePoint(ts: ts, split: split, model: model, session: session, key: key)])
}

extension Collector {
    /// Antigravity: every conversation's transcript touched in the last day.
    /// The transcripts sit under a hidden folder, so they are addressed
    /// directly instead of through the hidden-skipping walk.
    func collectAgy(_ cfg: CollectorConfig, now: Double, seen: inout Set<String>) -> AgentStats {
        let root = cfg.agyHome.appendingPathComponent("brain")
        let fm = FileManager.default
        var byKey: [String: UsagePoint] = [:]
        var loose: [UsagePoint] = []
        var newest: Double = 0
        let needles = [Data("_tokens".utf8), Data("token_count".utf8), Data("Model Selection".utf8), Data("\"model".utf8)]
        for id in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] {
            let path = root.appendingPathComponent(id).appendingPathComponent(Agy.transcriptTail).path
            guard let attrs = try? fm.attributesOfItem(atPath: path), attrs[.type] as? FileAttributeType == .typeRegular,
                  let m = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 else { continue }
            newest = max(newest, m * 1000)
            guard m * 1000 >= now - dayMs else { continue }
            seen.insert(path)
            guard let r = scanner.scan(path: path, needles: needles, extract: agyExtract, now: now, session: id) else { continue }
            for p in r.points {
                guard let k = p.key else { loose.append(p); continue }
                if let held = byKey[k], held.split.heat + held.split.cacheRead >= p.split.heat + p.split.cacheRead { continue }
                byKey[k] = p
            }
        }
        var agy = aggregate(.agy, points: Array(byKey.values) + loose, cfg: cfg, now: now)
        agy.lastUseMs = newest
        // A transcript, not just the folder: older builds fill brain/ without writing one.
        agy.present = newest > 0
        return agy
    }
}
