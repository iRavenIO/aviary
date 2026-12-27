import AviaryKit
import Foundation
import Testing

@testable import AviaryAppCore

/// The rows of a daemon of protocol 17 with the keys of the Ports and Firewall groups.
func firewallSettingRows(
    deny: [String]? = nil, addresses: [String]? = nil, countries: [String]? = nil,
    projectCountries: [String]? = nil, bypass: [String]? = nil, ports: [String]? = nil,
    projectPorts: [String]? = nil
) -> [RunSettingRow] {
    sampleSettingRows() + [
        RunSettingRow(
            key: "run.network.deny", values: deny, level: .project, savable: true,
            projectValues: deny),
        RunSettingRow(
            key: "run.network.blockAddresses", values: addresses, level: .project,
            savable: true, projectValues: addresses),
        RunSettingRow(
            key: "run.network.blockCountries", values: countries ?? ["KP"],
            level: projectCountries == nil ? .default : .project, savable: true,
            projectValues: projectCountries),
        RunSettingRow(
            key: "run.network.tlsPassthrough", values: bypass, level: .project, savable: true,
            projectValues: bypass),
        RunSettingRow(
            key: "run.ports", values: ports, level: .project, savable: true,
            projectValues: projectPorts ?? ports),
    ]
}

private let runId = "run_01HZX3K5M7N9P2Q4R6S8T0V2W4"

private func portEvent(
    id: Int, mac: Int, guest: Int, _ state: PortForwardState.State, _ why: String = ""
)
    -> Event
{
    var event = PortForwardState(
        runId: runId, macPort: mac, guestPort: guest, state: state, reason: why
    ).event(at: Int64(id))!
    event.id = id
    return event
}

private let countries = [
    RunSettingCountry(code: "KP", name: "North Korea"),
    RunSettingCountry(code: "RU", name: "Russia"),
    RunSettingCountry(code: "CI", name: "C\u{00F4}te d'Ivoire"),
]

@MainActor
@Suite struct RunSettingsListsTests {
    private func model(_ client: FakeRunSettingsClient) -> RunSettingsModel {
        RunSettingsModel(
            runId: runId, projectPath: "/Users/me/project", client: client, cpuRange: 1...10,
            memoryRange: 1...64)
    }

