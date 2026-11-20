package provision

import (
	"bytes"
	"context"
	"errors"
	"os/exec"

	"gitlab.com/koushamad/aviary/guest/linux/internal/disk"
)

// Command is the real runner of the guest's other packages: manifest, clean,
// disk and rosetta each take a Runner with this method.
//
// Run returns the command's standard output, or its standard output and
// standard error together when Combined is set. A command that ran and
// exited non-zero gives a *disk.ExitError with the exit code and the
// command's error output (or the combined output); disk reads the code from
// it. Any other failure, for example a command that is not installed, is
// returned as it is.
type Command struct {
	// Combined returns standard error with standard output, in the order
	// written. disk needs this: growpart reports NOCHANGE on either stream.
	Combined bool
}

// Run runs name with args and waits for it.
func (c Command) Run(ctx context.Context, name string, args ...string) ([]byte, error) {
	cmd := exec.CommandContext(ctx, name, args...)
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	if c.Combined {
		cmd.Stderr = &stdout
	} else {
		cmd.Stderr = &stderr
	}
	err := cmd.Run()
	if err == nil {
		return stdout.Bytes(), nil
	}
	var ee *exec.ExitError
	if errors.As(err, &ee) && ee.ExitCode() >= 0 {
		output := stderr.String()
		if c.Combined {
			output = stdout.String()
		}
		return stdout.Bytes(), &disk.ExitError{Code: ee.ExitCode(), Output: output}
	}
	return stdout.Bytes(), err
}
