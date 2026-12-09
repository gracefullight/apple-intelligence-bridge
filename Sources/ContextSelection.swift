import Foundation
import FoundationModels

// --max-context-tokens: fit a request that is over the token budget into one
// model call. Nothing is summarised or rewritten; text is either sent as the
// client wrote it or left out, in this order of preference:
//
//   1. the question: the last part of the last message;
//   2. the user's instructions: system messages, the user's own files inside a
//      client's system prompt, and the parts in front of the question;
//   3. everything else (earlier turns, and what did not fit under 2), cut into
//      pieces and ranked by how many of the question's words they share.
//
// A client's own system prompt (tool descriptions and the like) is replaced
// by one fixed sentence. The session's instructions otherwise hold the user's
// text only; the bridge's own remark goes in front of the question.

/// Sent in place of a client's own system prompt.
private let clientPromptStandIn = "You are a helpful assistant. No tools are available here, so answer directly in plain text."

/// Tells the model that it is not looking at the whole conversation. It goes
/// in front of the question and not into the instructions, where it competed
/// with the user's own: a captured Qwen Code request was answered in the
/// user's language, as their memory file asks, in 2 of 6 tries with a note
/// after the user's instructions and in 12 of 12 with this one.
private let partialContextNote = "[Note: parts of this conversation and its attached text were left out to fit. If something you are asked for was in a part that is missing, say that you cannot find it rather than guessing.]"

/// Measured on macOS 27.2: a session's input is the token count of its
/// instructions plus that of its prompt plus this much framing, and empty
/// instructions already count as `emptyInstructionTokens`.
private let framingTokens = 8
private let emptyInstructionTokens = 46

/// Most the user's instructions may take before the rest competes on relevance.
private let instructionTokenCeiling = 1_100

/// A system message estimated above this is taken for a client's own prompt.
private let clientPromptTokenFloor = 2_000

/// Pieces are cut at paragraph, line and sentence ends, up to this size
/// (about 100 tokens of English or 90 of Korean).
private let pieceByteLimit = 480

/// What --max-context-tokens kept and left out of one request.
struct SelectionReport: Sendable {
    var budget: Int
    var inputTokens: Int
    var sentTokens: Int
    var keptPieces: Int
    var droppedPieces: Int
    var replacedSystemPrompts: Int
    var milliseconds: Int

    var headerValue: String {
        "budget=\(budget); input_tokens=\(inputTokens); sent_tokens=\(sentTokens); dropped_tokens=\(inputTokens - sentTokens); "
            + "kept_pieces=\(keptPieces); dropped_pieces=\(droppedPieces); replaced_system_prompts=\(replacedSystemPrompts); selection_ms=\(milliseconds)"
    }
}

/// One stretch of the request that is kept or dropped as a whole.
private struct Source {
    enum Place {
        case system
        case history(role: String, recency: Double)
        case leadingPart
    }
    var place: Place
    var text: String
    var pieces: Range<Int> = 0..<0
    /// A system message of the user's own, said again after the question.
    var isRepeated = false
}

private struct Piece {
    var source: Int
    var range: Range<String.Index>
    var bytes: Int
    var termCount = 0
    var relevance = 0.0
    var kept = false
}

