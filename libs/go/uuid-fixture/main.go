package main

import (
	"fmt"

	"github.com/google/uuid"
	greeting "github.com/mimiskelda/yggdrasil/libs/go/greeting-fixture"
)

func message() string {
	id := uuid.NewSHA1(uuid.NameSpaceURL, []byte("https://github.com/mimiskelda/yggdrasil"))
	return greeting.Line("uuid", id.String())
}

func main() {
	fmt.Println(message())
}
