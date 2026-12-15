import AviaryKit
import Foundation

/// The confirmation before a Direct mount (spec 3.11, shared folder plan W6): when it is due,
/// its text, and the project folders the person has confirmed. Pure; the view is in Features/Runs.
public enum DirectShareConfirmation {
    /// The UserDefaults key of the set of confirmed folders (canonical paths).
    public static let defaultsKey = "directShareConfirmedFolders"
    /// The profiles that imply Direct mount.
    public static let directProfiles: Set<String> = ["direct", "full-access"]

    public static let confirmTitle = "Share directly"
    public static let cancelTitle = "Cancel"
    /// The line beside the Direct choice in the sheet.
    public static let caption = "Works in your folder itself. Changes are not reviewed."

    /// True when the choice shares the folder itself.
    public static func impliesDirect(_ choice: NewRunChoice) -> Bool {
        if choice.filesystemMode == .direct { return true }
        if let profile = choice.profile, directProfiles.contains(profile) { return true }
        return false
    }

    /// The folder in its canonical form: links resolved, no trailing slash.
    public static func canonical(_ folder: String) -> String {
        URL(fileURLWithPath: folder).resolvingSymlinksInPath().standardized.path
    }

    public static func confirmed(in defaults: UserDefaults) -> Set<String> {
        Set(defaults.stringArray(forKey: defaultsKey) ?? [])
    }

    /// True when the person must confirm before this run starts.
    public static func needsConfirmation(_ choice: NewRunChoice, defaults: UserDefaults) -> Bool {
        guard impliesDirect(choice), let folder = choice.folder else { return false }
        return !confirmed(in: defaults).contains(canonical(folder))
    }

    /// Remembers the folder so later runs do not ask again.
    public static func remember(folder: String, in defaults: UserDefaults) {
        var set = confirmed(in: defaults)
        set.insert(canonical(folder))
        defaults.set(set.sorted(), forKey: defaultsKey)
    }

    /// The name of the folder, for the title.
    public static func folderName(_ folder: String) -> String {
        let name = URL(fileURLWithPath: folder).lastPathComponent
        return name.isEmpty ? folder : name
    }

    public static func title(folder: String) -> String {
        "Share \(folderName(folder)) directly?"
    }

    /// Spec 3.11 with the product's name.
    public static func body(folder: String) -> String {
        "The agent will write \(folderName(folder)) directly. Changes appear in your folder "
            + "immediately, Aviary can't undo them, and files the agent writes, such as git hooks "
            + "or build scripts, can run on your Mac when your own tools use them."
    }

    /// Spec 9.13: what the share boundary does not stop.
    public static let symlinkNote =
        "Symlinks the agent plants in the project are followed by your own tools on the Mac."

    /// Plan section 3.
    public static let protectedNote =
        "Aviary keeps git hooks, .git/config and editor and agent settings read-only in the VM "
        + "and lists risky changes at the end. This stops mistakes, not an agent that tries to "
        + "get around it: use Direct mount only with an agent you trust."
}
