import Foundation
import Testing

@testable import AviaryKit

/// The SSH agent frames of guest protocol 17: their bounds and old guests.
@Suite struct GuestSSHAgentMessageTests {
    private func host(_ json: String) throws -> HostControlMessage {
        try HostControlMessage.decode(payload: Array(json.utf8))
    }

    private func guest(_ json: String) throws -> GuestControlMessage {
        try GuestControlMessage.decode(payload: Array(json.utf8))
    }

    @Test func protocolGate() {
        #expect(GuestProtocol.firstSSHAgentProtocol == 17)
        #expect(GuestProtocol.oldestAccepted == 6)
    }

    @Test func theLongestMessageFitsOneFrame() throws {
        let longest = [UInt8](repeating: 13, count: GuestLimits.sshAgentMessageBytes)
        let request = GuestControlMessage.sshAgentRequest(
            GuestSSHAgentRequest(id: 1, message: longest))
        #expect(try request.frame().encoded().count <= Frame.headerLength + Frame.maxPayloadLength)
        let reply = HostControlMessage.sshAgentReply(GuestSSHAgentReply(id: 1, message: longest))
        #expect(try reply.frame().encoded().count <= Frame.headerLength + Frame.maxPayloadLength)
    }

    @Test func aBadRequestIsRefused() {
        let over = Data(count: GuestLimits.sshAgentMessageBytes + 1).base64EncodedString()
        for json in [
            #"{"type":"sshAgentRequest","id":0,"message":"Cw=="}"#,
            #"{"type":"sshAgentRequest","id":-1,"message":"Cw=="}"#,
            #"{"type":"sshAgentRequest","id":1,"message":""}"#,
            #"{"type":"sshAgentRequest","id":1}"#,
            #"{"type":"sshAgentRequest","id":1,"message":"Cw"}"#,
            #"{"type":"sshAgentRequest","id":1,"message":"Cw==","x":1}"#,
            #"{"type":"sshAgentRequest","id":1,"message":"\#(over)"}"#,
        ] {
            #expect(throws: (any Error).self) { _ = try guest(json) }
        }
    }

    @Test func aBadReplyIsRefused() {
        let over = Data(count: GuestLimits.sshAgentMessageBytes + 1).base64EncodedString()
        for json in [
            #"{"type":"sshAgentReply","id":0}"#,
            #"{"type":"sshAgentReply","id":1,"message":""}"#,
            #"{"type":"sshAgentReply","id":1,"message":null}"#,
            #"{"type":"sshAgentReply","message":"Cw=="}"#,
            #"{"type":"sshAgentReply","id":1,"message":"\#(over)"}"#,
        ] {
            #expect(throws: (any Error).self) { _ = try host(json) }
        }
    }

    /// Off is the default and is not on the wire, so a guest older than 17 reads the message.
    @Test func offIsNotOnTheWire() throws {
        let off = HostControlMessage.configureRun(GuestFixtures.configureRun)
        #expect(GuestFixtures.configureRun.sshAgent == false)
        #expect(!String(decoding: try off.payload(), as: UTF8.self).contains("sshAgent"))
    }
}
