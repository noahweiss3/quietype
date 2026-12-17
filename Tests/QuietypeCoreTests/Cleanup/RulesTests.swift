import XCTest

@testable import QuietypeCore

final class RulesTests: XCTestCase {
    private func clean(_ text: String) -> String { Rules.apply(text).text }

    func testRemovesFillersAndRecapitalizes() {
        XCTAssertEqual(clean("Um, so we should ship it."), "So we should ship it.")
        XCTAssertEqual(clean("I was, um, thinking about it."), "I was thinking about it.")
        XCTAssertEqual(clean("So, uh, we should go."), "So, we should go.")
        XCTAssertEqual(clean("We could uh meet on Tuesday."), "We could meet on Tuesday.")
        XCTAssertEqual(clean("That's done. Um, next thing is the budget."), "That's done. Next thing is the budget.")
        XCTAssertEqual(clean("Uh."), "")
    }

    func testFillerAtSentenceEndKeepsThePeriod() {
        XCTAssertEqual(clean("Let's call it a day, um. Tomorrow we start."), "Let's call it a day. Tomorrow we start.")
    }

    func testLeavesWordsThatOnlyLookLikeFillers() {
        XCTAssertEqual(clean("Take her to the ER now."), "Take her to the ER now.")
        XCTAssertEqual(clean("I like it, you know."), "I like it, you know.")
    }

    func testCollapsesStuttersButKeepsIntentionalRepeats() {
        XCTAssertEqual(clean("I I think the the plan works."), "I think the plan works.")
        XCTAssertEqual(clean("It was very very good."), "It was very very good.")
        XCTAssertEqual(clean("He had had enough."), "He had had enough.")
        XCTAssertEqual(clean("Call 555 555 1234."), "Call 555 555 1234.")
    }

    func testStartOverDropsEverythingBefore() {
        XCTAssertEqual(clean("This is all wrong. Start over. Hi Sam, quick question."), "Hi Sam, quick question.")
        XCTAssertEqual(clean("Okay, let me start over. hey team"), "Hey team")
        XCTAssertEqual(
            clean("Never mind this, start over, the meeting moved to Friday."), "The meeting moved to Friday.")
        XCTAssertEqual(clean("Ugh. Start over."), "")
    }

    func testStartOverInsideASentenceIsLeftForTheLLM() {
        let result = Rules.apply("We had to start over on the design.")
        XCTAssertEqual(result.text, "We had to start over on the design.")
        XCTAssertTrue(result.cues.contains(.correction))
    }

    func testCuesFlagCorrectionsListsAndFormattingForTheLLM() {
        XCTAssertEqual(Rules.apply("See you at noon.").cues, [])
        XCTAssertEqual(Rules.apply("Meet at 3, no wait, 4.").cues, [.correction])
        XCTAssertEqual(Rules.apply("First eggs, second milk, third bread.").cues, [.list])
        XCTAssertEqual(Rules.apply("1. eggs 2. milk").cues, [.list])
        XCTAssertEqual(Rules.apply("Hi new paragraph thanks").cues, [.formatting])
        XCTAssertTrue(Rules.apply("I'll be late. Scratch that. I'll be early.").needsLLM)
    }

    func testOpeningCommandIsDropped() {
        XCTAssertEqual(
            clean("Let me rephrase. Can we move the deadline by a week?"), "Can we move the deadline by a week?")
        XCTAssertEqual(clean("Okay, scratch that. the meeting is on Wednesday."), "The meeting is on Wednesday.")
        XCTAssertEqual(clean("Let me rephrase that, can we talk tomorrow?"), "Can we talk tomorrow?")
        // Only as an opening command.
        XCTAssertEqual(
            clean("Let me rephrase the question for the team."), "Let me rephrase the question for the team.")
        XCTAssertFalse(Rules.apply("Let me rephrase. Can we move the deadline by a week?").needsLLM)
        XCTAssertEqual(clean("Scratch that."), "Scratch that.", "nothing follows, so the fallback decides")
    }

