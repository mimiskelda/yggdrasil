package shared

import (
	"fmt"
	"strings"
)

func Shout(text string) string {
	return strings.ToUpper(text)
}

func Sayf(format string, args ...any) string {
	return fmt.Sprintf(format, args...)
}
