package main

import (
	"fmt"
	"os"
)

const version = "0.1.0"

func usage() {
	fmt.Fprintln(os.Stderr, "uso: arn-query installed | resolve PKG... | version")
}

func main() {
	if len(os.Args) < 2 {
		usage()
		os.Exit(2)
	}
	var err error
	switch os.Args[1] {
	case "installed":
		err = cmdInstalled(os.Stdout, localDBPath())
	case "resolve":
		err = cmdResolve(os.Stdout, os.Args[2:])
	case "version":
		fmt.Println(version)
	default:
		usage()
		os.Exit(2)
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "arn-query:", err)
		os.Exit(1)
	}
}
