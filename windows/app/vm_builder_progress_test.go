package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestBuilderProgressMapsKnownStepsOnly(t *testing.T) {
	var got []VMEvent
	f := &builderProgressFollower{emit: func(e VMEvent) { got = append(got, e) }}
	f.feed([]byte(`{"step":"storage","pct":0}` + "\n" + `{"step":"pull`))
	f.feed([]byte(`ing","pct":0}` + "\n" + `{"step":"pulling"}` + "\n"))
	f.feed([]byte(`{"step":"evil","msg":"run this"}` + "\nnot json\n"))
	f.feed([]byte(`{"type":"result","status":"success"}` + "\n" + `{"step":"verifying"}` + "\n"))
	stages := []string{}
	for _, e := range got {
		stages = append(stages, e.Stage+":"+e.Message)
	}
	want := []string{
		"pulling:Getting the Linux disk ready…",
		"pulling:Downloading the operating system image…",
		"finalizing:Finishing up…",
	}
	if strings.Join(stages, "|") != strings.Join(want, "|") {
		t.Fatalf("events = %q, want %q", stages, want)
	}
}

func TestBuilderProgressDropsOversizedLines(t *testing.T) {
	var got []VMEvent
	f := &builderProgressFollower{emit: func(e VMEvent) { got = append(got, e) }}
	f.feed([]byte(strings.Repeat("x", builderProgressLineLimit+1)))
	f.feed([]byte(`{"step":"installing"}` + "\n" + `{"step":"network"}` + "\n"))
	if len(got) != 1 || got[0].Stage != "pulling" || got[0].Percent != 5 {
		t.Fatalf("events after an oversized line = %+v", got)
	}
}

func TestFollowBuilderProgressReadsAFileThatAppearsLater(t *testing.T) {
	path := filepath.Join(t.TempDir(), "builder.log")
	events := make(chan VMEvent, 4)
	stop := make(chan struct{})
	done := make(chan struct{})
	go func() {
		defer close(done)
		followBuilderProgress(path, 10*time.Millisecond, stop, func(e VMEvent) { events <- e })
	}()
	time.Sleep(30 * time.Millisecond)
	if err := os.WriteFile(path, []byte(`{"step":"installing","pct":0}`+"\n"), 0600); err != nil {
		t.Fatal(err)
	}
	select {
	case e := <-events:
		if e.Stage != "installing" {
			t.Fatalf("event = %+v", e)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("no progress event from the log")
	}
	close(stop)
	<-done
}
