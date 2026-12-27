package core

import (
	"context"
	"database/sql"
	"encoding/base64"
	"errors"
	"fmt"
	"io"
	"net/url"
	"os"
	"path/filepath"

	"github.com/iRavenIO/aviary/go/core/crypt"
	"github.com/iRavenIO/aviary/go/record"
)

// A backup is a folder. The databases are encrypted in it, each with a key of its own that the installation's key
// wraps; the objects are the encrypted files of the store as they are. It has no seal key and not the
// installation's key, and is worth nothing without the latter.
const (
	fileManifest   = "backup.json"
	schemaManifest = "aviary-core-backup/v1"
	maxManifest    = 1 << 20
)

func partText(backup, name string) string { return "aviary-store/v1 backup " + backup + " " + name }

// Backup writes a copy of the core into a new folder, while the core works. The copy has at least what was
// confirmed when Backup began. The file backup.json comes last: without it the folder is no backup.
func (c *Core) Backup(ctx context.Context, folder string) (err error) {
	leave, err := c.enter()
	if err != nil {
		return err
	}
	defer leave()
	if err := os.Mkdir(folder, 0o700); err != nil {
		return err
	}
	if err := os.Mkdir(filepath.Join(folder, dirObjects), 0o700); err != nil {
		return err
	}
	between, err := os.MkdirTemp(c.Dir, prefixCopy)
	if err != nil {
		return err
	}
	defer func() { err = errors.Join(err, os.RemoveAll(between)) }()
	senders, err := c.state.senders()
	if err != nil {
		return err
	}
	// The order matters: what a record names was stored before it, and what the list names was written before it.
	// So the logs come first, then the list, then the objects, and each later one has all that the former needs.
	id := chance()
	parts := []record.Member{}
	add := func(from, name string) error {
		if err := c.roomForCopy(from); err != nil {
			return err
		}
		copied := filepath.Join(between, "copy.db")
		if err := copyDatabase(ctx, from, copied); err != nil {
			return err
		}
		key, err := encryptFile(copied, filepath.Join(folder, name))
		if err = errors.Join(err, os.Remove(copied)); err != nil {
			return err
		}
		parts = append(parts, record.Field(name, record.TextValue(base64.StdEncoding.EncodeToString(c.wrap.Wrap(key, partText(id, name))))))
		return nil
	}
	for _, sender := range senders {
		if err := add(c.path(dirSenders, sender, fileLog), logPart(sender)); err != nil {
			return err
		}
	}
	if err := add(c.path(fileState), fileState); err != nil {
		return err
	}
	if err := c.copyObjects(ctx, filepath.Join(folder, fileState), parts[len(parts)-1], id, between, folder); err != nil {
		return err
	}
	text, err := record.ObjectValue(record.Field("schema", record.TextValue(schemaManifest)), record.Field("id", record.TextValue(id)),
		record.Field("device_id", record.TextValue(c.sender)), record.Field("ts", record.WholeValue(c.Now().UnixMicro())),
		record.Field("parts", record.ObjectValue(parts...))).Canonical()
	if err != nil {
		return err
	}
	if err := syncFolder(folder); err != nil {
		return err
	}
	return errors.Join(writeNew(filepath.Join(folder, fileManifest), text), syncFolder(folder))
}

func logPart(sender string) string { return "log-" + sender + ".db" }

// copyObjects copies the objects that the copied list names.
func (c *Core) copyObjects(ctx context.Context, list string, part record.Member, id, between, folder string) error {
	wrapped, _ := part.Value.Text()
	raw, err := base64.StdEncoding.DecodeString(wrapped)
	if err != nil {
		return err
	}
	key, err := c.wrap.Unwrap(raw, partText(id, fileState))
	if err != nil {
		return err
	}
	plain := filepath.Join(between, "list.db")
	if err := decryptFile(list, plain, key); err != nil {
		return err
	}
	state, err := openState(plain)
	if err != nil {
		return err
	}
	ids, err := state.texts("SELECT id FROM objects")
	if err = errors.Join(err, state.db.Close()); err != nil {
		return err
	}
	for _, object := range ids {
		if err := errors.Join(ctx.Err(), c.alive()); err != nil {
			return err
		}
		err := copyFile(c.objectPath(object), filepath.Join(folder, dirObjects, object))
		if errors.Is(err, os.ErrNotExist) {
			// It was replaced or deleted since. The restore drops it from the list.
			continue
		}
		if err != nil {
			return err
		}
	}
	return syncFolder(filepath.Join(folder, dirObjects))
}

// copyDatabase writes one state of a database that others go on to write into a new file.
func copyDatabase(ctx context.Context, from, to string) error {
	// Without this SQLite would make an empty database where there is none.
	if _, err := os.Stat(from); err != nil {
		return err
	}
	query := url.Values{"_busy_timeout": {"30000"}, "_pragma": {"synchronous(FULL)"}}
	db, err := sql.Open("sqlite", (&url.URL{Scheme: "file", Path: from, RawQuery: query.Encode()}).String())
	if err != nil {
		return err
	}
	db.SetMaxOpenConns(1)
	_, err = db.ExecContext(ctx, "VACUUM INTO ?", to)
	return errors.Join(err, db.Close())
}

func copyFile(from, to string) error {
	source, err := os.Open(from)
	if err != nil {
		return err
	}
	defer func() { _ = source.Close() }()
	return createFile(to, func(w io.Writer) error {
		_, err := io.Copy(w, source)
		return err
	})
}

// createFile makes a new file and waits until the disk has it. After an error there is none.
func createFile(path string, f func(io.Writer) error) error {
	file, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return err
	}
	if err := errors.Join(f(file), file.Sync(), file.Close()); err != nil {
		return errors.Join(err, os.Remove(path))
	}
	return nil
}