    func testClosingScratchThatDropsTheSentenceBefore() {
        XCTAssertEqual(clean("Send the invoice to Acme today. Scratch that."), "")
        XCTAssertEqual(
            clean("Thanks for the update. Also, your numbers are wrong. Scratch that."), "Thanks for the update.")
        XCTAssertEqual(clean("Can you grab coffee? Um, never mind."), "")
        XCTAssertEqual(
            clean("Looks good to me. The tests are flaky though. Actually, I take that back."), "Looks good to me.")
        // Only a standalone closing command counts.
        XCTAssertEqual(clean("She said scratch that."), "She said scratch that.")
        XCTAssertEqual(clean("I want pizza and wings, scrap that."), "I want pizza and wings, scrap that.")
        XCTAssertEqual(clean("Never mind the noise, the call went fine."), "Never mind the noise, the call went fine.")
        // On its own the command is the message.
        XCTAssertEqual(clean("Never mind."), "Never mind.")
        XCTAssertEqual(clean("No, forget it."), "No, forget it.")
        // "Mr." and "p.m." don't end the sentence being taken back.
        XCTAssertEqual(clean("I'll call Mr. Johnson later. Scratch that."), "")
        XCTAssertEqual(clean("Thanks. Let's meet at 3 p.m. tomorrow. Never mind."), "Thanks.")
    }

    func testRevisionCues() {
        let revisions = [
            "I want pizza and wings, scrap that, not the wings.",
            "Can you add eggs, milk, and butter to the list? Wait, skip the butter.",
            "Invite Sam and Jordan to the review. Actually, not Jordan.",
            "Send the deck to marketing and sales, no, just marketing.",
            "Add Tom to the thread, I meant Tim.",
            "Let's go with option A. On second thought, option B.",
            "Bring snacks. Oh, and also drinks.",
            "Book flights for Monday and Tuesday. Oh wait, take out Tuesday.",
            "We need chairs, tables, and a projector. Forget the projector.",
            "Add a note about the delay and one about pricing. Delete the last one.",
            "Book a table for Friday. Forget that, make it Saturday.",
            "Grab two coffees and a muffin, just the coffees.",
            "Bring snacks. Oh, and drinks.",
            "The bug is in the parser. No, the lexer.",
        ]
        for text in revisions {
            XCTAssertTrue(Rules.apply(text).cues.contains(.correction), text)
        }
        // The same words as ordinary text: nothing before them to revise.
        let ordinary = [
            "Skip the intro and go straight to the demo.",
            "We decided to drop the offsite this year.",
            "No, I don't think that works for us.",
            "Never mind the noise in the background, the call went fine.",
            "Actually, the numbers look better than I expected.",
            "Make it quick, we only have ten minutes.",
            "I want pizza, not wings.",
            "Okay. Not sure yet, let me check.",
            "Thanks for the help, just wanted to say hi.",
            "Who is this for, by the way?",
            "Plan A, then plan B.",
            "Did you get my email? No, not yet? Okay, I'll resend it.",
        ]
        for text in ordinary {
            XCTAssertFalse(Rules.apply(text).cues.contains(.correction), text)
        }
    }

    func testTakeBacksThatSplitOrPointAtWhatWasSaid() {
        let revisions = [
            "Pack the cooler, the chairs and the grill. Leave the grill out.",
            "Invite the twins, Omar and Lucia. Cross Lucia off.",
            "Repaint the fence and the shed, strike the shed.",
            "Order the blue rug and the lamp. Ignore what I said about the lamp.",
            "Our goals are speed, cost and hiring. Swap hiring for retention.",
            "We fly out on the fifth, my bad, the sixth.",
            "Rent a van for thirty boxes, let's say forty.",
        ]
        for text in revisions {
            XCTAssertTrue(Rules.apply(text).cues.contains(.correction), text)
        }
        let ordinary = [
            "Take your shoes off at the door, please.",
            "We need to strike a balance between speed and quality.",
            "Everyone except the interns gets a bonus this year.",
            "Swap the winter tires for summer ones in April.",
            "My bad, I forgot to attach the file.",
            "I took the cover off and cleaned the fan.",
            "Forget what I said earlier, I trust your call.",
            "The kids want pizza without onions.",
        ]
        for text in ordinary {
            XCTAssertFalse(Rules.apply(text).cues.contains(.correction), text)
        }
    }

