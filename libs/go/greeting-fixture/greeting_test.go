package greeting

import "testing"

func TestLine(t *testing.T) {
	if got := Line("quote", "hi"); got != "quote: hi" {
		t.Fatalf("Line = %q", got)
	}
}
