package quote

import "testing"

func TestHello(t *testing.T) {
	if got := Hello(); got != "HELLO, WORLD." {
		t.Fatalf("Hello = %q", got)
	}
}
