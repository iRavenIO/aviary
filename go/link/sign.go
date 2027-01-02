package link

import (
	"encoding/binary"
	"fmt"
	"io"
)

// MaxSigned is the longest message on a SignChannel, without its length.
const MaxSigned = 64 << 10

// SignSocket is the SSH agent socket of a program that may ask for a signature.
const SignSocket = "/run/aviary/ssh-agent.sock"

// SignGitConfig has the settings of git for such a program: those of the image, and how a commit is signed.
const SignGitConfig = "/run/aviary/gitconfig"

// WriteSigned writes one message of an SSH agent. The sender does not end its side after it: the end of a side says that the
// question is no longer wanted.
func WriteSigned(w io.Writer, message []byte) error {
	if len(message) == 0 || len(message) > MaxSigned {
		return fmt.Errorf("link: a message of an SSH agent with %d bytes", len(message))
	}
	_, err := w.Write(append(binary.BigEndian.AppendUint32(make([]byte, 0, 4+len(message)), uint32(len(message))), message...))
	return err
}

// ReadSigned reads one message of an SSH agent.
func ReadSigned(r io.Reader) ([]byte, error) {
	var head [4]byte
	if _, err := io.ReadFull(r, head[:]); err != nil {
		return nil, err
	}
	n := binary.BigEndian.Uint32(head[:])
	if n == 0 || n > MaxSigned {
		return nil, refused("a message of an SSH agent with %d bytes", n)
	}
	message := make([]byte, n)
	_, err := io.ReadFull(r, message)
	return message, err
}
