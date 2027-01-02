package agentdef

import (
	_ "embed"
	"fmt"
	"strings"
)

// Facts are what the guide and the subagents of a run say about it. The texts are those of the Mac's daemon
// (AgentGuide.swift, SubagentFiles.swift), without what a run on a cluster does not have: a shared folder, containers,
// a browser, ports of a Mac and questions to a person.
type Facts struct {
	Folder    string // the working folder
	NoNetwork bool   // otherwise the allowed hosts answer
	// SkipPermissions: the agent asks nobody before it uses a tool.
	SkipPermissions bool
	// HookSet: long output is saved to a file, and a long file is not read whole.
	HookSet bool
	// Fold is off, rules or model.
	Fold      string
	Subagents bool
}

// The folds of finished turns (run.agent.fold).
const (
	FoldOff   = "off"
	FoldRules = "rules"
	FoldModel = "model"
)

// inBox puts the words for a box on a cluster in the place of those for a virtual machine on a Mac.
var inBox = strings.NewReplacer("a Linux virtual machine", "a Linux container", "virtual machine", "container",
	"Nothing you install reaches the Mac", "Nothing you install reaches the person", "before they reach the Mac", "before they use them",
	"outside the VM", "outside the container", "the VM of this run", "the container of this run")

// Guidance makes the guide of the run and, with f.Subagents, its subagents and the skill that goes with them. It is empty
// for an agent whose guide is no file of root.
func (d *Definition) Guidance(f Facts) []File {
	files := d.guidance(f)
	for i := range files {
		files[i].Content = []byte(inBox.Replace(string(files[i].Content)))
	}
	return files
}

// guidance has the words of the Mac, so that one test holds both to the same text.
func (d *Definition) guidance(f Facts) []File {
	if !strings.HasPrefix(d.GuidePath, "/") {
		return nil
	}
	f.Subagents = f.Subagents && d.HasSubagents()
	files := []File{{Path: d.GuidePath, Content: []byte(guide(f))}}
	if !f.Subagents {
		return files
	}
	for _, name := range []string{"reader", "runner", "builder", "reviewer", "builder-long", "reviewer-long"} {
		files = append(files, File{Path: strings.ReplaceAll(d.Files.Subagents, "{name}", name), Content: []byte(subagent(name, f))})
	}
	saved := ""
	if f.HookSet {
		saved = " A long output of a command that succeeds is saved to a file by itself; a command that may" +
			" fail you send to a file yourself (`cmd > file 2>&1`), then grep it." +
			" Only `reader` may read a long file whole. The main agent reads a range or asks `reader`."
	}
	return append(files, File{Path: strings.ReplaceAll(d.Files.Skill, "{name}", "aviary-work"), Content: []byte(strings.Replace(skill, "{saved}", saved, 1))})
}

// HasSubagents says whether the agent has a place for Aviary's subagents.
func (d *Definition) HasSubagents() bool {
	return strings.HasPrefix(d.GuidePath, "/") && d.Files != nil && d.Files.Subagents != "" && d.Files.Skill != ""
}

//go:embed texts/aviary-work.md
var skill string

func guide(f Facts) string {
	asks := "Tool calls ask the person first, unless a rule allows them."
	if f.SkipPermissions {
		asks = "Tool calls run without asking the person."
	}
	b := &strings.Builder{}
	say := func(lines ...string) { b.WriteString(strings.Join(lines, "\n") + "\n") }
	say("# Where you run (Aviary)", "",
		"You run inside a Linux virtual machine that Aviary made for this run. It is yours to",
		"change. Nothing you install reaches the Mac.", asks,
		"", "## What you may do", "", mayDo(f), "", "## Where the files are", "", files(f))
	if f.Fold == FoldRules || f.Fold == FoldModel {
		say("Aviary may replace finished turns of this conversation with a summary. Keep the",
			"task's state (goal, decisions, open steps, files) in the notes file",
			"`~/.aviary/task/state.md`", "and read it when a summary appears.")
	}
	if f.HookSet {
		say("A long output of a command that succeeds is saved to a file; the result gives its path, start and end.",
			"A command that may fail with a long output you send to a file yourself (`cmd > file 2>&1`), then grep it.")
	}
	say("", "## How to ask", "", howToAsk(f), "", "## Secrets", "", secrets)
	if f.Subagents {
		say("", "## How to work", "",
			"Understand the task and split it into small tasks.",
			"Give reading of files and logs to `reader`, and running of tests and long commands to",
			"`runner`. Give each small task to `builder` with a brief that names the goal, the files",
			"and lines, the output and the limits. Keep one writer at a time.",
			"Send consecutive tasks to the same subagent with `SendMessage`. Use `builder-long` or",
			"`reviewer-long` only when you need the same subagent again after a gap of 5 to 60 minutes.",
			"After the last task of a feature, ask `reviewer` once. Send its faults to the same builder,",
			"then send the same reviewer the list and ask it to check only the fixes.",
			"Run only the tests of what changed. Rerun a failed test alone; fix a flaky test yourself.",
			"Start commands that take minutes in the background, and run the long checks together at",
			"the end.")
		if f.HookSet {
			say("A whole-file read of a long file is refused: read a range, or ask `reader`.")
		}
		say("The skill `aviary-work` has the details.")
	}
	if f.Fold == FoldModel {
		say("", "## Turn summary", "",
			"End every answer with a section that starts with the line `Turn summary:` and has",
			"at most 8 lines: what was asked, what you did, files changed, decisions, what is",
			"open. Aviary uses it as the summary of the turn.")
	}
	return b.String()
}