@available(macOS 26.4, *)
func selectContext(_ conversation: Conversation, budget: Int) async throws -> (instructions: String?, prompt: String, report: SelectionReport?) {
    let started = ContinuousClock.now
    let plain = try buildPrompt(conversation, config: BridgeConfig())
    let plainBytes = (plain.instructions?.utf8.count ?? 0) + plain.prompt.utf8.count
    // A token is at least one byte long, so this request cannot be over budget.
    if plainBytes + emptyInstructionTokens + framingTokens <= budget { return (plain.instructions, plain.prompt, nil) }

    let model = SystemLanguageModel.default
    // Nothing can be counted without the model; the runner reports why.
    guard case .available = model.availability else { return (plain.instructions, plain.prompt, nil) }
    let inputTokens = try await model.tokenCount(for: Instructions(plain.instructions ?? ""))
        + model.tokenCount(for: plain.prompt) + framingTokens
    if inputTokens <= budget { return (plain.instructions, plain.prompt, nil) }

    // Counting costs about 50 ms a call however long the text, so pieces are
    // sized from this request's own tokens-per-byte and only the assembled
    // result is counted again.
    let tokensPerByte = Double(inputTokens) / Double(plainBytes)
    func estimate(_ bytes: Int) -> Int { Int((Double(bytes) * tokensPerByte).rounded(.up)) + 1 }

    let questionIndex = conversation.finalParts.lastIndex { !$0.isEmpty } ?? 0
    let question = conversation.finalParts[questionIndex]
    let lastRole = conversation.turns[conversation.turns.count - 1].role

    /// Native UTF-8 storage, so that the byte scans below are not bridged.
    func source(_ place: Source.Place, _ text: some StringProtocol) -> Source {
        var text = String(text)
        text.makeContiguousUTF8()
        return Source(place: place, text: text)
    }
    var sources: [Source] = []
    var ownSystemMessages = Set<Int>()
    var replacedSystemPrompts = 0
    for text in conversation.systemParts {
        if estimate(text.utf8.count) <= clientPromptTokenFloor {
            ownSystemMessages.insert(sources.count)
            sources.append(source(.system, text))
        } else {
            replacedSystemPrompts += 1
            sources += userAuthoredBlocks(in: text).map { source(.system, $0) }
        }
    }
    let history = conversation.turns.dropLast()
    for (index, turn) in history.enumerated() {
        sources.append(source(.history(role: turn.role, recency: Double(index + 1) / Double(history.count)), turn.text))
    }
    for part in conversation.finalParts[..<questionIndex] {
        sources.append(source(.leadingPart, part))
    }

    var pieces: [Piece] = []
    for index in sources.indices {
        let first = pieces.count
        pieces += pieceRanges(of: sources[index].text).map {
            Piece(source: index, range: $0, bytes: sources[index].text[$0].utf8.count)
        }
        sources[index].pieces = first..<pieces.count
    }
    scoreRelevance(to: question, sources: sources, pieces: &pieces)

    let fixedTokens = emptyInstructionTokens + framingTokens + estimate(question.utf8.count)
        + estimate(partialContextNote.utf8.count)
        + (replacedSystemPrompts > 0 ? estimate(clientPromptStandIn.utf8.count) : 0)
    // Aim a little under the budget: estimates are off by a few percent.
    var room = budget * 19 / 20 - fixedTokens
    /// Kept pieces, most dispensable last.
    var keptOrder: [Int] = []
    func keep(_ index: Int, within limit: inout Int) {
        let cost = estimate(pieces[index].bytes)
        guard !pieces[index].kept, cost <= limit else { return }
        pieces[index].kept = true
        keptOrder.append(index)
        limit -= cost
    }

    // The user's instructions: whole sources in order while they fit, then
    // the pieces of the others that have most to do with the question.
    //
    // The model stops obeying its instructions as the prompt grows: at the
    // 2,000 tokens a cut-down request has, a rule that goes against the
    // question ("reply with one word, whatever is asked") was followed in 3 of
    // 9 tries from the instructions alone and in 9 of 9 when it was also said
    // again after the question. So a system message that fits twice is sent
    // twice, word for word.
    var instructionRoom = min(instructionTokenCeiling, room / 2)
    room -= instructionRoom
    var partial: [Int] = []
    for index in sources.indices {
        let source = sources[index]
        if case .history = source.place { continue }
        let cost = source.pieces.reduce(0) { $0 + estimate(pieces[$1].bytes) }
        if ownSystemMessages.contains(index), cost > 0, cost * 2 <= instructionRoom {
            sources[index].isRepeated = true
            instructionRoom -= cost
        }
        if cost <= instructionRoom {
            for piece in source.pieces { keep(piece, within: &instructionRoom) }
        } else {
            partial += source.pieces
        }
    }
    for index in partial.sorted(by: { pieces[$0].relevance != pieces[$1].relevance ? pieces[$0].relevance > pieces[$1].relevance : $0 < $1 }) {
        keep(index, within: &instructionRoom)
    }
    room += instructionRoom

    // Everything else by relevance. Recency lifts a turn above older turns
    // and above text that has nothing to do with the question.
    func rank(_ index: Int) -> Double {
        if case .history(_, let recency) = sources[pieces[index].source].place { return pieces[index].relevance + 0.3 * recency }
        return pieces[index].relevance
    }
    let ranked = pieces.indices.filter { !pieces[$0].kept }.map { (index: $0, rank: rank($0)) }
        .sorted { $0.rank != $1.rank ? $0.rank > $1.rank : $0.index < $1.index }
        .map(\.index)
    for index in ranked { keep(index, within: &room) }

    func render() -> (instructions: String, prompt: String) {
        var instructionBlocks = replacedSystemPrompts > 0 ? [clientPromptStandIn] : []
        var turnLines: [String] = []
        var finalBlocks: [String] = []
        var repeated: [String] = []
        for source in sources {
            guard let text = keptText(of: source, pieces: pieces) else { continue }
            switch source.place {
            case .system:
                instructionBlocks.append(text)
                if source.isRepeated && pieces[source.pieces].allSatisfy(\.kept) { repeated.append(text) }
            case .history(let role, _): turnLines.append("\(role == "assistant" ? "Assistant" : "User"): \(text)")
            case .leadingPart: finalBlocks.append(text)
            }
        }
        finalBlocks += [partialContextNote, question]
        let instructions = instructionBlocks.joined(separator: "\n\n")
        let final = ([finalBlocks.joined(separator: "\n")] + repeated).joined(separator: "\n\n")
        if turnLines.isEmpty && lastRole == "user" { return (instructions, final) }
        turnLines.append("\(lastRole == "assistant" ? "Assistant" : "User"): \(final)")
        return (instructions, turnLines.joined(separator: "\n\n") + "\n\nReply to the last user message as the assistant.")
    }

    var result = render()
    var sentTokens = 0
    var topUps = 1
    while true {
        sentTokens = try await model.tokenCount(for: Instructions(result.instructions))
            + model.tokenCount(for: result.prompt) + framingTokens
        if sentTokens > budget {
            guard !keptOrder.isEmpty else {
                throw APIError(
                    status: 400, type: "invalid_request_error", code: "context_length_exceeded",
                    message: "The last part of the final message does not fit the --max-context-tokens budget on its own (\(sentTokens) tokens with the bridge's note, budget \(budget))."
                )
            }
            var excess = (sentTokens - budget) * 23 / 20
            repeat {
                let index = keptOrder.removeLast()
                pieces[index].kept = false
                excess -= estimate(pieces[index].bytes)
            } while excess > 0 && !keptOrder.isEmpty
        } else if topUps > 0 && sentTokens < budget * 9 / 10 {
            topUps -= 1
            var spare = (budget - sentTokens) * 9 / 10
            let before = keptOrder.count
            for index in ranked { keep(index, within: &spare) }
            if keptOrder.count == before { break }
        } else {
            break
        }
        result = render()
    }

    let elapsed = ContinuousClock.now - started
    let report = SelectionReport(
        budget: budget, inputTokens: inputTokens, sentTokens: sentTokens,
        keptPieces: keptOrder.count + 1, droppedPieces: pieces.count - keptOrder.count,
        replacedSystemPrompts: replacedSystemPrompts,
        milliseconds: Int(elapsed.components.seconds) * 1000 + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
    )
    logNotice(
        "--max-context-tokens: sent \(report.sentTokens) of \(report.inputTokens) tokens (budget \(budget)): kept \(report.keptPieces) pieces, the question included; "
            + "dropped \(report.droppedPieces) pieces (\(report.inputTokens - report.sentTokens) tokens)"
            + (replacedSystemPrompts > 0 ? "; replaced \(replacedSystemPrompts) client system prompt(s) with a fixed sentence" : "")
            + "; selection took \(report.milliseconds) ms"
    )
    return (result.instructions.isEmpty ? nil : result.instructions, result.prompt, report)
}

