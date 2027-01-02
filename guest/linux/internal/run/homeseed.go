package run

import (
	"slices"
	"strings"

	"github.com/iRavenIO/aviary/guest/linux/internal/agentform"
	"github.com/iRavenIO/aviary/guest/linux/internal/proto"
)

// seedMode is the mode of a file the guest seeds. It belongs to the run's user, as
// every home file does, and only that user reads it.
const seedMode = "0600"

// homeFilesFor adds the seeds of the agent's form to the host's home files, so the agent stops on
// no first-run question. A seed holds the end of a placeholder at most, never a secret:
// no secret is in the VM. When the host sent a file at the same path (the browser server for
// Claude Desktop), both land in one file: the host's keys win, and the mode is the seed's. The seed
// names m.WorkingFolder, the folder the agent starts in; in a Direct mount run that is the Mac path,
// as the host sends it.
func homeFilesFor(m proto.ConfigureRun, rules []agentform.HomeFile) []proto.HomeFile {
	files := slices.Clone(m.HomeFiles)
	for _, rule := range rules {
		seed, ok := rule.SeedFor(m.Environment, m.WorkingFolder, m.Argv)
		if !ok {
			continue
		}
		i := slices.IndexFunc(files, func(h proto.HomeFile) bool { return h.Path == rule.Path })
		if i < 0 {
			files = append(files, proto.HomeFile{Path: rule.Path, Mode: seedMode, Data: seed})
			continue
		}
		merged, err := rule.WithSeed(seed, files[i].Data)
		if err != nil {
			continue // the host's file is not a JSON object: it is kept as sent
		}
		files[i] = proto.HomeFile{Path: rule.Path, Mode: seedMode, Data: merged}
	}
	return files
}

// homeRules are the rules of the agent's form, none without one.
func homeRules(data []byte) ([]agentform.HomeFile, error) {
	if len(data) == 0 {
		return nil, nil
	}
	form, err := agentform.Parse(data)
	if err != nil {
		return nil, err
	}
	return form.Home, nil
}

// ruleFor is the rule for the home file at path, nil when it is written whole.
func ruleFor(rules []agentform.HomeFile, path string) *agentform.HomeFile {
	i := slices.IndexFunc(rules, func(f agentform.HomeFile) bool { return f.Path == path })
	if i < 0 {
		return nil
	}
	return &rules[i]
}

// SeedHome writes what an agent needs in its home before its first start, for a run on a cluster. The caller has the
// rights of the agent and no others. A file that is there is joined, as on a Mac.
func SeedHome(home string, uid, gid int, environment []string, folder string, argv []string, form []byte) error {
	rules, err := homeRules(form)
	if err != nil {
		return err
	}
	variables := map[string]string{}
	for _, one := range environment {
		name, value, _ := strings.Cut(one, "=")
		variables[name] = value
	}
	files := homeFilesFor(proto.ConfigureRun{Environment: variables, WorkingFolder: folder, Argv: argv}, rules)
	return WriteHomeFiles(home, uid, gid, files, rules)
}
