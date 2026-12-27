/// A password, a code or the secret of a sign-in. A print, a log line or a dump shows none of it.
public struct Concealed: Sendable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable
{
    private let value: String
    public init(_ value: String) { self.value = value }
    var revealed: String { value }
    public var description: String { "(concealed)" }
    public var debugDescription: String { "(concealed)" }
    public var customMirror: Mirror { Mirror(self, children: []) }
}