/// The text a user wrote that a client wraps into its own system prompt:
/// Qwen Code's memory files (QWEN.md and the like), Aside's rules, briefing
/// and memory, and OpenCode2's instruction files (AGENTS.md, CLAUDE.md).
private func userAuthoredBlocks(in text: String) -> [Substring] {
    var blocks: [Substring] = []
    var cursor = text.startIndex
    while let open = text.range(of: "--- Context from: ", range: cursor..<text.endIndex),
          let body = text.range(of: " ---\n", range: open.upperBound..<text.endIndex),
          let close = text.range(of: "--- End of Context from: ", range: body.upperBound..<text.endIndex) {
        blocks.append(text[body.upperBound..<close.lowerBound])
        cursor = close.upperBound
    }
    if let open = text.range(of: "<contexts>"), let close = text.range(of: "</contexts>", range: open.upperBound..<text.endIndex) {
        blocks.append(text[open.upperBound..<close.lowerBound])
    }
    // OpenCode2 puts each file under a line "Instructions from: <path>", a
    // blank line between two files, and its date line after the last one.
    let fileHeader = "Instructions from: "
    cursor = text.startIndex
    while let open = text.range(of: fileHeader, range: cursor..<text.endIndex) {
        cursor = open.upperBound
        guard open.lowerBound == text.startIndex || text[text.index(before: open.lowerBound)].isNewline,
              let path = text.range(of: "\n", range: open.upperBound..<text.endIndex)
        else { continue }
        let rest = path.upperBound..<text.endIndex
        let end = [text.range(of: "\n\n" + fileHeader, range: rest), text.range(of: "\n\nToday's date: ", range: rest)]
            .compactMap { $0?.lowerBound }.min() ?? text.endIndex
        blocks.append(text[path.upperBound..<end])
        cursor = end
    }
    return blocks.sorted { $0.startIndex < $1.startIndex }
}

