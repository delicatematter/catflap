package main

import (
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
