package main

import (
	"bytes"
	"encoding/json"
	"io"
	"os"
	"time"
)

// builderStepEvents maps the helper's step names to app-authored progress.
// The guest chooses only which known step it is on; it never supplies text.
var builderStepEvents = map[string]VMEvent{
	"storage":       {Stage: "pulling", Percent: 2, Message: "Getting the Linux disk ready…"},
	"network":       {Stage: "pulling", Percent: 5, Message: "Connecting to the internet…"},
	"pulling":       {Stage: "pulling", Percent: 10, Message: "Downloading the operating system image…"},
	"installing":    {Stage: "installing", Percent: 40, Message: "Installing onto the Linux disk…"},
	"personalizing": {Stage: "installing", Percent: 85, Message: "Setting up your account…"},
	"verifying":     {Stage: "finalizing", Percent: 95, Message: "Finishing up…"},
}

const builderProgressLineLimit = 4096

// builderProgressFollower turns complete IPC records into events, once per
// step change. Oversized or unknown records are dropped.
type builderProgressFollower struct {
	partial  []byte
	skipping bool // inside an oversized line; drop through its newline
	last     string
	emit     func(VMEvent)
}

func (f *builderProgressFollower) feed(data []byte) {
	f.partial = append(f.partial, data...)
	for {
		i := bytes.IndexByte(f.partial, '\n')
		if i < 0 {
			if len(f.partial) > builderProgressLineLimit {
				f.partial, f.skipping = f.partial[:0], true
			}
			return
		}
		line := f.partial[:i]
		f.partial = f.partial[i+1:]
		if f.skipping || len(line) > builderProgressLineLimit {
			f.skipping = false
			continue
		}
		var record struct {
			Step string `json:"step"`
		}
		if json.Unmarshal(line, &record) != nil || record.Step == f.last {
			continue
		}
		if event, ok := builderStepEvents[record.Step]; ok {
			f.last = record.Step
			f.emit(event)
		}
	}
}

// followBuilderProgress polls the helper's IPC log until stop closes. The
// file appears only once QEMU opens the channel.
func followBuilderProgress(path string, interval time.Duration, stop <-chan struct{}, emit func(VMEvent)) {
	follower := &builderProgressFollower{emit: emit}
	var offset int64
	ticker := time.NewTicker(interval)
	defer ticker.Stop()
	for {
		if f, err := os.Open(path); err == nil {
			if _, err := f.Seek(offset, io.SeekStart); err == nil {
				data, _ := io.ReadAll(io.LimitReader(f, 1<<16))
				offset += int64(len(data))
				follower.feed(data)
			}
			f.Close()
		}
		select {
		case <-stop:
			return
		case <-ticker.C:
		}
	}
}
