package main

import (
	"fmt"

	"rsc.io/quote/v3"
)

func Greeting() string { return quote.HelloV3() }

func main() { fmt.Println(Greeting()) }
