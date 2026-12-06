import AviaryKit
import Foundation

/// The words of the menu bar panel's cards (B1), from data the app model already has.
public enum PanelSummary {
    /// The Runs card: the main value and the line under it.
    public static func runs(_ runs: [RunSummary], agentName: (String) -> String) -> (
        value: String, detail: String?
    ) {
        let running = runs.filter { $0.state == .running }.count
        let standby = runs.filter { $0.state == .paused }.count
        let value: String
        switch (running, standby) {
        case (0, 0): value = "None running"
        case (_, 0): value = "\(running) running"
        case (0, _): value = "\(standby) on standby"
        default: value = "\(running) running, \(standby) on standby"
        }
        let detail = newestActive(runs).map { "\($0.projectId) with \(agentName($0.agentId))" }
        return (value, detail)
    }

    /// The newest active run: the one the Runs card names and opens.
    public static func newestActive(_ runs: [RunSummary]) -> RunSummary? {
        runs.filter { Formatting.isActive($0.state) }.min { Formatting.newestFirst($0, $1) }
    }

    /// The Changes to review card's value.
    public static func review(count: Int) -> String {
        switch count {
        case 0: "Nothing to review"
        case 1: "1 change"
        default: "\(count) changes"
        }
    }

    /// The Base image card's value and line.
    public static func baseImage(
        state: BaseImageState?, isBuilding: Bool, buildLines: Int, error: String?
    ) -> (value: String, detail: String?) {
        if isBuilding || state == .building {
            return ("Building", buildLines > 0 ? "\(buildLines) log lines so far" : "Starting")
        }
        if let error { return ("Build failed", error) }
        switch state {
        case .current?, .building?: return ("Ready", nil)
        case .outOfDate?: return ("Ready", "A newer version can be built.")
        case .missing?, nil: return ("Missing", "Runs need a base image.")
        }
    }

    /// The Agents card: one line per agent, signed in or not. `stored` is nil before the
    /// credentials were read.
    public static func agents(_ agents: [SetupAgent], stored: [CredentialSummary]?) -> [String] {
        agents.map { agent in
            guard let stored else { return "\(agent.title): not checked yet" }
            let slots = Set(agent.slots)
            let signedIn = stored.contains { slots.contains($0.slot) && $0.hasSecret }
            return "\(agent.title): " + (signedIn ? "signed in" : "not signed in")
        }
    }

    /// The Disk card's value, as the Dashboard shows it.
    public static func disk(freeBytes: Int64?) -> String {
        freeBytes.map { "\(Formatting.byteSize($0)) free" } ?? "Unknown"
    }
}
