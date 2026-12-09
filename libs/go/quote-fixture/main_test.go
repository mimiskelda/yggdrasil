package main

import "testing"

func TestMessage(t *testing.T) {
	if got := message(); got != "quote: Hello, world." {
		t.Fatalf("message = %q", got)
	}
}
