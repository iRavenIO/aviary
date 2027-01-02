package main

import (
	"context"
	"encoding/json"
	"errors"
	"io/fs"
	"slices"
	"strconv"
	"strings"

	"github.com/iRavenIO/aviary/go/client"
	"github.com/iRavenIO/aviary/go/files/live"
	"github.com/iRavenIO/aviary/go/record"
)

// mostShown are the names of files that one message has.
const mostShown = 10

// liveWarning is what the person reads before the run is made. It is what the Mac says for a Direct mount.
const liveWarning = `Live copy: the agent will write %q directly. Changes appear in your folder as it works, without a review.
It can change each file there, also one that runs on this machine later, such as a Makefile. Files that often hold secrets, %s and the
settings and hooks of Git stay on their side. Use it only with an agent you trust. What was there before is kept in %q.`

func (c *command) warnLive(k *client.KeptFolder) {
	c.screen.say(liveWarning, k.Dir, strings.Join(k.Exclude, ", "), k.State)
}

// openFolder takes the folder for the line, and says what waits for the person. whole says whether the last changes of the run came.
func (c *command) openFolder(ctx context.Context, kept client.KeptLine, file string) (f *client.Folder, whole func() bool, err error) {
	var said []string
	f, err = kept.Folder.Open(ctx, func(s live.Status) {
		now := waiting(s)
		if !slices.Equal(now, said) {
			for _, text := range now {
				c.screen.say("%s", text)
			}
			if len(now) > 0 {
				c.screen.say("aviary-run files --choose mac|run %s decides", file)
			}
			said = now
		}
	})
	if err != nil {
		return nil, nil, err
	}
	c.screen.say("%q is a live copy of the folder of run %s; stop this with Ctrl-C, and the run stands still", kept.Folder.Dir, kept.Run)
	return f, func() bool { s, err := live.ReadStatus(kept.Folder.State); return err == nil && s.Done }, nil
}

// waiting says what a person has to decide.
func waiting(s live.Status) (texts []string) {
	for _, w := range []struct {
		paths []string
		text  string
	}{
		{s.Conflicts, "changed here and in the run, and each side keeps its own version: "},
		{s.RunDeletes, "the run deleted this, and it is still here: "},
		{s.MacDeletes, "you deleted this here, and the run still has it: "},
	} {
		if len(w.paths) > 0 {
			texts = append(texts, w.text+names(w.paths))
		}
	}
	return texts
}

// names shows the first of some paths. They come from a run, so each is quoted.
func names(paths []string) string {
	var out []string
	for _, p := range paths[:min(len(paths), mostShown)] {
		out = append(out, record.Quote(p))
	}
	text := strings.Join(out, ", ")
	if more := len(paths) - mostShown; more > 0 {
		text += " and " + strconv.Itoa(more) + " more"
	}
	return text
}

// files shows the state of a live copy, decides what waits, or gives the folder back what it had.
func (c *command) files(ctx context.Context, args []string) (int, error) {
	if len(args) == 0 {
		return exitUsage, wrongf("give the file that create wrote with --line")
	}
	kept, err := keptLine(args[0])
	if err != nil {
		return exitUsage, err
	}
	paths := args[1:]
	switch {
	case kept.Folder == nil:
		return exitUsage, wrongf("the run was not made with --live")
	case c.undo && c.choose != "", c.choose == "" && len(paths) > 0:
		return exitUsage, wrongf("give --choose mac or --choose run with the paths, or --undo alone")
	case c.undo:
		stays, err := kept.Folder.Undo(ctx)
		if err != nil {
			return exitUnavailable, err
		}
		c.screen.say("%q has again what was there before the run changed it", kept.Folder.Dir)
		if len(stays) > 0 {
			c.screen.say("these were changed later and stay: %s; what was there is in %q", names(stays), kept.Folder.State+"/before")
		}
		return exitGood, nil
	case c.choose != "":
		if err := live.Choose(kept.Folder.State, c.choose, paths); err != nil {
			return exitUsage, wrong{err}
		}
		c.screen.say("it holds as soon as the line stands")
		return exitGood, nil
	}
	s, err := live.ReadStatus(kept.Folder.State)
	if errors.Is(err, fs.ErrNotExist) {
		return exitUnavailable, errors.New("the copy has not begun: aviary-run line holds it")
	}
	if err != nil {
		return exitUnavailable, err
	}
	if c.json {
		b, err := json.Marshal(s)
		if err != nil {
			return exitFailed, err
		}
		c.screen.answer("%s", b)
		return exitGood, nil
	}
	c.screen.answer("%d files; %d changes came from the run, %d went to it; compared last at %s", s.Files, s.Took, s.Gave, s.At.Local().Format("15:04:05"))
	for _, text := range waiting(s) {
		c.screen.answer("%s", text)
	}
	left := make([]string, 0, len(s.Left))
	for p := range s.Left {
		left = append(left, p)
	}
	slices.Sort(left)
	for _, p := range left[:min(len(left), mostShown)] {
		c.screen.answer("stays on its side: %s, since %s", record.Quote(p), record.Quote(s.Left[p]))
	}
	if more := len(left) - mostShown; more > 0 {
		c.screen.answer("and %d more stay on their side", more)
	}
	return exitGood, nil
}