    func testOrdinaryProseThatSharesCueWordsStaysOnTheFastPath() {
        for text in [
            // "sorry" as an apology
            "I'm sorry about the mix-up with the cabin reservation, I'll call them back first thing tomorrow.",
            "Thanks for the notes, sorry for the delay. I'll review them tonight.",
            "Hey Sam, sorry I missed your call. Let's talk tomorrow.",
            // "actually" stressing a verb
            "The demo went well. I actually really enjoyed the talk.",
            "I read your proposal and that actually makes sense to me.",
            "The patch looks fine, but we haven't actually tested it on staging.",
            // the next step, not an afterthought
            "Update the schema, and add an index on the email column.",
            "We shipped the fix. Add a test for the edge case next.",
            // "like" as a comparison
            "The new flow works just like we discussed last week.",
            "Think of it as a queue, it's like a cache for writes.",
            "I worked with Dan for years, he was like a mentor to me.",
            // "you know" and "sort of" as ordinary words
            "Do you know when the build finishes?",
            "As you know, the launch moved to Friday.",
            "I'll finish the draft tonight and let you know tomorrow.",
            "Before we commit, what sort of timeline are we looking at?",
            // a narrowing word before a bare "that", "one" or "this"; "drop" as putting down
            "The release is ready. Without that, we would be stuck.",
            "Thanks for the update. Just one quick question about the budget.",
            "The review went well. Only one issue came up.",
            "We can ship the patch next week, not this week.",
            "I finished the slides. Drop it in Slack when you get a chance.",
            // "first … second" and "the following" that aren't lists
            "The first thing I noticed, wait a second, was the logo.",
            "We'll ship on Monday and review it the following Tuesday.",
            "I joined the team in March and the following month we shipped.",
        ] {
            XCTAssertEqual(Rules.apply(text).cues, [], text)
        }
    }

    func testTightenedCuesStillCatchCorrectionsListsAndFillers() {
        for text in [
            "The total comes to 40 dollars, sorry, 45.",
            "the review is on tuesday sorry wednesday afternoon",
            "we need twelve licenses no sorry fifteen licenses for the design team",
            "Book a table for four, actually make it six people.",
            "add onions peppers and olives to the pizza actually drop the olives",
            "book the room for monday no tuesday at ten no actually eleven",
            "Bring snacks. Oh, and also drinks.",
            "Get the milk, wait, add the bread too.",
            "We have the report and the slides. Drop that.",
            "Keep the intro and the demo. Not the last one.",
            "Grab two coffees and a muffin, just the coffees.",
        ] {
            XCTAssertEqual(Rules.apply(text).cues, [.correction], text)
        }
        for text in [
            "First eggs, second milk, third bread.",
            "Can you pick up the following, eggs, oat milk, and bananas.",
            "Please bring the following: chairs, tables and a projector.",
        ] {
            XCTAssertEqual(Rules.apply(text).cues, [.list], text)
        }
        for text in [
            "The demo was like really smooth and like everyone loved it.",
            "It's, you know, kind of a big deal for the team, you know?",
            "i was you know kind of worried about the deadline but you know it's fine now",
            "It was sort of a mess, but we fixed it.",
        ] {
            XCTAssertEqual(Rules.apply(text).cues, [.filler], text)
        }
    }

