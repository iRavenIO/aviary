// The commands a sign-in way may run on the Mac. The daemon checks the list
// when it reads a definition; the app and the command line check it again before they run one.

extension SignInAllowed {
    /// The whole list of words must be equal: a free command such as a shell is never one. Each
    /// command also fixes where the token it prints may go.
    public static let hostCommandEntries: [[String]: TokenDestination] = [
        ["claude", "setup-token"]: keychainToken
    ]

    public static let allowedHostCommands = Array(hostCommandEntries.keys)
}
