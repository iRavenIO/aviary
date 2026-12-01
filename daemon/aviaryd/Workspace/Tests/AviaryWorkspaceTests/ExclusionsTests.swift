import Darwin
import Foundation
import Testing

@testable import AviaryWorkspace

@Suite struct ExclusionsTests {
    private func apply(_ tree: TempTree, extra: [String] = []) throws -> [ExcludedFile] {
        let fd = tree.descriptor()
        defer { close(fd) }
        return try Exclusions(extraPatterns: extra).apply(to: fd)
    }

    @Test func builtInNames() {
        let excluded = [
            ".env", ".env.local", ".env.production", ".ENV", "a.pem", "server.key", "x.p12",
            "x.pfx", "x.jks", "x.keystore", "id_rsa", "id_rsa.pub", "id_ecdsa", "id_ed25519",
            "id_ed25519.pub", ".netrc", ".git-credentials", "CERT.PEM",
        ]
        for name in excluded { #expect(Exclusions.builtInReason(forName: name) != nil, "\(name)") }
        let kept = [
            ".env.example", ".env.sample", ".env.template", "environment.ts", "env", "keys.txt",
            "key", "README.md", "pem", ".envrc", "notes.pem.txt",
        ]
        for name in kept { #expect(Exclusions.builtInReason(forName: name) == nil, "\(name)") }
    }

    @Test func npmrcAuthTokens() {
        func token(_ text: String) -> Bool {
            Exclusions.hasAuthToken(fileName: ".npmrc", text: text)
        }
        #expect(token("//registry.npmjs.org/:_authToken=abc123\n"))
        #expect(token("registry=https://x\n_auth = dXNlcjpwYXNz\n"))
        #expect(token("//host/:_password=c2VjcmV0\n"))
        #expect(!token("registry=https://registry.npmjs.org/\nsave-exact=true\n"))
        #expect(!token("//registry.npmjs.org/:_authToken=${NPM_TOKEN}\n"))
        #expect(!token("# _authToken=abc\n; _auth=abc\n"))
        #expect(!token("//registry.npmjs.org/:_authToken=\n"))
    }

    @Test func pypircAndYarnrcTokens() {
        #expect(
            Exclusions.hasAuthToken(
                fileName: ".pypirc", text: "[pypi]\nusername = __token__\npassword = pypi-AgEI\n"))
        #expect(!Exclusions.hasAuthToken(fileName: ".pypirc", text: "[pypi]\nusername = me\n"))
        #expect(
            Exclusions.hasAuthToken(
                fileName: ".yarnrc.yml", text: "npmRegistries:\n  x:\n    npmAuthToken: abc\n"))
        // Since finding L1 the key as text is enough, an environment reference included.
        #expect(
            Exclusions.hasAuthToken(
                fileName: ".yarnrc.yml",
                text: "npmAuthToken: \"${YARN_TOKEN}\"\nnodeLinker: node-modules\n"
            ))
        #expect(
            !Exclusions.hasAuthToken(
                fileName: ".yarnrc.yml", text: "npmPassword: \"${YARN_PASS}\"\n"))
        #expect(!Exclusions.hasAuthToken(fileName: "other", text: "_authToken=abc"))
    }

    @Test func removesExcludedFilesAtAnyDepthAndReportsThem() throws {
        let tree = try TempTree()
        try tree.write(".env", "SECRET=1")
        try tree.write(".env.example", "SECRET=")
        try tree.write("app/.env.local", "SECRET=2")
        try tree.write("app/certs/site.pem", "pem")
        try tree.write("id_rsa", "key")
        try tree.write("src/main.swift", "code")
        try tree.write("home/.netrc", "machine x password y")
        let found = try apply(tree)
        #expect(
            found.map(\.path) == [
                ".env", "app/.env.local", "app/certs/site.pem", "home/.netrc", "id_rsa",
            ])
        #expect(tree.read(".env.example") == "SECRET=")
        #expect(tree.read("src/main.swift") == "code")
        #expect(tree.isFolder("app/certs"))
        #expect(!tree.exists(".env"))
    }

    @Test func npmrcIsKeptWithoutATokenAndRemovedWithOne() throws {
        let tree = try TempTree()
        try tree.write("a/.npmrc", "registry=https://x/\n")
        try tree.write("b/.npmrc", "//x/:_authToken=secret\n")
        try tree.write("c/.pypirc", "[pypi]\npassword = pypi-x\n")
        try tree.write("d/.yarnrc.yml", "npmAuthToken: abc\n")
        let found = try apply(tree)
        #expect(found.map(\.path) == ["b/.npmrc", "c/.pypirc", "d/.yarnrc.yml"])
        #expect(tree.exists("a/.npmrc"))
    }

    @Test func anAuthFileThatCannotBeReadCountsAsHoldingAToken() throws {
        let tree = try TempTree()
        try tree.write(".npmrc", "registry=https://x/\n", mode: 0o000)
        #expect(try apply(tree).map(\.path) == [".npmrc"])
        try tree.write("big/.npmrc", String(repeating: "# c\n", count: 400_000))
        #expect(try apply(tree).map(\.path) == ["big/.npmrc"])
    }

    // MARK: Negative tests

    @Test func aLinkWithAnExcludedNameIsRemovedAndNotFollowed() throws {
        let victim = try TempTree("victim")
        try victim.write("secret", "keep me")
        let tree = try TempTree()
        try tree.link(".env", to: victim.full("secret"))
        try tree.link("deploy.pem", to: "/Users/someone/.ssh/id_rsa")
        let found = try apply(tree)
        #expect(found.map(\.path) == [".env", "deploy.pem"])
        #expect(!tree.exists(".env"))
        #expect(victim.read("secret") == "keep me")
    }

    @Test func aLinkedFolderIsNotEntered() throws {
        let outside = try TempTree("outside")
        try outside.write(".env", "outside secret")
        let tree = try TempTree()
        try tree.link("alias", to: outside.path)
        _ = try apply(tree)
        #expect(outside.read(".env") == "outside secret")
        #expect(tree.isLink("alias"))
    }

    @Test func gitFoldersAreNotEntered() throws {
        let tree = try TempTree()
        try tree.write(".git/objects/x.pem", "object")
        try tree.write("sub/.git/id_rsa", "inside")
        #expect(try apply(tree).isEmpty)
        #expect(tree.exists(".git/objects/x.pem"))
    }

    @Test func extraPatternsFromRunSecurityExclude() throws {
        let tree = try TempTree()
        try tree.write("secrets.json", "x")
        try tree.write("a/secrets.json", "x")
        try tree.write("config/prod.yml", "x")
        try tree.write("other/prod.yml", "x")
        try tree.write("private/data/x", "x")
        try tree.write("keep.txt", "x")
        let found = try apply(tree, extra: ["secrets.json", "/config/prod.yml", "private"])
        #expect(
            found.map(\.path) == ["a/secrets.json", "config/prod.yml", "private", "secrets.json"])
        #expect(tree.exists("other/prod.yml"))
        #expect(tree.exists("keep.txt"))
        #expect(found.first?.reason.contains("secrets.json") == true)
    }

    // MARK: Review fixes (L1, L5)

    @Test func yarnrcWithTheKeyAnywhereAsTextIsExcluded() {
        for text in [
            "\"npmAuthToken\": abc\n",
            "npmScopes: {org: {npmAuthToken: abc}}\n",
            "'npmAuthIdent': 'u:p'\n",
            "npmAuthToken: \"${YARN_TOKEN}\"\n",
            "NPMAUTHTOKEN: abc\n",
        ] {
            #expect(Exclusions.hasAuthToken(fileName: ".yarnrc.yml", text: text), "\(text)")
        }
        #expect(!Exclusions.hasAuthToken(fileName: ".yarnrc.yml", text: "nodeLinker: pnp\n"))
    }

    @Test func extraPatternsMatchWithoutRegardToCase() throws {
        let tree = try TempTree()
        try tree.write("Secrets.json", "x")
        try tree.write("A/SECRETS.JSON", "x")
        try tree.write("Config/Prod.yml", "x")
        try tree.write("Private/data/x", "x")
        try tree.write("keep.txt", "x")
        let found = try apply(tree, extra: ["secrets.json", "/config/prod.yml", "private"])
        #expect(
            found.map(\.path) == ["A/SECRETS.JSON", "Config/Prod.yml", "Private", "Secrets.json"])
        #expect(tree.exists("keep.txt"))
    }
}
