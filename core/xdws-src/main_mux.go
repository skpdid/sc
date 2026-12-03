package main

import "log"

func main() {
	cfg := muxLoadConfig()
	log.Fatal(muxServe(cfg))
}
