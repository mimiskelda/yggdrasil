package ids

import (
	"example.com/workfixture/shared"
	"github.com/google/uuid"
)

func Name(name string) string {
	return shared.Shout(uuid.NewSHA1(uuid.NameSpaceDNS, []byte(name)).String())
}
