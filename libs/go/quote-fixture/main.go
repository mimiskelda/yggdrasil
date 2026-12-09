package main

import (
	"fmt"

	greeting "github.com/mimiskelda/yggdrasil/libs/go/greeting-fixture"
	"rsc.io/quote/v3"
)

func message() string {
	return greeting.Line("quote", quote.HelloV3())
}

func main() {
	fmt.Println(message())
}
