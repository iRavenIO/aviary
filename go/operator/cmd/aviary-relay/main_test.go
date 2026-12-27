package main

import "testing"

func TestOptions(t *testing.T) {
	if _, _, err := options(nil); err == nil {
		t.Error("a relay for everybody starts")
	}
	_, r, err := options([]string{"--client-range=192.0.2.10/32"})
	if err != nil {
		t.Fatal(err)
	}
	// One client must not take all places of a run.
	if r.MostClient != 16 || r.MostClient >= r.MostEach || r.MostEach >= r.Most {
		t.Errorf("%d for a client, %d for a run, %d in all", r.MostClient, r.MostEach, r.Most)
	}
}
