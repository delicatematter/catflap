package main

import (
	"os"
	"os/exec"
	"strings"
	"syscall"
	"testing"
	"time"
)

// within fails the test if step does not finish in a second: a broken watch must not hang the suite.
func within(t *testing.T, what string, step func()) {
	t.Helper()
	done := make(chan struct{})
	go func() {
		step()
		close(done)
	}()
	select {
	case <-done:
	case <-time.After(time.Second):
		t.Fatalf("the watch did not %s", what)
	}
}

func TestWatchParentReturnsOnTheFirstTickAfterTheParentChanges(t *testing.T) {
	// Each parent() call takes the next value the test sends, so every step is in order.
	parents := make(chan int)
	tick := make(chan time.Time)
	done := make(chan struct{})
	go func() {
		watchParent(42, func() int { return <-parents }, tick)
		close(done)
	}()

	for range 2 {
		within(t, "take a tick", func() { tick <- time.Time{} })
		within(t, "read the parent", func() { parents <- 42 })
	}
	select {
	case <-done:
		t.Fatal("returned while the parent was the same")
	default:
	}

	within(t, "take a tick", func() { tick <- time.Time{} })
	within(t, "read the parent", func() { parents <- 1 })
	within(t, "return once the parent changed", func() { <-done })
}

// inChild runs the test named name in a new process with CATFLAP_CHILD set,
// and reports whether this process is that child. A lowered hard limit stays
// for the life of the process, so only a child may lower it.
func inChild(t *testing.T, name string) bool {
	if os.Getenv("CATFLAP_CHILD") == name {
		return true
	}
	cmd := exec.Command(os.Args[0], "-test.run=^"+name+"$", "-test.v")
	cmd.Env = append(os.Environ(), "CATFLAP_CHILD="+name)
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("%v\n%s", err, out)
	}
	if strings.Contains(string(out), "--- SKIP") {
		t.Skipf("%s", out)
	}
	return false
}

func TestCapOpenFilesSetsBothLimits(t *testing.T) {
	if !inChild(t, t.Name()) {
		return
	}
	var lim syscall.Rlimit
	if err := syscall.Getrlimit(syscall.RLIMIT_NOFILE, &lim); err != nil {
		t.Fatal(err)
	}
	if lim.Max < openFiles {
		t.Skipf("the hard limit here is %d, below %d", lim.Max, openFiles)
	}
	if err := capOpenFiles(openFiles); err != nil {
		t.Fatal(err)
	}
	if err := syscall.Getrlimit(syscall.RLIMIT_NOFILE, &lim); err != nil {
		t.Fatal(err)
	}
	if lim.Max != openFiles || lim.Cur != openFiles {
		t.Fatalf("soft %d, hard %d: want both %d", lim.Cur, lim.Max, openFiles)
	}
}

func TestCapOpenFilesFailsUnderALowerHardLimit(t *testing.T) {
	if !inChild(t, t.Name()) {
		return
	}
	var low syscall.Rlimit
	if err := syscall.Getrlimit(syscall.RLIMIT_NOFILE, &low); err != nil {
		t.Fatal(err)
	}
	low.Max = min(low.Max, openFiles-1)
	low.Cur = low.Max
	if err := syscall.Setrlimit(syscall.RLIMIT_NOFILE, &low); err != nil {
		t.Fatal(err)
	}
	if err := capOpenFiles(openFiles); err == nil {
		t.Fatal("no error under a hard limit below what the caps need")
	}
}