    func testNaturalListIntrosReachTheLLM() {
        for text in [
            "Grocery list, bananas, avocados, and onions.",
            "Here's my shopping list. Milk, eggs, and bread.",
            "Can you add these to my grocery list? Bananas, avocados, onions, and cherries.",
            "The packing list is socks, a charger, and a rain jacket.",
            "Today's to-do list: call the bank, renew the passport, book the vet.",
            "And then three other things to get, thing one, thing two, and thing three.",
            "Things to remember: water the plants, lock the door, and feed the cat.",
            "There are a couple of things I'd like to see, faster search and better icons.",
            "We have four things to cover. Budget, hiring, the launch, and the offsite.",
            "One thing is the logo is too small. Another thing is the colors clash.",
            "The one thing I'd change is the header. The second thing is the font. The last thing is spacing.",
            "grocery list eggs milk and bread",
        ] {
            XCTAssertEqual(Rules.apply(text).cues, [.list], text)
        }
    }

    func testMentioningAListOrThingsStaysOnTheFastPath() {
        for text in [
            "Did you see the grocery list?",
            "I left the shopping list on the counter.",
            "my grocery list is on the fridge",
            "I have a couple of things to do today.",
            "There are three things to remember about the launch.",
            "One thing led to another and we missed the train.",
            "It's been one thing after another this week.",
            "The last thing I want is another delay.",
            "Add headphones, a case, and a cable to the cart.",
            "We talked about pricing, hiring, and the offsite.",
        ] {
            XCTAssertEqual(Rules.apply(text).cues, [], text)
        }
    }

    func testTakeBacksFromASpokenListReachTheLLM() {
        for text in [
            "And then three other things to get, thing one, uh, thing two, and thing three. "
                + "Actually scratch that uh not thing too.",
            "I want to say thing one, thing two, thing three. actually scratch that, uh, no thing too. "
                + "Uh and yeah, I think this is going to be a decent length transcription.",
            "Um, can you add these to my grocery list? Uh, bananas, avocados, onions, tomatoes, grapes, and cherries. "
                + "actually uh remove the tomatoes.",
            "Today's to-do list: call the bank, renew the passport, book the vet. Take the vet off.",
        ] {
            XCTAssertEqual(Rules.apply(text).cues, [.correction, .list], text)
        }
    }

    func testAMisheardItemNumberInATakeBackIsSpelledLikeTheItem() {
        XCTAssertEqual(
            clean(
                "Three things to get, thing one, thing two, and thing three. "
                    + "Actually scratch that uh not thing too."),
            "Three things to get, thing one, thing two, and thing three. Actually scratch that not thing two.")
        XCTAssertEqual(
            clean(
                "I want thing one, thing two, thing three. actually scratch that, uh, no thing too. "
                    + "Uh and yeah, hi."),
            "I want thing one, thing two, thing three. actually scratch that, no thing two. And yeah, hi.")
        XCTAssertEqual(
            clean("Open gate three and gate four. Take gate for off."),
            "Open gate three and gate four. Take gate four off.")
        XCTAssertEqual(clean("Keep slide 1 and slide 2, skip slide to."), "Keep slide 1 and slide 2, skip slide 2.")
        for text in [
            // nothing called "Sam two" was said
            "Invite Sam and Priya. Actually, not Sam too.",
            // not a take-back
            "I finished step two. I liked step too.",
            // the phrase goes on
            "We have plan two ready. There is no plan to change it.",
            "Gate four is open. There is no gate for the cars.",
        ] {
            XCTAssertEqual(clean(text), text)
        }
    }

    func testAGreetingWithASignOffReachesTheLLM() {
        for text in [
            "Hi Sarah, the contract looks good. Best, Sam",
            "Hey team, the build is green again. Thanks, Noah.",
            "Dear Tom, I'll send the files tomorrow. Kind regards, Alex Kim.",
            "Hello Maria I'll call you on Monday. Cheers, Alex",
        ] {
            XCTAssertEqual(Rules.apply(text).cues, [.formatting], text)
        }
        for text in [
            "Hi Sarah, quick question about the budget.",
            "Hi Sarah, that works for me. Thanks again!",
            "Hey, that works for me. Thanks, Sarah.",
            "Hi Sam, that plan sounds best to me.",
            "The contract looks good. Best, Sam",
        ] {
            XCTAssertEqual(Rules.apply(text).cues, [], text)
        }
    }

