import Foundation
import Testing

@testable import AviaryKit

/// The golden image calls of protocol 26 (premium plan E, sections 1.6, 1.7 and 1.14) and the
/// negative tests of section 2 marked E3b.
@Suite struct CustomImageTypesTests {
    static let imageId = CustomImageID(ulid: ULID(value: 1))
    static let buildId = BuildID(ulid: ULID(value: 2))
    static let badTags = [
        "", "../x", "/", "..", "a..b", "a/b", "a\u{0}b", "Abc", "abC",
        String(repeating: "a", count: 33), "\u{00E9}t\u{00E9}", " a", "a b", "-a", ".a", "_a",
        "a\nb", "tag:x", "a:b", "a\u{FF0E}b",
    ]
    static let goodTags = [
        "a", "0", "frontend", "v1.2_x-y", "a.b", "a-", "a.", String(repeating: "z", count: 32),
    ]

    private func json<T: Encodable>(_ value: T) throws -> String {
        String(decoding: try XPCEnvelope.encode(value), as: UTF8.self)
    }

    private func decode<T: Decodable>(_ type: T.Type, _ text: String) throws -> T {
        try XPCEnvelope.decode(type, from: Data(text.utf8))
    }

    private func roundTrip<T: Codable & Equatable>(_ value: T) throws {
        #expect(try decode(T.self, json(value)) == value)
    }

    // MARK: Tags (section 2, first row)

