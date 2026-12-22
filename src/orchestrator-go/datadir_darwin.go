package main

import "os"

// osDataDir is the per-user base for the data folder. ~/Library/Caches (what
// os.UserCacheDir returns) may be cleaned by the OS, so keys and configuration
// live in ~/Library/Application Support instead.
func osDataDir() (string, error) { return os.UserConfigDir() }

const dataDirHelp = "data directory (default: ~/Library/Application Support/mxLoreOrchestrator)"

// setupCodeEOL ends the line in setup-code.txt.
const setupCodeEOL = "\n"