    func testOnlyLongDictationsOfThreeOrMoreSentencesReachTheLLMForParagraphs() {
        let long =
            "The kitchen remodel finished on Friday and the counters look great. The painters start on the hallway "
            + "next week, so we need to clear the shelves. Our neighbors offered to store the boxes in their garage."
        XCTAssertEqual(Rules.apply(long).cues, [.formatting])
        // The last sentence counts without its period.
        XCTAssertEqual(Rules.apply(String(long.dropLast())).cues, [.formatting])

        for text in [
            // three sentences, under 30 words
            "The remodel is done. The counters look great. The painters start on Monday.",
            // 30 words or more, two sentences
            "The kitchen remodel finished on Friday and the counters look great, even though the tiles came late. "
                + "The painters start on the hallway next week, so we need to clear the shelves before then.",
            // "Dr." and "p.m." don't end a sentence
            "I'm seeing Dr. Patel at 3 p.m. on Thursday and Mr. Lee at 5 p.m. on Friday, so the best time to visit the "
                + "warehouse is early next week. Let me know which day works.",
        ] {
            XCTAssertEqual(Rules.apply(text).cues, [], text)
        }
    }

    func testAFillerPausingACorrectionKeepsItsComma() {
        let rephrase = Rules.apply("Hi Sam, I was going to ask if you, um, let me rephrase that. Are you free Monday?")
        XCTAssertEqual(rephrase.text, "Hi Sam, I was going to ask if you, let me rephrase that. Are you free Monday?")
        XCTAssertTrue(rephrase.cues.contains(.correction))

        let number = Rules.apply("The table is for six people, uh, eight.")
        XCTAssertEqual(number.text, "The table is for six people, eight.")
        XCTAssertTrue(number.cues.contains(.correction))

        // An ordinary hesitation still loses its commas and stays on the fast path.
        let hesitation = Rules.apply("I was, um, thinking we could go.")
        XCTAssertEqual(hesitation.text, "I was thinking we could go.")
        XCTAssertFalse(hesitation.cues.contains(.correction))
    }

    func testFallbackScratchThatDropsThePreviousSentence() {
        XCTAssertEqual(
            Rules.applyFallbackCorrections("I'll be there at noon. Scratch that. I'll be there at one."),
            "I'll be there at one."
        )
        XCTAssertEqual(
            Rules.applyFallbackCorrections("First line. Second line. Delete that."),
            "First line."
        )
    }

    func testFallbackScratchThatMidSentenceDropsOneWord() {
        XCTAssertEqual(Rules.applyFallbackCorrections("I'll meet you at 3, scratch that, 4."), "I'll meet you at 4.")
        XCTAssertEqual(Rules.applyFallbackCorrections("I'll meet you at 3, scrap that, 4."), "I'll meet you at 4.")
    }

    func testFallbackLeavesOrdinaryUseAlone() {
        XCTAssertEqual(Rules.applyFallbackCorrections("Don't scratch that table."), "Don't scratch that table.")
        XCTAssertEqual(Rules.applyFallbackCorrections("Okay, scrap that plan."), "Okay, scrap that plan.")
        XCTAssertEqual(
            Rules.applyFallbackCorrections("The prototype failed. Scrap that idea, it does not work."),
            "The prototype failed. Scrap that idea, it does not work."
        )
    }

