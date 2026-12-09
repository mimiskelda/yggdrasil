package main

import (
	"strings"
	"testing"
)

func TestMessage(t *testing.T) {
	got := message()
	if !strings.HasPrefix(got, "uuid: ") || len(got) != len("uuid: ")+36 {
		t.Fatalf("message = %q", got)
	}
}
