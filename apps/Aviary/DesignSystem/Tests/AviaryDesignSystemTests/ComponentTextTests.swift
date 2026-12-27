import Testing

@testable import AviaryDesignSystem

@Suite struct ComponentTextTests {
    @Test func everyRunStateGivesItsWordAndSpokenText() {
        let words: [RunState: String] = [
            .queued: "Queued", .starting: "Starting", .running: "Running", .paused: "Paused",
            .completed: "Completed", .failed: "Failed", .interrupted: "Interrupted",
        ]
        for state in RunState.allCases {
            #expect(ComponentText.stateText(state) == words[state])
            #expect(ComponentText.stateSpoken(state) == words[state])
        }
        let symbols: [RunState: String] = [
            .queued: "hourglass.circle", .starting: "circle.dotted", .running: "play.circle",
            .paused: "pause.circle", .completed: "checkmark.circle", .failed: "xmark.circle",
            .interrupted: "stop.circle",
        ]
        for state in RunState.allCases { #expect(state.symbol == symbols[state]) }
    }

    @Test func queuedShowsItsReason() {
        #expect(ComponentText.stateText(.queued, queueReason: .memory) == "Queued · memory")
        #expect(
            ComponentText.stateText(.queued, queueReason: .macOSSlot) == "Queued · macOS slot")
        #expect(
            ComponentText.stateText(.queued, queueReason: .imageBuild)
                == "Queued · image build")
        #expect(
            ComponentText.stateSpoken(.queued, queueReason: .memory)
                == "Queued, waiting for memory")
        #expect(ComponentText.stateText(.running, queueReason: .memory) == "Running")
    }

    @Test func typeBadgeWordsAreUppercaseAndSpoken() {
        for type in Tokens.timelineTypes {
            #expect(ComponentText.badgeText(type) == type.word)
            #expect(type.word == type.word.uppercased())
        }
        #expect(ComponentText.badgeSpoken("TOOL") == "Tool event")
        #expect(ComponentText.badgeSpoken("CHECKPOINT") == "Checkpoint event")
    }

    @Test func everyChangeStatusGivesTextSymbolAndSpokenText() {
        #expect(ComponentText.changeText(.none) == "No changes")
        #expect(ComponentText.changeText(.pending, toReview: 12) == "12 to review")
        #expect(
            ComponentText.changeText(.partial, toReview: 3, applied: 9)
                == "9 applied · 3 to review")
        #expect(ComponentText.changeText(.applied, applied: 12) == "Applied 12")
        #expect(
            ComponentText.changeText(.applied, applied: 12, automatically: true)
                == "Applied automatically 12")
        #expect(ComponentText.changeText(.discarded) == "Discarded")
        #expect(ComponentText.changeText(.direct, applied: 12) == "Written directly · 12")

        let symbols: [ChangeStatus: String?] = [
            .none: nil, .pending: "doc.badge.clock", .partial: "doc.badge.clock",
            .applied: "checkmark.circle", .discarded: "trash", .direct: "pencil.line",
        ]
        for status in ChangeStatus.allCases {
            #expect(status.symbol == symbols[status]!)
            #expect(ComponentText.changeSpoken(status).hasPrefix("Change status: "))
        }
        #expect(ChangeStatus.pending.isHighlighted)
        #expect(!ChangeStatus.applied.isHighlighted)
    }

    @Test func everyOriginGivesWordAndSpokenText() {
        // Only the log writes its badges in capitals.
        let words = ["Default", "Global", "Agent", "Project", "Run"]
        #expect(ConfigOrigin.allCases.map(ComponentText.originText) == words)
        #expect(ComponentText.originSpoken(.defaults) == "Value from Default")
        #expect(ComponentText.originSpoken(.project) == "Value from Project")
    }

    @Test func noComponentStringSaysSecure() {
        var strings: [String] = []
        for state in RunState.allCases {
            strings += [ComponentText.stateText(state), ComponentText.stateSpoken(state)]
            for reason in QueueReason.allCases {
                strings += [
                    ComponentText.stateText(state, queueReason: reason),
                    ComponentText.stateSpoken(state, queueReason: reason),
                ]
            }
        }
        for type in Tokens.timelineTypes {
            strings += [ComponentText.badgeText(type), ComponentText.badgeSpoken(type.word)]
        }
        for status in ChangeStatus.allCases {
            strings += [
                ComponentText.changeText(status, toReview: 1, applied: 1),
                ComponentText.changeSpoken(status, toReview: 1, applied: 1),
            ]
        }
        for origin in ConfigOrigin.allCases {
            strings += [ComponentText.originText(origin), ComponentText.originSpoken(origin)]
        }
        for string in strings {
            #expect(!string.lowercased().contains("secure"), "\(string)")
            #expect(!string.contains("\u{2014}"), "\(string)")
        }
    }
}
