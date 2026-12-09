package greeting

import "fmt"

func Line(name, text string) string {
	return fmt.Sprintf("%s: %s", name, text)
}
