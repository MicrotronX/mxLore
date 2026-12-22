package main

import "os"

// osDataDir is the per-user base for the data folder (%LOCALAPPDATA%).
func osDataDir() (string, error) { return os.UserCacheDir() }

const dataDirHelp = "data directory (default: %LOCALAPPDATA%\\mxLoreOrchestrator)"

// setupCodeEOL ends the line in setup-code.txt.
const setupCodeEOL = "\r\n"