/// The kept pieces of a source exactly as they were written: the whole text
/// when nothing was dropped, otherwise each unbroken run of kept pieces.
private func keptText(of source: Source, pieces: [Piece]) -> String? {
    let own = pieces[source.pieces]
    guard own.contains(where: \.kept) else { return nil }
    if own.allSatisfy(\.kept) { return source.text }
    var runs: [Substring] = []
    var run: Range<String.Index>?
    for piece in own {
        if piece.kept {
            run = (run?.lowerBound ?? piece.range.lowerBound)..<piece.range.upperBound
        } else if let finished = run {
            runs.append(source.text[finished])
            run = nil
        }
    }
    if let finished = run { runs.append(source.text[finished]) }
    return runs.joined(separator: "\n\n")
}

// MARK: - Cutting text into pieces

/// Cuts `text` into pieces of at most `pieceByteLimit` bytes that end at a
/// paragraph, else a line, else a sentence, else a word. Neighbouring short
/// paragraphs share a piece. Only whitespace falls between two pieces.
private func pieceRanges(of text: String) -> [Range<String.Index>] {
    let bytes = text.utf8
    var atoms: [Range<String.Index>] = []

    func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D }

    /// Adds `range` without its surrounding whitespace.
    func add(_ range: Range<String.Index>) {
        var lower = range.lowerBound
        var upper = range.upperBound
        while lower < upper, isSpace(bytes[lower]) { lower = bytes.index(after: lower) }
        while lower < upper, isSpace(bytes[bytes.index(before: upper)]) { upper = bytes.index(before: upper) }
        if lower < upper { atoms.append(lower..<upper) }
    }

    /// Splits `range` after every byte for which `ends` is true.
    func split(_ range: Range<String.Index>, into body: (Range<String.Index>) -> Void, after ends: (String.Index) -> Bool) {
        var start = range.lowerBound
        var index = range.lowerBound
        while index < range.upperBound {
            let next = bytes.index(after: index)
            if ends(index) {
                body(start..<next)
                start = next
            }
            index = next
        }
        if start < range.upperBound { body(start..<range.upperBound) }
    }

    func fits(_ range: Range<String.Index>) -> Bool { bytes.distance(from: range.lowerBound, to: range.upperBound) <= pieceByteLimit }

    func addWords(_ range: Range<String.Index>) {
        var start = range.lowerBound
        while !fits(start..<range.upperBound) {
            // Cut at the last space inside the limit, else between two characters.
            var cut = bytes.index(start, offsetBy: pieceByteLimit)
            var probe = cut
            while probe > start, !isSpace(bytes[probe]) { probe = bytes.index(before: probe) }
            if probe > start {
                cut = probe
            } else {
                while bytes[cut] & 0xC0 == 0x80 { cut = bytes.index(before: cut) }
            }
            add(start..<cut)
            start = cut
        }
        add(start..<range.upperBound)
    }

    func addSentences(_ range: Range<String.Index>) {
        split(range, into: { fits($0) ? add($0) : addWords($0) }, after: { index in
            let next = bytes.index(after: index)
            let byte = bytes[index]
            // ". " and its kin, or the ideographic full stop U+3002.
            if byte == 0x2E || byte == 0x21 || byte == 0x3F { return next < range.upperBound && isSpace(bytes[next]) }
            return byte == 0x82 && index > range.lowerBound && bytes[bytes.index(before: index)] == 0x80
        })
    }

    func addLines(_ range: Range<String.Index>) {
        split(range, into: { fits($0) ? add($0) : addSentences($0) }, after: { bytes[$0] == 0x0A })
    }

    // Paragraphs end at a blank line.
    var paragraphStart = bytes.startIndex
    var lineStart = bytes.startIndex
    var lineIsBlank = true
    var index = bytes.startIndex
    while index < bytes.endIndex {
        let byte = bytes[index]
        let next = bytes.index(after: index)
        if byte == 0x0A {
            if lineIsBlank {
                let paragraph = paragraphStart..<lineStart
                fits(paragraph) ? add(paragraph) : addLines(paragraph)
                paragraphStart = next
            }
            lineStart = next
            lineIsBlank = true
        } else if !isSpace(byte) {
            lineIsBlank = false
        }
        index = next
    }
    let paragraph = paragraphStart..<bytes.endIndex
    fits(paragraph) ? add(paragraph) : addLines(paragraph)

    var ranges: [Range<String.Index>] = []
    for atom in atoms {
        if let last = ranges.last, fits(last.lowerBound..<atom.upperBound) {
            ranges[ranges.count - 1] = last.lowerBound..<atom.upperBound
        } else {
            ranges.append(atom)
        }
    }
    return ranges
}

