import Testing

@testable import AviaryAppCore

@Suite struct ProjectNamesTests {
    @Test func theCodeGoes() {
        let names = ProjectNames(["pet-shop-0346a5", "notes-api-ef0eb5", "pet-shop-0346a5"])
        #expect(names.shown("pet-shop-0346a5") == "pet-shop")
        #expect(names.shown("notes-api-ef0eb5") == "notes-api")
    }

    @Test func twoProjectsOfOneNameKeepIt() {
        let names = ProjectNames(["web-0346a5", "web-ef0eb5", "api-111111"])
        #expect(names.shown("web-0346a5") == "web-0346a5")
        #expect(names.shown("web-ef0eb5") == "web-ef0eb5")
        #expect(names.shown("api-111111") == "api")
    }

    @Test func whatIsNoCodeStays() {
        let names = ProjectNames([String]())
        #expect(names.shown("notes-api") == "notes-api")
        #expect(names.shown("site-12345") == "site-12345")
        #expect(names.shown("site-0346A5") == "site-0346A5")
        #expect(names.shown("-0346a5") == "-0346a5")
    }
}