    @Test func badTagsAreRefusedEverywhere() throws {
        for text in Self.badTags {
            #expect(CustomImageTag(text) == nil, "\(text.debugDescription)")
            #expect(!CustomImageTag.isValid(text))
            #expect(throws: AviaryError.self) { try CustomImageTag.parse(text) }
            let quoted = try json(text)
            #expect(throws: AviaryError.self, "\(text.debugDescription)") {
                try decode(CustomImageTag.self, quoted)
            }
            #expect(CustomImageChoice(rawValue: "tag:\(text)") == nil)
        }
    }

    @Test func goodTagsAreTaken() throws {
        for text in Self.goodTags {
            let tag = try #require(CustomImageTag(text), "\(text)")
            #expect(tag.rawValue == text)
            try roundTrip(tag)
        }
    }

    @Test func refusalDoesNotRepeatTheTag() {
        do {
            _ = try CustomImageTag.parse("secret..value")
            Issue.record("taken")
        } catch {
            #expect(error.code == .configInvalid)
            #expect(!error.message.contains("secret"))
        }
    }

    // MARK: Choice

    @Test func choiceParse() throws {
        #expect(CustomImageChoice(rawValue: "newest") == .newest)
        #expect(CustomImageChoice(rawValue: "none") == CustomImageChoice.none)
        let tag = try #require(CustomImageTag("frontend"))
        #expect(CustomImageChoice(rawValue: "tag:frontend") == .tag(tag))
        for bad in ["", "Newest", "NONE", "tag:", "tag:..", "tag:A", "tag", "frontend", "newest "] {
            #expect(CustomImageChoice(rawValue: bad) == nil, "\(bad)")
            #expect(throws: AviaryError.self) { try decode(CustomImageChoice.self, json(bad)) }
        }
        for choice in [CustomImageChoice.newest, .none, .tag(tag)] {
            #expect(CustomImageChoice(rawValue: choice.rawValue) == choice)
            try roundTrip(choice)
        }
    }

    // MARK: Requests

    @Test func everyRequestAndReplyRoundTrips() throws {
        let tag = try #require(CustomImageTag("frontend"))
        try roundTrip(try ListCustomImagesRequest())
        try roundTrip(
            try ListCustomImagesRequest(projectRoot: "/Users/a/p", agentId: "claude-code"))
        try roundTrip(
            try StartImageSessionRequest(projectRoot: "/Users/a/p", agentId: "codex", mode: .new))
        try roundTrip(
            try StartImageSessionRequest(
                projectRoot: "/Users/a/p", agentId: "codex", mode: .edit, sourceId: Self.imageId,
                tag: tag))
        try roundTrip(ImageSessionStarted(sessionId: Self.buildId, state: .starting))
        try roundTrip(
            ImageSessionStatusReply(
                state: .done, message: "m", foundFiles: ["/root/.netrc"], privilegeFault: "x",
                imageId: Self.imageId))
        try roundTrip(
            CreateCustomImageRequest(sessionId: Self.buildId, tag: tag, allowFoundFiles: true))
        try roundTrip(CreateCustomImageReply(imageId: Self.imageId, version: "v0.1.0"))
        try roundTrip(CreateCustomImageReply(foundFiles: ["/home/agent/.npmrc"]))
        try roundTrip(RenameCustomImageTagRequest(imageId: Self.imageId, newTag: tag))
        try roundTrip(RenameCustomImageTagRequest(imageId: Self.imageId, newTag: nil))
        try roundTrip(
            try SetCustomImageChoiceRequest(
                projectRoot: "/Users/a/p", agentId: "codex", choice: .tag(tag)))
        try roundTrip(
            CustomImageSummary(
                id: Self.imageId, agentId: "codex", projectId: "p1", projectPath: "/Users/a/p",
                tag: tag, version: "v0.1.2", sizeBytes: 10, createdAt: 5, inUse: false))
        try roundTrip(CustomImageDone())
    }

    @Test func unknownFieldsAreIgnored() throws {
        let start = try decode(
            StartImageSessionRequest.self,
            #"{"projectRoot":"/p","agentId":"codex","mode":"new","later":[1,2]}"#)
        #expect(start.mode == .new)
        let create = try decode(
            CreateCustomImageRequest.self,
            #"{"sessionId":"\#(Self.buildId.rawValue)","allowFoundFiles":false,"x":1}"#)
        #expect(create.sessionId == Self.buildId)
    }

    @Test func aMissingRequiredFieldIsRefused() {
        for (type, text): (any Decodable.Type, String) in [
            (StartImageSessionRequest.self, #"{"projectRoot":"/p","mode":"new"}"#),
            (StartImageSessionRequest.self, #"{"projectRoot":"/p","agentId":"codex"}"#),
            (SetCustomImageChoiceRequest.self, #"{"projectRoot":"/p","agentId":"codex"}"#),
            (CreateCustomImageRequest.self, #"{"allowFoundFiles":true}"#),
            (CreateCustomImageRequest.self, #"{"sessionId":"\#(Self.buildId.rawValue)"}"#),
            (RenameCustomImageTagRequest.self, #"{"newTag":"a"}"#),
            (ImageSessionStatusReply.self, #"{"state":"ready"}"#),
        ] {
            #expect(throws: (any Error).self, "\(text)") { try decode(type, text) }
        }
    }

    @Test func badProjectRootsAreRefused() {
        let long = "/" + String(repeating: "a", count: CustomImageLimits.projectRootBytes)
        for root in ["", "p", "relative/p", "~/p", long, "/a\u{0}b"] {
            #expect(throws: AviaryError.self) { try ListCustomImagesRequest(projectRoot: root) }
            #expect(throws: AviaryError.self) {
                try StartImageSessionRequest(projectRoot: root, agentId: "codex", mode: .new)
            }
            #expect(throws: AviaryError.self) {
                try SetCustomImageChoiceRequest(projectRoot: root, agentId: "codex", choice: .none)
            }
            let text =
                #"{"projectRoot":\#((try? json(root)) ?? "1"),"agentId":"codex","mode":"new"}"#
            #expect(throws: (any Error).self, "\(root.prefix(8))") {
                try decode(StartImageSessionRequest.self, text)
            }
        }
        let edge = "/" + String(repeating: "a", count: CustomImageLimits.projectRootBytes - 1)
        #expect(throws: Never.self) { try ListCustomImagesRequest(projectRoot: edge) }
    }

    @Test func badAgentIdsAreRefused() {
        for agent in [
            "", "Codex", "-a", "1a", "a b", "a/b", "a_b", String(repeating: "a", count: 65),
        ] {
            #expect(throws: AviaryError.self, "\(agent)") {
                try ListCustomImagesRequest(agentId: agent)
            }
            #expect(throws: (any Error).self) {
                try decode(
                    SetCustomImageChoiceRequest.self,
                    #"{"projectRoot":"/p","agentId":\#((try? json(agent)) ?? "1"),"choice":"none"}"#
                )
            }
        }
    }

    @Test func idsOfTheWrongKindAreRefused() {
        let image = Self.imageId.rawValue
        let build = Self.buildId.rawValue
        for text in [
            #"{"sessionId":"\#(image)","allowFoundFiles":false}"#,
            #"{"sessionId":"build_x","allowFoundFiles":false}"#,
            #"{"sessionId":"run_01ARZ3NDEKTSV4RRFFQ69G5FAV","allowFoundFiles":false}"#,
        ] {
            #expect(throws: (any Error).self) { try decode(CreateCustomImageRequest.self, text) }
        }
        #expect(throws: (any Error).self) {
            try decode(RenameCustomImageTagRequest.self, #"{"imageId":"\#(build)"}"#)
        }
        #expect(throws: (any Error).self) {
            try decode(
                StartImageSessionRequest.self,
                #"{"projectRoot":"/p","agentId":"codex","mode":"edit","sourceId":"\#(build)"}"#)
        }
        #expect(throws: AviaryError.self) {
            try CustomImageLimits.parse(build, as: CustomImageID.self)
        }
        #expect(throws: AviaryError.self) { try CustomImageLimits.parse(image, as: BuildID.self) }
        #expect(throws: Never.self) { try CustomImageLimits.parse(image, as: CustomImageID.self) }
    }

    @Test func modeAndSourceMustAgree() {
        #expect(throws: AviaryError.self) {
            try StartImageSessionRequest(projectRoot: "/p", agentId: "codex", mode: .edit)
        }
        #expect(throws: AviaryError.self) {
            try StartImageSessionRequest(
                projectRoot: "/p", agentId: "codex", mode: .new, sourceId: Self.imageId)
        }
        #expect(throws: (any Error).self) {
            try decode(
                StartImageSessionRequest.self,
                #"{"projectRoot":"/p","agentId":"codex","mode":"edit"}"#)
        }
        #expect(throws: (any Error).self) {
            try decode(
                StartImageSessionRequest.self,
                #"{"projectRoot":"/p","agentId":"codex","mode":"copy"}"#)
        }
    }

    @Test func foundFilesKeepTheGuestLimits() throws {
        let full = (0..<CustomImageLimits.foundFiles).map { "/home/u\($0)/.netrc" }
        let ok = ImageSessionStatusReply(state: .ready, foundFiles: full)
        try roundTrip(ok)
        let over = ImageSessionStatusReply(state: .ready, foundFiles: full + ["/root/.netrc"])
        #expect(throws: (any Error).self) { try decode(ImageSessionStatusReply.self, json(over)) }
        let relative = CreateCustomImageReply(foundFiles: ["home/agent/.npmrc"])
        #expect(throws: (any Error).self) {
            try decode(CreateCustomImageReply.self, json(relative))
        }
        let longFault = CreateCustomImageReply(
            privilegeFault: String(repeating: "f", count: GuestLimits.privilegeFaultBytes + 1))
        #expect(throws: (any Error).self) {
            try decode(CreateCustomImageReply.self, json(longFault))
        }
    }

    @Test func shellSizeKeepsShellLimits() {
        #expect(throws: AviaryError.self) {
            try CustomImageLimits.checkShellSize(rows: 0, columns: 80)
        }
        #expect(throws: AviaryError.self) {
            try CustomImageLimits.checkShellSize(rows: 24, columns: 1001)
        }
        #expect(throws: Never.self) { try CustomImageLimits.checkShellSize(rows: 1000, columns: 1) }
    }

    // MARK: Run start (section 1.13)

    @Test func startRunCarriesTheImageTag() throws {
        let tag = try #require(CustomImageTag("frontend"))
        let request = StartRunRequest(
            agentId: "codex", projectRoot: "/p", workingFolder: "/p", imageTag: tag)
        let decoded = try decode(StartRunRequest.self, json(request))
        #expect(decoded.imageTag == tag)
        let plain = try decode(
            StartRunRequest.self,
            json(StartRunRequest(agentId: "codex", projectRoot: "/p", workingFolder: "/p")))
        #expect(plain.imageTag == nil)
        var text = try json(request)
        text = text.replacingOccurrences(of: "\"frontend\"", with: "\"../x\"")
        #expect(text.contains("../x"))
        #expect(throws: (any Error).self) { try decode(StartRunRequest.self, text) }
    }
}
