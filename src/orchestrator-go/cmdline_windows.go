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
