import Foundation

// Cue detection: deciding whether a transcript needs the LLM at all. The phrases that mark a
// correction, a list or a formatting command live here, so this is the file to change when a new
// way of saying one of them should reach the LLM.
extension Rules {
    private static let cuePatterns: [(CleanupCue, NSRegularExpression)] = [
        (
            .correction,
            #"\b(scratch that|scrap that|strike that|delete that|cancel that|undo that|take that back|"#
                + #"never ?mind|no,? wait|wait,? no|i mean|i meant|correction|better yet|make that|"#
                + #"change that|on second thought|i misspoke|my bad|let me correct|let me rephrase|rephrase that|"#
                + #"start over|start again|scratch|scrap)\b"#
        ),
        // "sorry" as an interjection ("…on Tuesday, sorry, Thursday", "tuesday sorry wednesday"),
        // not an apology ("I'm sorry about the mix-up", "…, sorry for the delay", "sorry I missed it").
        (
            .correction,
            #"\bsorry\b(?<!\b(?:i['’]m|im|am|so|very|really|truly|terribly|was|be|feel|felt)\ssorry)"#
                + #"(?!\s+(?:about|for|to|that|i|i['’]m|i['’]ve|i['’]ll|we|you|but|if|it)\b)"#
        ),
        // "actually" revising what came before ("…for four, actually make it six", "…pizza actually
        // drop the olives"), not stressing a verb ("I actually really enjoyed it", "that actually
        // makes sense", "we haven't actually tested it"). Set off by a comma it still counts.
        (.correction, #"\bactually\b(?:(?=,)|(?<!\b(?:"# + emphaticActuallyBefore + #")\sactually))"#),
        // Narrower forms of words that are usually ordinary text: "…, or rather Wednesday",
        // "…, and make it 4", "…Kestrel instead.", "the parser, no, the lexer", "forty, let's say fifty".
        (
            .correction,
            #"(?:\bor|[,;])\s+rather\b|[,.;!?]\s+(?:and\s+)?make it\b|\binstead(?=\s*[.,;!?]|\s*$)|[,;]\s+no,\s|[,;]\s+let'?s say\b"#
        ),
        // A false start that breaks off after "the" or a possessive: "Can we push the, I'd like…".
        (.correction, #"\b(?:the|my|our|your|their),\s"#),
        // A false start the transcriber trails off: "I did just do... With the last prompt".
        (.correction, #"(?:\.\.\.|…)\s+\S"#),
        // An addition after a pause: "…. Oh, and also drinks", "…, wait, add oranges", "…. Oh, and a
        // whiteboard". It needs the "oh" or "wait" that marks an afterthought, so an ordinary next
        // step ("Update the schema, and add an index.", "We shipped the fix. Add a test.") doesn't count.
        (
            .correction,
            #"[,.;!?]\s+(?:(?:oh|ok(?:ay)?|wait|actually|so)[,.]?\s+)*(?:oh|ok(?:ay)?|wait|actually)[,.]?\s+"#
                + #"(?:and also|and add|add)\b|[.!?]\s+oh,?\s+and\b"#
        ),
        // A short corrective fragment that ends the dictation: "The bug is in the parser. No, the lexer."
        (.correction, #"[.!?]\s+no,\s+(?:\S+\s+){0,3}\S+\s*$"#),
        (.correction, #"(?:^|[,.;!?]\s*)(?:oh,? )?wait[,.!]"#),
        // "first … second" as list markers, not "the first thing… wait a second". "the following"
        // as a list intro, not "the following Tuesday".
        (
            .list,
            #"\b((?<!\b(?:the|a|an|at|this|that|my|your|our|his|her|their|its)\s)first(ly)?\b.*"#
                + #"\b(?<!\b(?:the|a|an|this|that|my|your|our|his|her|their|its|one|per|every)\s)second(ly)?|"#
                + #"number one\b.*\bnumber two|bullet( point)?s?|numbered list|bulleted list|to-?do list|"#
                + #"the following(?!\s+(?:"# + followingTimeUnits + #")\b)|next item|item one)\b"#
        ),
        (.list, #"(^|\s)(one|1)[,.:)]\s.*\s(two|2)[,.:)]\s"#),
        // "grocery list", "three other things to get", "things to remember" followed by what's on it.
        // Only mentioning one ("Did you see the grocery list?", "a couple of things to do today") doesn't count.
        (.list, #"\b(?:"# + listKinds + #"\s+list|"# + countedThings + "|" + thingsToDo + #")\b"# + severalItemsAfter),
        // The same opening a dictation the transcriber left unpunctuated: "grocery list eggs milk and bread".
        (
            .list,
            #"^\s*(?:my\s+|our\s+|the\s+)?(?:"# + listKinds + #"\s+list|"# + thingsToDo + #")\s+(?!(?:"#
                + notAnItem + #")\b)(?:[\p{L}\p{N}'’-]+\s+){2,}[\p{L}\p{N}'’-]+\s*$"#
        ),
        // Points named one by one: "One thing is … Another thing is …", "thing one, thing two".
        (
            .list,
            #"\b(?:one thing|the first thing|first thing is)\b.*\b(?:second|third|another|other|next|last) thing\b"#
                + #"|\bthing one\b.*\bthing (?:two|too|to)\b"#
        ),
        // Fillers, not questions or idioms: "Do you know when…", "As you know", "I'll let you know",
        // "what sort of timeline", "just like we discussed", "it's like a cache", "he was like a mentor".
        (
            .filler,
            #"\b(?<!\b(?:"# + literalYouKnowBefore + #")\s)you know\b"#
                + #"|\b(?<!\b(?:what|which|this|that|these|those|some|any|the|every|no|same|whatever|all)\s)sort of\b"#
                + #"|\b(?:was|were|is|it's|just),? like,? (?!(?:"# + comparedAfterLike + #")\b)\b"#
                + #"|\b(?:and|so|but|um|uh),? like,? \b|, like,"#
                // "if there's like an easier way", "Are there like limits"
                + #"|\b(?:there['’]s|(?:are|is)\s+there),?\s+like,?\s+"#
        ),
        (.formatting, commandPattern(layoutCommands)),
        (.formatting, greetingWithSignOff),
    ].map { cue, pattern in (cue, try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])) }

    /// Words that, right before "actually", make it stress what follows rather than revise what came before.
    private static let emphaticActuallyBefore = [
        "i", "we", "you", "they", "he", "she", "it", "that", "this", "which", "who", "is", "are", "was",
        "were", "am", "be", "been", "do", "does", "did", "have", "has", "had", "will", "would", "could",
        "should", "can", "might", "may", "must", "not", "never", "really", "don't", "doesn't", "didn't",
        "haven't", "hasn't", "hadn't", "won't", "wouldn't", "couldn't", "shouldn't", "can't", "isn't",
        "aren't", "wasn't", "weren't", "i'm", "we're", "you're", "they're", "it's", "that's", "he's", "she's",
        "i've", "we've", "you've", "they've", "i'd", "we'd", "i'll", "we'll", "they'll",
    ].map { $0.replacingOccurrences(of: "'", with: "['’]") }.joined(separator: "|")

    /// Words before "you know" that make it a question or a phrase rather than a filler.
    private static let literalYouKnowBefore = [
        "do", "does", "did", "don't", "doesn't", "didn't", "as", "if", "let", "would", "could", "can",
        "will", "should", "whether", "might", "may", "before", "unless",
    ].map { $0.replacingOccurrences(of: "'", with: "['’]") }.joined(separator: "|")

    /// Words after "was like", "it's like", "just like" that make it a comparison, not a filler.
    private static let comparedAfterLike =
        "a|an|the|we|you|i|he|she|they|it|this|that|these|those|my|your|our|his|her|their|him|them|me|us|"
        + "what|when|how"

    /// "the following Tuesday" is a time, not the start of a list.
    private static let followingTimeUnits =
        "monday|tuesday|wednesday|thursday|friday|saturday|sunday|day|days|week|weeks|weekend|morning|"
        + "afternoon|evening|night|month|months|year|years|quarter|sprint|season|semester|spring|summer|fall|"
        + "autumn|winter|time|year's"

    private static let listKinds = "(?:grocery|groceries|shopping|packing|to-?do|errands?|reading|wish|guest|check)"

    /// "a couple of things", "three other things".
    private static let countedThings =
        #"(?:couple(?:\s+of)?|few|two|three|four|five|six|seven|eight|nine|ten|\d+)\s+"#
        + #"(?:(?:other|more|quick|main|big|small|new|different|key)\s+)?things"#

    /// "things to get", "things we need to buy".
    private static let thingsToDo =
        #"things\s+(?:(?:that\s+)?(?:i|we|you)\s+(?:need|have|want)\s+)?to\s+"#
        + "(?:get|buy|do|cover|remember|check|pack|bring|fix|finish|discuss)"

    /// Two or more items or sentences after a list intro. ", and" separates only once.
    private static let severalItemsAfter =
        #"(?=(?:.*?(?:[,;:.?!](?:\s+and\b)?+|\band\b)\s+(?=\S)){2})"#

    /// What follows "grocery list" when the sentence is about the list rather than giving it.
    private static let notAnItem =
        "is|was|are|were|has|had|isn['’]t|wasn['’]t|for|from|in|on|at|and|that|this|today|tonight|tomorrow|"
        + "before|after|when|if|with|app|needs|about"

    /// A message with both a named greeting and a signed closing ("Hi Sarah, … Best, Sam"), which the
    /// cleanup prompt lays out like a letter. The signature is capitalized, unlike in "Thanks again!".
    private static let greetingWithSignOff =
        #"^\s*(?:hi|hey|hello|dear|good\s+(?:morning|afternoon|evening))\s+"#
        + #"(?:(?!I\b)(?-i:\p{Lu})[\p{L}'’-]+|(?:[\p{L}'’.-]+\s+){0,2}[\p{L}'’-]+[,.!:])"#
        + #".*[,.!?]\s+(?:best(?:\s+(?:regards|wishes))?|thanks|thank you|many thanks|cheers|"#
        + #"(?:(?:kind|warm)\s+)?regards|sincerely|yours)[,.]?\s+"#
        + #"(?-i:\p{Lu})[\p{L}'’-]+(?:\s+(?-i:\p{Lu})[\p{L}.'’-]*){0,2}[.!]?\s*$"#

    /// True for a dictation long enough to read as a wall of text: at least three sentences and
    /// 30 words. Shorter ones read fine as a single paragraph and stay on the fast path.
    static func needsParagraphs(_ text: String) -> Bool {
        let words = Words.split(text)
        guard words.count >= 30 else { return false }
        // The last word closes a sentence whether or not the transcriber gave it a period.
        return words.dropLast().filter(endsSentence).count + 1 >= 3
    }

    /// Spoken layout commands the cleanup prompt turns into line breaks or casing.
    static let layoutCommands = ["new line", "newline", "next line", "new paragraph", "all caps"]

    /// Punctuation said by name ("Hello comma Sam"), which the cleanup prompt turns into the symbol.
    static let punctuationCommands = [
        "comma", "period", "full stop", "colon", "semicolon", "question mark", "exclamation point",
        "exclamation mark", "em dash", "open quote", "close quote", "end quote", "open paren",
        "open parenthesis", "close paren", "close parenthesis",
    ]

    /// Spoken list markers the cleanup prompt turns into "- " bullets.
    static let listCommands = ["bullet point", "bullet points"]

    /// A pattern that matches any of `commands` as whole words, however the words inside a
    /// command are spaced.
    static func commandPattern(_ commands: [String]) -> String {
        let names = commands.sorted { $0.count > $1.count }
            .map { NSRegularExpression.escapedPattern(for: $0).replacingOccurrences(of: " ", with: #"\s+"#) }
        return #"\b(?:"# + names.joined(separator: "|") + #")\b"#
    }

    private static let punctuationName = try! NSRegularExpression(
        pattern: commandPattern(punctuationCommands), options: [.caseInsensitive]
    )

    // The names are ordinary nouns too. Said as a command, one follows a word of the sentence;
    // talked about, it follows an article or possessive ("the comma in that sentence", "a question
    // mark over the date"), names a kind ("the Oxford comma") or is part of a compound
    // ("comma-separated", "a period of time", "colon cancer").
    private static let literalBefore: Set<String> = [
        "the", "a", "an", "this", "that", "these", "those", "my", "your", "our", "his", "its", "their",
        "each", "every", "any", "no", "another", "extra", "missing", "oxford", "serial", "trial", "grace",
        "waiting", "time", "same",
    ]
    private static let literalAfter: Set<String> = ["of", "splice", "splices", "cancer", "key"]

    /// True when the transcript says a punctuation mark as a command rather than talking about it.
    static func dictatesPunctuation(_ text: String) -> Bool {
        let range = NSRange(text.startIndex..., in: text)
        return punctuationName.matches(in: text, range: range).contains { match in
            guard let name = Range(match.range, in: text) else { return false }
            if text[..<name.lowerBound].last == "-" { return false }
            if let next = text[name.upperBound...].first, "-'’".contains(next) { return false }
            guard let previous = Words.split(String(text[..<name.lowerBound])).last,
                !literalBefore.contains(previous.lower)
            else { return false }
            if let following = Words.split(String(text[name.upperBound...])).first,
                literalAfter.contains(following.lower)
            {
                return false
            }
            return true
        }
    }

    /// Filler cues are skipped when the speaker keeps their fillers: there is nothing to clean up.
    static func detectCues(_ text: String, removeFillers: Bool = true) -> Set<CleanupCue> {
        let range = NSRange(text.startIndex..., in: text)
        var cues: Set<CleanupCue> = []
        for (cue, regex) in cuePatterns where removeFillers || cue != .filler {
            // A revision needs something before it to revise, so a cue that opens the dictation
            // ("Never mind the noise, the call went fine", "Actually, it went well") doesn't count.
            let counts = regex.matches(in: text, range: range).contains { match in
                cue != .correction || hasWords(before: match.range, in: text)
            }
            if counts { cues.insert(cue) }
        }
        if retractsSomethingSaid(text) { cues.insert(.correction) }
        if dictatesPunctuation(text) || needsParagraphs(text) { cues.insert(.formatting) }
        return cues
    }

    // A removal, narrowing or swap after a pause: "…, skip the butter", "…. Not Jordan.", "…, just
    // marketing", "…. Take the phone case off.", "…. Forget what I said about the engineers.",
    // "…. Swap mobile for cost." It only counts when it names something already said, so "I want
    // pizza, not wings", "skip the intro" at the start and "we decided to drop it" stay on the
    // fast path. Group 1 is the first word of what it names.
    private enum RetractionKind {
        /// A verb that only ever removes: "forget the projector", "delete the last one".
        case removal
        /// "drop", which also means putting something down: "Drop it in Slack."
        case placement
        /// A word that narrows as often as it removes: "not", "just", "only", "without", "except",
        /// "minus", "exclude". It takes back something named ("…, just marketing") or an ordinal
        /// ("not the last one"), but a bare "that" or "one" after it is ordinary prose
        /// ("…. Without that, we're stuck", "…. Just one quick question", "…, not this week").
        case qualifier
    }

    private static let objectWord = #"\s+(?:(?:the|a|an|my|our|your)\s+)?([\p{L}\p{N}][\p{L}\p{N}'-]*)"#

    private static let retractions: [(RetractionKind, NSRegularExpression)] = [
        (
            .removal,
            #"(?:skip|forget|ignore|disregard|remove|delete|cut|lose|strike|cross off|cross out|nix|take out|take off|"#
                + #"leave out|leave off)"# + objectWord
        ),
        (.placement, #"drop"# + objectWord),
        (.qualifier, #"(?:minus|without|except|exclude|not|just|only)"# + objectWord),
        (
            .removal,
            #"(?:take|leave|cross|strike|knock)\s+(?:(?:the|a|an|my|our|your|that)\s+)?([\p{L}\p{N}][\p{L}\p{N}'-]*)"#
                + #"(?:\s+[\p{L}\p{N}'-]+){0,2}\s+(?:off|out)\b"#
        ),
        (
            .removal,
            #"(?:forget|ignore|disregard|scratch|never mind)\s+(?:what|everything|the part|the bit)\s+I\s+said\s+"#
                + #"about"# + objectWord
        ),
        (
            .removal,
            #"(?:swap|switch|replace|change|trade)\s+(?:out\s+)?(?:(?:the|a|an|my|our|your)\s+)?"#
                + #"([\p{L}\p{N}][\p{L}\p{N}'-]*)(?:\s+[\p{L}\p{N}'-]+){0,2}\s+(?:for|with|to)\b"#
        ),
    ].map { kind, verb in
        let regex = try! NSRegularExpression(
            pattern: #"[,.;!?]\s+(?:(?:oh|ok(?:ay)?|wait|actually|and|so|no|hmm|but|also|um|uh)[,.]?\s+)*"# + verb,
            options: [.caseInsensitive]
        )
        return (kind, regex)
    }

    /// Words that point back without repeating what they point at ("delete the last one", "forget that").
    private static let pointers: Set<String> = [
        "last", "first", "second", "third", "other", "one", "two", "both", "latter", "former", "rest",
        "it", "that", "this", "those", "these", "them",
    ]

    /// Pointers too common in ordinary prose to mean a take-back after a narrowing word.
    private static let barePointers: Set<String> = ["it", "that", "this", "those", "these", "them", "one", "two"]

    /// Pronoun pointers, which are never "something said" in their own right.
    private static let pronounPointers: Set<String> = ["it", "that", "this", "those", "these", "them"]

    /// Function words too generic to count as a previously named item in a retraction
    /// (", just to clarify" after "prompt to you" is not taking back "to").
    private static let retractionStopwords: Set<String> = [
        "to", "in", "of", "for", "on", "at", "by", "with", "from", "into", "about", "as", "if", "or",
        "and", "but", "so", "be", "am", "is", "are", "was", "were", "been", "do", "does", "did", "have",
        "has", "had", "can", "could", "will", "would", "shall", "should", "may", "might", "must", "get",
        "got", "make", "made", "go", "going", "know", "think", "want", "need", "see", "say", "said",
        "just", "very", "really", "also", "still", "even", "only", "more", "most", "some", "any", "all",
        "no", "not", "yes", "well", "now", "then", "here", "there", "when", "where", "why", "how", "what",
        "who", "which", "i", "me", "my", "we", "us", "our", "you", "your", "he", "him", "his", "she",
        "her", "they", "their", "a", "an", "the",
    ]

    /// "Drop it in Slack", "drop them at the front desk": putting something down, not removing it.
    private static let placementAfter = try! NSRegularExpression(
        pattern: #"^\s+(?:in|into|on|onto|at|by|over|here|there)\b"#, options: [.caseInsensitive]
    )

    static func retractsSomethingSaid(_ text: String) -> Bool {
        let range = NSRange(text.startIndex..., in: text)
        return retractions.contains { kind, regex in
            regex.matches(in: text, range: range).contains { match in
                guard let whole = Range(match.range, in: text), let object = Range(match.range(at: 1), in: text)
                else { return false }
                let word = stem(text[object])
                if pointers.contains(word) {
                    switch kind {
                    case .removal:
                        return true
                    case .placement:
                        let rest = String(text[object.upperBound...])
                        let placed = placementAfter.firstMatch(in: rest, range: NSRange(rest.startIndex..., in: rest))
                        return !(pronounPointers.contains(word) && placed != nil)
                    case .qualifier:
                        if !barePointers.contains(word) { return true }
                        if pronounPointers.contains(word) { return false }
                    }
                }
                if kind == .qualifier, retractionStopwords.contains(word) { return false }
                return Words.split(String(text[..<whole.lowerBound])).contains { stem($0.core) == word }
            }
        }
    }

    // "…, thing one, thing two. Scratch that, not thing too.": the transcriber hears the number as
    // its sound-alike, and the LLM then can't tell which item is meant. Group 1 is the item's
    // name, group 2 the misheard number. It has to close the clause, so "no plan to change it" is
    // left alone.
    private static let misheardItemNumber = try! NSRegularExpression(
        pattern: #"\b(?:not|no|without|minus|except|scratch|scrap|skip|drop|remove|delete|forget|strike|cut|lose|"#
            + #"(?:take|leave|cross)(?:\s+(?:out|off))?)\s+(?:the\s+)?([\p{L}\p{N}'’-]+)\s+(to|too|for|won|ate)"#
            + #"(?=\s*(?:[.,;:!?]|$)|\s+(?:off|out)\b)"#,
        options: [.caseInsensitive]
    )

    private static let soundAlikes: [String: [String]] = [
        "to": ["two", "2"], "too": ["two", "2"], "for": ["four", "4"], "won": ["one", "1"], "ate": ["eight", "8"],
    ]

    /// Spells a misheard item number in a take-back the way the item was said earlier. Changes
    /// nothing unless that item ("thing two") really came before.
    static func restoringMisheardItemNumbers(_ text: String) -> String {
        var result = text
        // Back to front, so a replacement doesn't shift the matches still to come.
        for match in misheardItemNumber.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let name = Range(match.range(at: 1), in: text), let number = Range(match.range(at: 2), in: text),
                let spoken = soundAlikes[text[number].lowercased()]
            else { continue }
            let before = Words.split(String(text[..<name.lowerBound]))
            let item = zip(before, before.dropFirst()).first { word, next in
                word.lower == text[name].lowercased() && word.trailing.isEmpty && spoken.contains(next.lower)
            }
            guard let item, let target = Range(match.range(at: 2), in: result) else { continue }
            result.replaceSubrange(target, with: item.1.core)
        }
        return result
    }

    /// Lowercased, without a plural "s", so "eggs" matches "egg".
    private static func stem<S: StringProtocol>(_ word: S) -> String {
        var lowered = word.lowercased()
        if lowered.count > 3, lowered.hasSuffix("s") { lowered.removeLast() }
        return lowered
    }

    private static func hasWords(before range: NSRange, in text: String) -> Bool {
        guard let lower = Range(range, in: text)?.lowerBound else { return false }
        return text[..<lower].contains { $0.isLetter || $0.isNumber }
    }
}