func encryptFile(from, to string) (key []byte, err error) {
	source, err := os.Open(from)
	if err != nil {
		return nil, err
	}
	defer func() { _ = source.Close() }()
	err = createFile(to, func(file io.Writer) error {
		var w *crypt.Writer
		if w, key, err = crypt.NewWriter(file); err != nil {
			return err
		}
		if _, err := io.Copy(w, source); err != nil {
			return err
		}
		return w.Close()
	})
	return key, err
}

func decryptFile(from, to string, key []byte) error {
	source, err := os.Open(from)
	if err != nil {
		return err
	}
	defer func() { _ = source.Close() }()
	return createFile(to, func(file io.Writer) error {
		r, err := crypt.NewReader(source, key)
		if err != nil {
			return err
		}
		_, err = io.Copy(file, r)
		return err
	})
}

// Restored says what a restore found.
type Restored struct {
	// Sender is the one that wrote the backup. The core that starts on the folder is a new one and names it.
	Sender string
	// Missing are the objects that the backup's list names and that are not in it. They were replaced or deleted
	// while the backup was made, or somebody took them away. They are not in the list of the restored core.
	Missing int
}

// Restore makes a volume from a backup, in a folder that is empty or not there. It starts nothing and moves no
// mark. The core that [Open] starts on it is a new sender, since the old one may still live and has perhaps
// confirmed more than the backup has.
func Restore(ctx context.Context, folder, dir string, store StoreKey) (out Restored, err error) {
	keys, err := storeKeysOf(store)
	if err != nil {
		return out, err
	}
	text, err := readSmall(filepath.Join(folder, fileManifest), maxManifest)
	if err != nil {
		return out, fmt.Errorf("core: this is no whole backup: %w", err)
	}
	manifest, err := record.Parse(text, maxManifest)
	schema, _ := manifest.Get("schema").Text()
	id, _ := manifest.Get("id").Text()
	if err != nil || schema != schemaManifest {
		return out, errors.New("core: the file backup.json is not of this version")
	}
	if err := makeFolder(dir); err != nil {
		return out, err
	}
	if there, err := os.ReadDir(dir); err != nil {
		return out, err
	} else if len(there) > 0 {
		return out, fmt.Errorf("core: %s is not empty", dir)
	}
	half := filepath.Join(dir, fileHalf)
	if err := errors.Join(writeNew(half, nil), syncFolder(dir)); err != nil {
		return out, err
	}
	open := func(name, to string) error {
		wrapped, _ := manifest.Get("parts").Get(name).Text()
		raw, err := base64.StdEncoding.DecodeString(wrapped)
		if err != nil {
			return err
		}
		key, err := keys.wrap.Unwrap(raw, partText(id, name))
		if err != nil {
			return fmt.Errorf("core: the part %s of the backup: %w", name, err)
		}
		if err := decryptFile(filepath.Join(folder, name), to, key); err != nil {
			return fmt.Errorf("core: the part %s of the backup: %w", name, err)
		}
		return nil
	}
	if err := open(fileState, filepath.Join(dir, fileState)); err != nil {
		return out, err
	}
	state, err := openState(filepath.Join(dir, fileState))
	if err != nil {
		return out, err
	}
	defer func() { err = errors.Join(err, state.db.Close()) }()
	senders, err := state.senders()
	if err != nil {
		return out, err
	}
	for _, sender := range senders {
		if err := makeFolder(filepath.Join(dir, dirSenders, sender)); err != nil {
			return out, err
		}
		if err := open(logPart(sender), filepath.Join(dir, dirSenders, sender, fileLog)); err != nil {
			return out, err
		}
		if err := syncFolder(filepath.Join(dir, dirSenders, sender)); err != nil {
			return out, err
		}
	}
	if out.Missing, err = restoreObjects(ctx, state, folder, dir); err != nil {
		return out, err
	}
	own, there, err := state.own()
	if err != nil || !there {
		return out, errors.Join(err, errors.New("core: the backup is of no core"))
	}
	out.Sender = own.sender
	if err := state.exec("UPDATE core SET restored = 1"); err != nil {
		return out, err
	}
	return out, errors.Join(syncFolder(dir), os.Remove(half), syncFolder(dir))
}

func restoreObjects(ctx context.Context, state *state, folder, dir string) (missing int, err error) {
	ids, err := state.texts("SELECT id FROM objects")
	if err != nil {
		return 0, err
	}
	folders := map[string]bool{filepath.Join(dir, dirObjects): true}
	for _, object := range ids {
		if err := ctx.Err(); err != nil {
			return missing, err
		}
		if !isID(object) {
			return missing, errors.New("core: the list of the backup names no object")
		}
		to := filepath.Join(dir, dirObjects, object[:2])
		if err := os.MkdirAll(to, 0o700); err != nil {
			return missing, err
		}
		folders[to] = true
		err := copyFile(filepath.Join(folder, dirObjects, object), filepath.Join(to, object))
		if errors.Is(err, os.ErrNotExist) {
			missing++
			err = state.exec("DELETE FROM objects WHERE id = ?", object)
		}
		if err != nil {
			return missing, err
		}
	}
	for folder := range folders {
		if err := os.MkdirAll(folder, 0o700); err != nil {
			return missing, err
		}
		if err := syncFolder(folder); err != nil {
			return missing, err
		}
	}
	return missing, nil
}

func readSmall(path string, limit int64) ([]byte, error) {
	file, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer func() { _ = file.Close() }()
	text, err := io.ReadAll(io.LimitReader(file, limit+1))
	if err == nil && int64(len(text)) > limit {
		err = errors.New("the file is too large")
	}
	return text, err
}
