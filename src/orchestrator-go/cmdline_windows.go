package main

import (
	"errors"
	"fmt"
	"os/exec"
	"strings"
)

func shellExe() string {
	for _, n := range []string{"pwsh.exe", "powershell.exe"} {
		if p, err := exec.LookPath(n); err == nil {
			return p
		}
	}
	return "powershell.exe"
}

// quoteDoubler doubles the characters PowerShell accepts as a single quote.
var quoteDoubler = strings.NewReplacer("'", "''", "\u2018", "\u2018\u2018", "\u2019", "\u2019\u2019",
	"\u201a", "\u201a\u201a", "\u201b", "\u201b\u201b")

// shellQuote quotes s as one PowerShell argument.
func shellQuote(s string) string { return "'" + quoteDoubler.Replace(s) + "'" }

// buildCommandLine renders spec as a PowerShell command line.
func buildCommandLine(spec launchSpec) (string, error) {
	cl := fmt.Sprintf(`"%s" -NoLogo`, shellExe())
	if spec.keepShell {
		cl += ` -NoExit`
	}
	if strings.ContainsRune(spec.claudeCmd, '"') {
		return "", errors.New("invalid claude command")
	}
	if spec.run {
		cl += ` -Command "` + spec.claudeCmd + spec.claudeArg + `"`
	}
	return cl, nil
}

// platformEnv adjusts the environment of a tab process; nothing to do on Windows.
func platformEnv(env []string) []string { return env }
