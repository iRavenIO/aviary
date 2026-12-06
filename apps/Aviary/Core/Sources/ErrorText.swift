import AviaryKit
import Foundation

/// The sentence a person reads for an error (owner's request, 6 December 2026: messages must be
/// clear everywhere). Aviary's own errors carry their sentence. A system error gives the
/// system's sentence ("You don't have permission to save the file ..."), never its debug form
/// ("Error Domain=NSCocoaErrorDomain Code=513 ...").
public enum ErrorText {
    public static func plain(_ error: Error) -> String {
        if let error = error as? AviaryError { return error.message }
        if let text = (error as? LocalizedError)?.errorDescription, !text.isEmpty { return text }
        let system = error as NSError
        let domains = [NSCocoaErrorDomain, NSPOSIXErrorDomain, NSURLErrorDomain]
        if domains.contains(system.domain) { return system.localizedDescription }
        return "Unexpected error: \(error)"
    }
}