    func testEverySpokenCommandIsLeftForTheLLM() {
        for command in Rules.layoutCommands + Rules.punctuationCommands {
            let result = Rules.apply("Hi Sam \(command) see you soon")
            XCTAssertEqual(result.cues, [.formatting], command)
            XCTAssertEqual(result.text, "Hi Sam \(command) see you soon", "the LLM does the converting: \(command)")
        }
        XCTAssertEqual(Rules.apply("Hello comma Sam").cues, [.formatting])
        XCTAssertEqual(Rules.apply("Hello, comma, Sam.").cues, [.formatting])
        XCTAssertEqual(Rules.apply("Are we still on for lunch question mark").cues, [.formatting])
        XCTAssertEqual(Rules.apply("That's final period").cues, [.formatting])
        XCTAssertEqual(Rules.apply("Dear team colon the build is green").cues, [.formatting])
        XCTAssertEqual(Rules.apply("We ship Friday Full Stop").cues, [.formatting])
    }

    func testPunctuationTalkedAboutRatherThanDictatedStaysOnTheFastPath() {
        for text in [
            "Put a comma after the greeting.",
            "The comma in that sentence is wrong.",
            "I love the Oxford comma.",
            "Send it as a comma-separated list.",
            "Too many commas here.",
            "Comma placement matters.",
            "The trial period ends Friday.",
            "It got better over the period of a month.",
            "He was screened for colon cancer.",
            "Use a semicolon here.",
            "There's a question mark over the date.",
            "The car came to a full stop.",
            "Swap the em dash for a hyphen.",
        ] {
            XCTAssertEqual(Rules.apply(text).cues, [], text)
        }
    }

    func testStopwordAfterQualifierDoesNotTriggerRetraction() {
        XCTAssertEqual(
            Rules.apply("I sent a prompt to you, just to clarify what changed.").cues,
            []
        )
        XCTAssertEqual(
            Rules.apply("It works in practice, not in theory.").cues,
            []
        )
    }

    // MARK: Keeping fillers

    func testKeepingFillersLeavesThemAsSpoken() {
        for text in [
            "Um, so we should ship it.",
            "I was, uh, thinking about it.",
            "We could uh meet on Tuesday.",
            "Uh.",
        ] {
            let result = Rules.apply(text, removeFillers: false)
            XCTAssertEqual(result.text, text)
            XCTAssertEqual(result.cues, [], text)
        }
    }

    func testKeepingFillersSuppressesOnlyTheFillerCue() {
        for text in [
            "I like it, you know.",
            "It was sort of a mess, but we fixed it.",
            "See if there's like an easier way.",
        ] {
            XCTAssertEqual(Rules.apply(text).cues, [.filler], text)
            XCTAssertEqual(Rules.apply(text, removeFillers: false).cues, [], text)
        }
        XCTAssertEqual(
            Rules.apply("That was, I don't know, maybe 30 seconds.", removeFillers: false).text,
            "That was, I don't know, maybe 30 seconds.")
        XCTAssertEqual(
            Rules.apply("It's an actual little Like, uh thing.", removeFillers: false).text,
            "It's an actual little Like, uh thing.")
        XCTAssertEqual(Rules.apply("Meet at 3, no wait, 4, you know.", removeFillers: false).cues, [.correction])
        XCTAssertEqual(Rules.apply("I did just do... With the last prompt", removeFillers: false).cues, [.correction])
        XCTAssertEqual(Rules.apply("First eggs, second milk, third bread.", removeFillers: false).cues, [.list])
        XCTAssertEqual(Rules.apply("Hi new paragraph thanks", removeFillers: false).cues, [.formatting])
    }

    func testKeepingFillersStillCollapsesStuttersAndResolvesNumberPauses() {
        XCTAssertEqual(
            Rules.apply("Um, I I think the the plan works.", removeFillers: false).text, "Um, I think the plan works.")
        XCTAssertEqual(
            Rules.apply("Um, put it with the with the rest.", removeFillers: false).text, "Um, put it with the rest.")
        let number = Rules.apply("The table is for six people, uh, eight.", removeFillers: false)
        XCTAssertEqual(number.text, "The table is for six people, uh, eight.")
        XCTAssertEqual(number.cues, [.correction])
    }

