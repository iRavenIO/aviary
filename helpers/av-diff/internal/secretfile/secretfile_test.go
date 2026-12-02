package secretfile

import "testing"

func TestHoldsToken(t *testing.T) {
	cases := []struct {
		name, file, content string
		want                bool
	}{
		{"npmrc scoped token", ".npmrc", "registry=https://r.example/\n//r.example/:_authToken=abc\n", true},
		{"npmrc auth", ".npmrc", "_auth = dXNlcjpwYXNz\n", true},
		{"npmrc password", "pkg/.npmrc", "//r.example/:_password=cGFzcw==\n", true},
		{"npmrc env token", ".npmrc", "//r.example/:_authToken=${NPM_TOKEN}\n", true},
		{"npmrc no token", ".npmrc", "registry=https://r.example/\nsave-exact=true\n", false},
		{"npmrc comment", ".npmrc", "# _authToken=abc\n; _auth=x\n", false},
		{"npmrc value only", ".npmrc", "note=_authToken\n", false},
		{"npmrc crlf", ".npmrc", "always-auth=true\r\n_authToken=abc\r\n", true},
		{"npmrc bom", ".npmrc", "\xEF\xBB\xBF_authToken=abc", true},
		{"npmrc upper name", ".NPMRC", "_authToken=abc\n", true},
		{"pypirc password", ".pypirc", "[pypi]\nusername = __token__\npassword = pypi-abc\n", true},
		{"pypirc colon", ".pypirc", "[pypi]\n  password: pypi-abc\n", true},
		{"pypirc no password", ".pypirc", "[distutils]\nindex-servers = pypi\n", false},
		{"yarnrc token", ".yarnrc.yml", "npmScopes:\n  acme:\n    npmAuthToken: \"abc\"\n", true},
		{"yarnrc ident", ".yarnrc.yml", "npmAuthIdent: user:pass\n", true},
		{"yarnrc token with equals", ".yarnrc.yml", "npmAuthToken: abc==\n", true},
		{"yarnrc quoted key", ".yarnrc.yml", "\"npmAuthToken\": abc\n", true},
		{"yarnrc clean", ".yarnrc.yml", "nodeLinker: node-modules\nnpmRegistryServer: \"https://r.example\"\n", false},
		{"other name", "config.ini", "password = x\n", false},
		{"prefixed name", "my.npmrc", "_authToken=x\n", false},
		{"yarnrc yaml variant", ".yarnrc.yaml", "npmAuthToken: x\n", false},
		{"empty", ".npmrc", "", false},
		{"longer key", ".npmrc", "_authTokenX=abc\n", false},
	}
	for _, c := range cases {
		if got := HoldsToken(c.file, []byte(c.content)); got != c.want {
			t.Errorf("%s: HoldsToken(%q) = %v, want %v", c.name, c.file, got, c.want)
		}
	}
}
