package recordsqlite

import (
	"fmt"
	"path/filepath"
	"testing"

	"github.com/iRavenIO/aviary/go/record"
)

func TestSealsBetweenTwoRecords(t *testing.T) {
	store, _ := openLog(t, filepath.Join(t.TempDir(), "log.db"))
	must(t, store.Update(t.Context(), func(tx record.Tx) error {
		for _, seq := range []int{2, 9, 5, 5, 12} {
			if err := tx.AddSeal("a", fmt.Appendf(nil, `{"seq":%d}`, seq)); err != nil {
				return err
			}
		}
		// Of another run, and one that claims nothing.
		if err := tx.AddSeal("b", []byte(`{"seq":5}`)); err != nil {
			return err
		}
		return tx.AddSeal("a", []byte("damaged"))
	}))
	must(t, store.View(t.Context(), func(r record.Reader) error {
		for _, one := range []struct {
			after, last int64
			want        string
		}{{0, 12, "2 5 5 9 12 "}, {2, 9, "5 5 9 "}, {5, 5, ""}, {4, 5, "5 5 "}, {12, 99, ""}} {
			got := ""
			for seal, err := range r.SealsBetween("a", one.after, one.last) {
				if err != nil {
					return err
				}
				var seq int
				_, _ = fmt.Sscanf(string(seal), `{"seq":%d}`, &seq)
				got += fmt.Sprint(seq, " ")
			}
			if got != one.want {
				t.Errorf("after %d to %d: %q and not %q", one.after, one.last, got, one.want)
			}
		}
		return nil
	}))
}