    // MARK: Phrase stutters

    func testCollapsesARepeatedPairOfWords() {
        XCTAssertEqual(clean("with the um with the the chat bubble"), "with the chat bubble")
        XCTAssertEqual(
            clean("It should be left aligned with the um with the the chat bubble."),
            "It should be left aligned with the chat bubble.")
        XCTAssertEqual(clean("Can we can we meet on Friday?"), "Can we meet on Friday?")
        XCTAssertEqual(clean("I want to want to see it."), "I want to see it.")
        XCTAssertEqual(clean("We met in the in the in the morning."), "We met in the morning.")
        XCTAssertEqual(clean("It broke (in the in the end)."), "It broke (in the end).")
        XCTAssertEqual(clean("I left it on the on the, uh, desk."), "I left it on the desk.")
    }

    func testKeepsPhrasesThatRepeatOnPurpose() {
        for text in [
            "Go through it step by step by Friday.",
            "Check them one by one by one.",
            "We went over and over and over it.",
            "I see it day after day after work.",
            "Let's meet face to face to talk it through.",
            "I have calls back to back to back.",
            "If you know you know.",
            "When it rains it rains.",
            "They sang New York New York at the end.",
            "The code is five one five one.",
            "Call 555 12 555 12 now.",
            "Put it with the, with the others.",
            "What we have is what we need.",
        ] {
            XCTAssertEqual(clean(text), text)
        }
    }

    // MARK: False starts and filler cues

    func testAnEllipsisFalseStartReachesTheLLM() {
        for text in [
            "I did just do... With the last prompt",
            "For what it's worth, I did just do... Um, with my last full prompt it worked.",
            "We could try… Let's ask Sam first.",
        ] {
            XCTAssertEqual(Rules.apply(text).cues, [.correction], text)
        }
        // Nothing before it, or nothing after it, to restart.
        for text in ["... So that went well.", "I'm not sure about that..."] {
            XCTAssertEqual(Rules.apply(text).cues, [], text)
        }
    }

    func testFillerLikeAfterThereReachesTheLLM() {
        for text in [
            "See if there's like an easier way.",
            "I wonder if there’s, like, a shortcut.",
            "Are there like weekly goals?",
            "Is there like a dark mode?",
        ] {
            XCTAssertEqual(Rules.apply(text).cues, [.filler], text)
        }
        for text in ["There's nothing like it.", "Are there any like this one?", "I like the new layout."] {
            XCTAssertEqual(Rules.apply(text).cues, [], text)
        }
    }

    func testRemovesMidSentencePausedLikeDeterministically() {
        let paused = Rules.apply("It's an actual little Like, uh thing.")
        XCTAssertEqual(paused.text, "It's an actual little thing.")
        XCTAssertEqual(paused.cues, [])
        XCTAssertEqual(clean("It's a small Like, thing."), "It's a small thing.")
        XCTAssertEqual(clean("The song is called Like a Prayer."), "The song is called Like a Prayer.")
        XCTAssertEqual(clean("Like, I think it works."), "Like, I think it works.")
    }

    func testRemovesParentheticalIDontKnowHedgeDeterministically() {
        XCTAssertEqual(
            clean("That was, I don't know, maybe 30 or 40 seconds."),
            "That was maybe 30 or 40 seconds.")
        XCTAssertEqual(
            clean("That was, I don’t know, maybe a minute."),
            "That was maybe a minute.")
        XCTAssertEqual(
            clean("That took, um, I don't know, uh, maybe a minute."),
            "That took maybe a minute.")
        for text in [
            "I don't know how to fix it.",
            "Honestly, I don't know how to fix it.",
            "I don't know, maybe tomorrow.",
            "She asked, but I don't know.",
        ] {
            XCTAssertEqual(clean(text), text)
            XCTAssertEqual(Rules.apply(text).cues, [], text)
        }
    }
}
