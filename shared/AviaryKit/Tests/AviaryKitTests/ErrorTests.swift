import Foundation
import Testing

@testable import AviaryKit

@Suite struct ErrorTests {
    private static let sampleDiagnostic = Diagnostic(
        filePath: "/Users/test/.aviary/config.yaml",
        line: 4,
        column: 3,
        keyPath: "run.profile",
        problem: "\"wide\" is not one of strict, open-network",
        hint: "use strict"
    )

    @Test func codesAreTheSpecificationSpellings() {
        let spelled = AviaryError.Code.allCases.map(\.rawValue)
        #expect(
            spelled == [
                "notFound", "invalidState", "capacity", "imageMissing", "imageBuildFailed",
                "configInvalid", "credentialMissing", "shareRefused", "conflict", "internal",
            ]
        )
    }

    @Test(arguments: AviaryError.Code.allCases.filter { $0 != .configInvalid })
    func plainErrorRoundTrips(code: AviaryError.Code) throws {
        let error = AviaryError(code, message: "Something went wrong.")
        let data = try JSONEncoder().encode(error)
        let decoded = try JSONDecoder().decode(AviaryError.self, from: data)
        #expect(decoded == error)
        #expect(decoded.diagnostics.isEmpty)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        #expect(object?["diagnostics"] == nil)
        #expect(object?["code"] as? String == code.rawValue)
    }

    @Test func configInvalidCarriesDiagnostics() throws {
        let error = AviaryError.configInvalid([Self.sampleDiagnostic])
        #expect(error.code == .configInvalid)
        #expect(error.diagnostics == [Self.sampleDiagnostic])
        let decoded = try JSONDecoder().decode(
            AviaryError.self,
            from: JSONEncoder().encode(error)
        )
        #expect(decoded == error)
    }

    @Test func diagnosticsOnAnotherCodeAreRefused() throws {
        let json = """
            {"code":"notFound","message":"x","diagnostics":[{"filePath":"/a","line":1,\
            "column":1,"keyPath":"k","problem":"p","severity":"error","keyPathRole":"label"}]}
            """
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(AviaryError.self, from: Data(json.utf8))
        }
    }

    @Test func unknownCodeIsRefused() {
        let json = #"{"code":"teapot","message":"x"}"#
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(AviaryError.self, from: Data(json.utf8))
        }
    }

    @Test func defaultConfigMessageCountsFindings() {
        var warning = Self.sampleDiagnostic
        warning.severity = .warning
        #expect(
            AviaryError.configInvalid([Self.sampleDiagnostic]).message
                == "The configuration is not valid: 1 error."
        )
        #expect(
            AviaryError.configInvalid([Self.sampleDiagnostic, Self.sampleDiagnostic, warning])
                .message == "The configuration is not valid: 2 errors, 1 warning."
        )
        #expect(AviaryError.configInvalid([]).message == "The configuration is not valid.")
        #expect(
            AviaryError.configInvalid([], message: "Global file is invalid.").message
                == "Global file is invalid."
        )
    }

    @Test func messageIsTheUserFacingText() {
        let error = AviaryError(.imageMissing, message: "The image is not built yet.")
        #expect(error.localizedDescription == "The image is not built yet.")
        #expect(error.description == "The image is not built yet.")
    }

    @Test func descriptionListsRenderedDiagnostics() {
        let error = AviaryError.configInvalid([Self.sampleDiagnostic], message: "Invalid.")
        #expect(error.description == "Invalid.\n" + Self.sampleDiagnostic.render())
    }

    @Test func thrownAndCaughtAsAviaryError() {
        func fail() throws(AviaryError) {
            throw AviaryError(.conflict, message: "The file changed on disk.")
        }
        do {
            try fail()
            Issue.record("expected a throw")
        } catch {
            #expect(error.code == .conflict)
        }
    }
}
