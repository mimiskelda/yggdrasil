package quote

import (
	"example.com/workfixture/shared"
	"rsc.io/quote/v3"
)

func Hello() string {
	return shared.Shout(shared.Sayf("%s", quote.HelloV3()))
}
