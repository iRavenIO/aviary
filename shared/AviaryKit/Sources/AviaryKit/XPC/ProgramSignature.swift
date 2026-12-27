import Foundation
import Security

/// What the running program's own code signature says about its team.
public enum ProgramSignature {
    /// Read once: a running program's signature does not change, and a replaced file on disk
    /// must not change the answer. A failed read stays a failure until the program restarts.
    private static let own = Result { () throws(AviaryError) in try readTeamIdentifier() }

    /// The team identifier in this program's signature. Nil when the program is not signed, or
    /// its signature names no team, as an ad hoc one. Throws when the signature cannot be read.
    public static func teamIdentifier() throws(AviaryError) -> String? {
        try own.get()
    }

    private static func readTeamIdentifier() throws(AviaryError) -> String? {
        var code: SecCode?
        var status = SecCodeCopySelf([], &code)
        guard status == errSecSuccess, let code else {
            return try team(status: failure(status), information: nil)
        }
        var file: SecStaticCode?
        status = SecCodeCopyStaticCode(code, [], &file)
        guard status == errSecSuccess, let file else {
            return try team(status: failure(status), information: nil)
        }
        var information: CFDictionary?
        status = SecCodeCopySigningInformation(
            file, SecCSFlags(rawValue: kSecCSSigningInformation), &information)
        return try team(status: status, information: information as? [String: Any])
    }

    /// A call that gave no object but reported success still failed.
    private static func failure(_ status: OSStatus) -> OSStatus {
        status == errSecSuccess ? errSecInternalError : status
    }

    /// Tells "no team" from "could not be read". No team is only an explicit answer of the
    /// system: the status "not signed", or a successful read without a team. Every other
    /// status, a missing dictionary and a team in the wrong form are errors.
    static func team(
        status: OSStatus, information: [String: Any]?
    ) throws(AviaryError) -> String? {
        if status == errSecCSUnsigned { return nil }
        guard status == errSecSuccess, let information else {
            throw AviaryError(
                .internal,
                message: "Aviary could not read its own code signature (status \(status)), "
                    + "so it will not connect.")
        }
        guard let value = information[kSecCodeInfoTeamIdentifier as String] else { return nil }
        guard let team = value as? String, PeerPolicy.isValid(teamIdentifier: team) else {
            throw AviaryError(
                .internal,
                message: "The team identifier in Aviary's code signature is not valid, "
                    + "so it will not connect.")
        }
        return team
    }
}
