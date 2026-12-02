package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"strings"
)

// headlessVM drives the same App methods as the GUI's VM-first journey, for
// managed deployments and the hosted E2E lane:
//
//	vm prepare -image REF -username NAME -password-stdin
//	vm promote
//	vm status
//
// prepare blocks until the preparation worker ends; promote exports the
// stopped system's boot inputs and arms a one-time native start.
func headlessVM(args []string) int {
	if len(args) == 0 {
		fmt.Fprintln(os.Stderr, "vm: expected prepare, promote or status")
		return 2
	}
	app := NewApp()
	app.SetEmitter(vmEventPrinter{os.Stderr})
	switch args[0] {
	case "prepare":
		return headlessVMPrepare(app, args[1:], os.Stdin)
	case "promote":
		if err := app.InstallPreviewForReal(InstallConfig{}); err != nil {
			fmt.Fprintf(os.Stderr, "vm promote: %v\n", err)
			return 1
		}
		return printVMState(app)
	case "status":
		return printVMState(app)
	}
	fmt.Fprintf(os.Stderr, "vm: unknown command %q\n", args[0])
	return 2
}

func headlessVMPrepare(app *App, args []string, stdin io.Reader) int {
	fs := newHeadlessFlagSet("vm prepare", os.Stderr)
	var cfg VMInstallConfig
	fs.StringVar(&cfg.ImageRef, "image", "", "bootc image reference (required)")
	fs.StringVar(&cfg.Username, "username", "", "Linux account name (required)")
	passwordStdin := fs.Bool("password-stdin", false, "read the password from one line of standard input (required)")
	if err := fs.Parse(args); err != nil {
		return 2
	}
	if !*passwordStdin {
		fmt.Fprintln(os.Stderr, "vm prepare: -password-stdin is required; a password is never taken from the command line")
		return 2
	}
	line, err := bufio.NewReader(stdin).ReadString('\n')
	if err != nil && err != io.EOF {
		fmt.Fprintln(os.Stderr, "vm prepare: cannot read the password")
		return 2
	}
	cfg.Password = strings.TrimRight(line, "\r\n")
	if err := app.PrepareVM(cfg); err != nil {
		fmt.Fprintf(os.Stderr, "vm prepare: %v\n", err)
		return 1
	}
	app.vmMu.Lock()
	done := app.vmPrepareDone
	app.vmMu.Unlock()
	if done != nil {
		<-done
	}
	return printVMState(app)
}

// printVMState prints the recorded state; success only for a prepared,
// released system.
func printVMState(app *App) int {
	state := app.GetVMState()
	data, err := json.Marshal(state)
	if err != nil {
		return 1
	}
	fmt.Println(string(data))
	if state.Phase == vmReady || state.Phase == vmStopped || state.Phase == vmRunning {
		return 0
	}
	return 1
}

type vmEventPrinter struct{ out io.Writer }

func (p vmEventPrinter) Emit(event string, data any) {
	if encoded, err := json.Marshal(data); err == nil {
		fmt.Fprintf(p.out, "%s %s\n", event, encoded)
	}
}