func mayDo(f Facts) string {
	network := "Network: only allowed hosts answer. A name that does not resolve or a 403 from the\n" +
		"proxy means the host is not allowed. It is a rule, not a fault.\n"
	if f.NoNetwork {
		network = "Network: there is no network.\n"
	}
	return "Root: you have no sudo and no root password. Install tools in your home folder\n" +
		"(for example with pip --user or npm --prefix). When you need a system package, say\n" +
		"which one; the person adds it to the run's image.\n" + network +
		"Do not try to get around a block: no other DNS server, no tunnel, no proxy, no change\n" +
		"to the network setup. Ask instead."
}

func files(f Facts) string {
	return "The project is at " + f.Folder + ". It is a copy of the person's project.\n" +
		"The person reviews your changes before they reach the Mac."
}

func howToAsk(f Facts) string {
	ssh := "No SSH key is available in this run; use HTTPS for Git."
	if f.NoNetwork {
		ssh = "No SSH key is available in this run."
	}
	return "When you need a blocked host, say which host and why; the person can allow it.\n" + ssh
}

const secrets = "Secrets are held outside the VM. An API key you see here is a placeholder; that is\nexpected."

// subagent is the definition of one of Aviary's subagents.
func subagent(name string, f Facts) string {
	kind, long := strings.CutSuffix(name, "-long")
	var about, model, effort, tools, body string
	report := "Report in at most 200 words. Put details in a file and return its path.\n" +
		"Long output goes to a file in the system temp folder (`/tmp`), never into your answer.\n"
	where := "\nWhere you run: inside the VM of this run. The sections below tell what you may do,\n" +
		"where the files are, how to ask and what to do about secrets.\n" +
		"\n## What you may do\n\n" + mayDo(f) + "\n\n## Where the files are\n\n" + files(f) +
		"\n\n## How to ask\n\n" + howToAsk(f) + "\n\n## Secrets\n\n" + secrets + "\n\n"
	switch kind {
	case "reader":
		about, model, effort, tools = "Reads files, logs and command output and answers a question about them in a few lines.", "haiku", "low", "Read, Grep, Glob, Write"
		body = "You read files, logs and command output and answer the question you were given.\n" +
			"Read only what the question needs. Do not change any project file. You may write a\n" +
			"file only to hold long output.\n" +
			"Answer in at most 15 lines. Name each finding with its file and line.\n" +
			"Write long output to a file and return its path.\n"
		if f.HookSet {
			body += "You may read whole files; the main agent cannot read a long file whole.\n"
		}
		body += report
	case "runner":
		about, model, effort, tools = "Runs tests, builds and other long commands and reports only the result and the failures.", "haiku", "low", "Bash, Read, Grep, Glob, Write"
		body = "You run the commands you were given, such as tests and builds, and report the result.\n" +
			"Change nothing except the output files you write. Do not edit project files.\n" +
			"Send each command's output to a file. Report the status line, the counts, each\n" +
			"failure, and the last 40 lines of the output.\n" +
			"Write long output to a file and return its path.\n"
		if f.HookSet {
			body += "A long output of a command that succeeds is saved by itself; the result gives its\n" +
				"path. A command that may fail, such as a test, you send to a file yourself\n" +
				"(`cmd > file 2>&1`). Search that file\n" +
				"with grep for the failures; report the path, the status line, the counts and the\n" +
				"failing lines.\n"
		}
		body += report
	case "builder":
		about, model, effort, tools = "Makes one small change to the project from a brief that names the goal, the files and the limits.", "sonnet", "medium", "Read, Edit, Write, Grep, Glob, Bash"
		body = "You make the change the brief describes and nothing more. Read only the files and\n" +
			"lines the brief names, and edit only the files it lists. If the task cannot be done\n" +
			"as written, do the rest and say what is blocked.\n" +
			"Run the tests of what you changed and report their result.\n" + where +
			"Report: files changed, commands run with their result, what you did not do, and any\n" +
			"doubt. At most 200 words; details go in a file whose path you return.\n" +
			"Long output goes to a file in the system temp folder (`/tmp`).\n"
	default:
		about, model, effort, tools = "Reviews finished work once and reports the faults; it changes no project file.", "opus", "medium", "Read, Grep, Glob, Bash"
		body = "You review the finished work once and report its faults. Change no project file.\n" +
			"Check the work against its brief: correctness, edge cases, security, tests that\n" +
			"would catch a fault. Run commands only to read or to test.\n" +
			"If you are asked to check fixes, check only that the faults are fixed and that the\n" +
			"fixes added no new fault.\n" + where +
			"Report: the report is your whole answer, at most 300 words. List every fault with\n" +
			"its file and line and why it is a fault, the most serious first, or say \"none\".\n"
	}
	head := fmt.Sprintf("---\nname: %s\ndescription: %s\nmodel: %s\neffort: %s\ntools: %s\n", name, about, model, effort, tools)
	if long {
		head += "experimental:\n  cacheTtl: 1h\n"
	}
	return head + "---\n" + body
}