// MARK: - Relevance

/// Words that say nothing about what a question is asking for.
private let stopTerms: Set<UInt64> = {
    var terms = Set<UInt64>()
    forEachTerm(in: "the is are was were be been am do does did has have had of to in on at by for with from as and or not no an it its this that these those there here what which who whom whose when where why how you your me my we our they them their he she his her can could would should will shall may might must please tell give show say answer reply respond only just about into than then so if but also any some all") { terms.insert($0) }
    return terms
}()

/// Calls `body` with a hash of every term in `text`: lower-cased words and
/// numbers of two or more characters, the first five letters of longer words
/// (so "passcode" meets "passcodes"), and pairs of neighbouring Hangul, kana
/// or Han characters (so "암호는" meets "암호를" without a dictionary).
private func forEachTerm(in text: some StringProtocol, _ body: (UInt64) -> Void) {
    let seed: UInt64 = 0xcbf2_9ce4_8422_2325
    let prime: UInt64 = 0x0000_0100_0000_01b3
    var word = seed
    var wordLength = 0
    var previousIdeograph: UInt32 = 0
    var ideographRun = 0

    var stem = seed

    func endWord() {
        if wordLength >= 2 { body(word) }
        // Hashed apart from a real five-letter word.
        if wordLength > 5 { body(~stem) }
        word = seed
        wordLength = 0
    }
    func endIdeographs() {
        if ideographRun == 1 { body((seed ^ UInt64(previousIdeograph)) &* prime) }
        ideographRun = 0
    }

    for scalar in text.unicodeScalars {
        var value = scalar.value
        let isIdeograph = (0xAC00...0xD7A3).contains(value) || (0x3040...0x30FF).contains(value)
            || (0x4E00...0x9FFF).contains(value) || (0x3400...0x4DBF).contains(value)
        if isIdeograph {
            endWord()
            if ideographRun > 0 { body((((seed ^ UInt64(previousIdeograph)) &* prime) ^ UInt64(value)) &* prime) }
            previousIdeograph = value
            ideographRun += 1
            continue
        }
        endIdeographs()
        if (0x41...0x5A).contains(value) { value += 0x20 }
        let isWordCharacter = (0x61...0x7A).contains(value) || (0x30...0x39).contains(value)
            || (value > 0x7F && scalar.properties.isAlphabetic)
        guard isWordCharacter else {
            endWord()
            continue
        }
        word = (word ^ UInt64(value)) &* prime
        wordLength += 1
        if wordLength == 5 { stem = word }
    }
    endWord()
    endIdeographs()
}

/// Sets each piece's `relevance` to its BM25 score against `question`, scaled
/// so that the best piece has 1. No model is involved.
private func scoreRelevance(to question: String, sources: [Source], pieces: inout [Piece]) {
    var query = Set<UInt64>()
    forEachTerm(in: question) { query.insert($0) }
    query.subtract(stopTerms)
    guard !query.isEmpty, !pieces.isEmpty else { return }

    var matches: [[UInt64: Int]] = Array(repeating: [:], count: pieces.count)
    var documentFrequency: [UInt64: Int] = [:]
    var totalTerms = 0
    for index in pieces.indices {
        var count = 0
        var found: [UInt64: Int] = [:]
        forEachTerm(in: sources[pieces[index].source].text[pieces[index].range]) { term in
            count += 1
            if query.contains(term) { found[term, default: 0] += 1 }
        }
        pieces[index].termCount = count
        totalTerms += count
        for term in found.keys { documentFrequency[term, default: 0] += 1 }
        matches[index] = found
    }

    let pieceCount = Double(pieces.count)
    let averageLength = max(Double(totalTerms) / pieceCount, 1)
    var best = 0.0
    for index in pieces.indices {
        var score = 0.0
        for (term, frequency) in matches[index] {
            let containing = Double(documentFrequency[term] ?? 0)
            let rarity = log(1 + (pieceCount - containing + 0.5) / (containing + 0.5))
            let count = Double(frequency)
            score += rarity * count * 2.2 / (count + 1.2 * (0.25 + 0.75 * Double(pieces[index].termCount) / averageLength))
        }
        pieces[index].relevance = score
        best = max(best, score)
    }
    if best > 0 {
        for index in pieces.indices { pieces[index].relevance /= best }
    }
}
