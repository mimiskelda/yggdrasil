package main

import (
	"testing"

	"example.com/greet"
)

func TestHello(t *testing.T) {
	if greet.Hello() == "" {
		t.Fatal("empty")
	}
}
