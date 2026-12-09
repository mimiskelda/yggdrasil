package ids

import "testing"

func TestName(t *testing.T) {
	if got := Name("example.com"); len(got) != 36 {
		t.Fatalf("Name = %q", got)
	}
}