    @Test func theNewKeysHaveTheirOwnGroupsAndControls() async {
        let model = model(FakeRunSettingsClient(rows: firewallSettingRows()))
        await model.load()
        let sections = model.sections(choices: RunSettingChoices(countries: countries))
        // The fixture has no `auto.*` rows, so no Advice section (the case is gone).
        #expect(sections.map(\.group) == RunSettingGroup.allCases)
        let firewall = sections.first { $0.group == .firewall }
        #expect(
            firewall?.items.map(\.title) == [
                "Blocked domains", "Blocked addresses", "Blocked countries", "Bypass hosts",
            ])
        #expect(
            firewall?.items.map(\.control) == [
                .list(.hosts), .list(.addresses), .list(.countries), .list(.hosts),
            ])
        let blocked = firewall?.items.first { $0.key == .networkBlockCountries }
        #expect(blocked?.value == "North Korea (KP)")
        #expect(blocked?.level == "Default")
        #expect(sections.first { $0.group == .ports }?.items.map(\.control) == [.list(.ports)])
        #expect(
            sections.first { $0.group == .network }?.items.map(\.key) == [
                .networkMode, .networkAllow,
            ])
    }

    @Test func domainsAreAddedAndRemovedAsAWholeList() async {
        let client = FakeRunSettingsClient(rows: firewallSettingRows(deny: ["a.example"]))
        let model = model(client)
        await model.load()
        await model.addEntry(.networkDeny, "  *.tracker.example ")
        #expect(
            client.saves.last
                == SetProjectSettingRequest(
                    runId: runId, key: "run.network.deny",
                    values: ["a.example", "*.tracker.example"]))
        await model.removeEntry(.networkDeny, "a.example")
        #expect(client.saves.last?.values == ["*.tracker.example"])
        await model.removeEntry(.networkDeny, "*.tracker.example")
        #expect(client.saves.last?.key == "run.network.deny")
        #expect(client.saves.last?.values == nil)
        #expect(client.saves.count == 3)
    }

    @Test func theBlockListNoteFollowsTheNetworkMode() async {
        let allow = model(FakeRunSettingsClient(rows: firewallSettingRows(deny: ["a.example"])))
        await allow.load()
        #expect(allow.blockListNote == BlockListText.allowListNote)
        #expect(allow.blockListCount == 1)
        #expect(allow.canEditBlockList)
        var rows = firewallSettingRows()
        rows.removeAll { $0.key == "run.network.mode" }
        rows.append(
            RunSettingRow(key: "run.network.mode", value: "open", level: .project, savable: true))
        let open = model(FakeRunSettingsClient(rows: rows))
        await open.load()
        #expect(open.blockListNote == BlockListText.openNote)
        #expect(open.blockListCount == 0)
        #expect(!BlockListText.nextRun.contains("\u{2014}"))
    }

    @Test func aWrongHostOrADuplicateIsRefusedBeforeTheCall() async {
        let client = FakeRunSettingsClient(rows: firewallSettingRows(bypass: ["bank.example"]))
        let model = model(client)
        await model.load()
        await model.addEntry(.networkTLSPassthrough, "https://bank.example/")
        #expect(model.rowErrors[.networkTLSPassthrough]?.hasPrefix("This is not a host") == true)
        await model.addEntry(.networkTLSPassthrough, "bank.example")
        #expect(
            model.rowErrors[.networkTLSPassthrough]
                == "This entry is already in the list: bank.example.")
        #expect(client.saves.isEmpty)
        await model.addEntry(.networkTLSPassthrough, "pay.example")
        #expect(client.saves.last?.key == "run.network.tlsPassthrough")
        #expect(client.saves.last?.values == ["bank.example", "pay.example"])
        #expect(model.rowErrors[.networkTLSPassthrough] == nil)
    }

    @Test func addressesAreAddedAndRemoved() async {
        let client = FakeRunSettingsClient(rows: firewallSettingRows())
        let model = model(client)
        await model.load()
        await model.addEntry(.networkBlockAddresses, "203.0.113.0/24")
        #expect(client.saves.last?.key == "run.network.blockAddresses")
        #expect(client.saves.last?.values == ["203.0.113.0/24"])
        await model.addEntry(.networkBlockAddresses, "2001:db8::1")
        #expect(client.saves.last?.values == ["203.0.113.0/24", "2001:db8::1"])
        await model.addEntry(.networkBlockAddresses, "1.2.3.4 5.6.7.8")
        #expect(
            model.rowErrors[.networkBlockAddresses]?.hasPrefix("This is not an address") == true)
        #expect(client.saves.count == 2)
        await model.removeEntry(.networkBlockAddresses, "203.0.113.0/24")
        #expect(client.saves.last?.values == ["2001:db8::1"])
    }

    @Test func aRefusalOfTheDaemonShowsOnItsRow() async {
        let client = FakeRunSettingsClient(rows: firewallSettingRows())
        let model = model(client)
        await model.load()
        client.refuse(
            AviaryError(
                .invalidState,
                message: "run.network.blockAddresses was not saved: entry 1 is a private address."))
        await model.addEntry(.networkBlockAddresses, "10.0.0.1")
        #expect(
            model.rowErrors[.networkBlockAddresses]
                == "run.network.blockAddresses was not saved: entry 1 is a private address.")
        let items = model.sections(choices: RunSettingChoices()).flatMap(\.items)
        #expect(items.first { $0.key == .networkBlockAddresses }?.error != nil)
        #expect(items.first { $0.key == .networkDeny }?.error == nil)
        client.refuse(AviaryError(.invalidState, message: "run.ports was not saved: in use."))
        await model.addPort(macPort: "", guestPort: "3000")
        #expect(model.rowErrors[.ports] == "run.ports was not saved: in use.")
    }

    @Test func countriesStartFromTheDefaultAndAnEmptyListIsSent() async {
        let client = FakeRunSettingsClient(rows: firewallSettingRows())
        let model = model(client)
        await model.load()
        // The project does not set it yet: the list starts from the run's (the default KP).
        #expect(model.editableList(.networkBlockCountries) == ["KP"])
        await model.addCountry("RU")
        #expect(
            client.saves.last
                == SetProjectSettingRequest(
                    runId: runId, key: "run.network.blockCountries", values: ["KP", "RU"]))
        await model.removeEntry(.networkBlockCountries, "KP")
        #expect(client.saves.last?.values == ["RU"])
        await model.removeEntry(.networkBlockCountries, "RU")
        // An empty list is a saved value that lifts the default, never a removal (nil).
        #expect(client.saves.last?.values == [])
        #expect(client.saves.last?.key == "run.network.blockCountries")
        #expect(model.editableList(.networkBlockCountries) == [])
        let item = model.sections(choices: RunSettingChoices(countries: countries))
            .flatMap(\.items).first { $0.key == .networkBlockCountries }
        #expect(item?.savedNext == "Saved for the next start: None")
    }

    @Test func aSavedEmptyCountryListIsKept() async {
        let client = FakeRunSettingsClient(
            rows: firewallSettingRows(countries: [], projectCountries: []))
        let model = model(client)
        await model.load()
        #expect(model.editableList(.networkBlockCountries) == [])
        #expect(model.entries(.networkBlockCountries).isEmpty)
        await model.addCountry("kp")
        #expect(model.rowErrors[.networkBlockCountries] != nil)
        #expect(client.saves.isEmpty)
        await model.addCountry("KP")
        #expect(client.saves.last?.values == ["KP"])
    }

    @Test func countryEntriesCarryTheirNames() async {
        let model = model(
            FakeRunSettingsClient(rows: firewallSettingRows(countries: ["KP", "ZZ"])))
        await model.load()
        let entries = model.entries(.networkBlockCountries, countries: countries)
        #expect(entries.map(\.title) == ["North Korea (KP)", "ZZ"])
        #expect(entries.allSatisfy { $0.removable })
    }

    @Test func theCountryPickerSearchesNamesAndCodes() {
        let sorted = RunSettingCountries.list(names: [
            "RU": "Russia", "KP": "North Korea", "CI": "C\u{00F4}te d'Ivoire", "bad": "x",
        ])
        #expect(sorted.map(\.code) == ["CI", "KP", "RU"])
        #expect(RunSettingCountries.filter(sorted, query: "cote").map(\.code) == ["CI"])
        #expect(RunSettingCountries.filter(sorted, query: "ru").map(\.code) == ["RU"])
        #expect(RunSettingCountries.filter(sorted, query: "kp").map(\.code) == ["KP"])
        #expect(RunSettingCountries.filter(sorted, query: " ").count == 3)
    }

    @Test func portsAreAddedWithTheGuestPortAsTheDefaultMacPort() async {
        let client = FakeRunSettingsClient(rows: firewallSettingRows())
        let model = model(client)
        await model.load()
        await model.addPort(macPort: "", guestPort: "3000")
        #expect(
            client.saves.last
                == SetProjectSettingRequest(runId: runId, key: "run.ports", values: ["3000"]))
        await model.addPort(macPort: "8080", guestPort: "80")
        #expect(client.saves.last?.values == ["3000", "8080:80"])
        await model.addPort(macPort: "5000", guestPort: "5000")
        #expect(client.saves.last?.values == ["3000", "8080:80", "5000"])
        await model.removeEntry(.ports, "8080:80")
        #expect(client.saves.last?.values == ["3000", "5000"])
        await model.removeEntry(.ports, "3000")
        await model.removeEntry(.ports, "5000")
        #expect(client.saves.last?.values == nil)
    }

    @Test func aWrongPortIsRefusedBeforeTheCall() async {
        let client = FakeRunSettingsClient(rows: firewallSettingRows(ports: ["3000"]))
        let model = model(client)
        await model.load()
        await model.addPort(macPort: "", guestPort: "80")
        #expect(model.rowErrors[.ports] == RunSettingsText.lowMacPort)
        await model.addPort(macPort: "3000", guestPort: "4000")
        #expect(model.rowErrors[.ports] == "Mac port 3000 is already in the list.")
        await model.addPort(macPort: "x", guestPort: "4000")
        #expect(model.rowErrors[.ports] == RunSettingsText.notAPort)
        await model.addPort(macPort: "", guestPort: "70000")
        #expect(model.rowErrors[.ports] == RunSettingsText.notAPort)
        #expect(client.saves.isEmpty)
    }

    @Test func atMostSixteenPorts() async {
        let ports = (0..<16).map { "\(3000 + $0)" }
        let client = FakeRunSettingsClient(rows: firewallSettingRows(ports: ports))
        let model = model(client)
        await model.load()
        await model.addPort(macPort: "", guestPort: "4000")
        #expect(model.rowErrors[.ports] == RunSettingsText.tooMany(16))
        #expect(client.saves.isEmpty)
    }

    @Test func portRowsFollowTheStateEvents() async {
        let client = FakeRunSettingsClient(
            rows: firewallSettingRows(
                ports: ["3000", "8080:80", "9000"], projectPorts: ["3000", "8080:80", "7000"]))
        let model = model(client)
        await model.load()
        var events = [
            portEvent(id: 1, mac: 3000, guest: 3000, .listening),
            portEvent(id: 2, mac: 8080, guest: 80, .inUse, "the port is in use"),
        ]
        var rows = model.portEntries(events: events)
        #expect(
            rows.map(\.title) == [
                "3000 \u{2192} 3000", "8080 \u{2192} 80", "9000 \u{2192} 9000",
                "7000 \u{2192} 7000",
            ])
        #expect(
            rows.map(\.note) == [
                "Listening", "In use: the port is in use", "No state yet", "From the next start",
            ])
        #expect(rows.map(\.isProblem) == [false, true, false, false])
        #expect(rows.map(\.removable) == [true, true, false, true])
        events += [
            portEvent(id: 3, mac: 3000, guest: 3000, .closed),
            portEvent(id: 4, mac: 9000, guest: 9000, .failed, "permission denied"),
        ]
        rows = model.portEntries(events: events.reversed())
        #expect(rows[0].note == "Closed")
        #expect(rows[2].note == "Failed: permission denied")
        #expect(rows[2].isProblem)
        // A state of another run is not taken.
        var other = PortForwardState(
            runId: "run_01HZX3K5M7N9P2Q4R6S8T0V2W5", macPort: 3000, guestPort: 3000,
            state: .failed
        ).event(at: 9)!
        other.id = 9
        #expect(model.portEntries(events: events + [other])[0].note == "Closed")
    }

    @Test func theReasonWordsOfTheNetworkTab() {
        #expect(NetworkReasonText.words("firewall-address") == "Blocked by address rule")
        #expect(NetworkReasonText.words("bypass") == "Bypassed, not inspected")
        #expect(NetworkReasonText.words("firewall-country: KP") == "Blocked by country rule: KP")
        #expect(
            NetworkReasonText.words(
                "firewall-country: KP", name: { $0 == "KP" ? "North Korea" : nil })
                == "Blocked by country rule: North Korea (KP)")
        #expect(NetworkReasonText.words("firewall-country") == "Blocked by country rule")
        #expect(NetworkReasonText.words("firewall-country: <x>") == "Blocked by country rule")
        #expect(NetworkReasonText.words("denied by rule 4") == "denied by rule 4")
    }

    @Test func theNetworkRowShowsTheReasonInWords() {
        let event = Event(
            runId: RunID(rawValue: runId)!, id: 5, ts: 1, kind: .blocked, source: .hostGateway,
            trust: .host, summary: "blocked", status: .blocked,
            attrs: .object(["reason": .string("firewall-country: KP"), "host": .string("x.kp")]))
        #expect(EventRows.networkRow(event).reason == "Blocked by country rule: KP")
    }
}
