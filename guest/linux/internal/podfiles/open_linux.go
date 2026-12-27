package podfiles

import "golang.org/x/sys/unix"

// throughOnly opens a folder only to go on from it.
const throughOnly = unix.O_PATH
