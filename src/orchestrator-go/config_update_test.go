package main

import (
	"errors"
	"os"
	"path/filepath"
	"testing"
)

func TestStoreUpdateLeavesConfigUntouchedOnFailure(t *testing.T) {
	s, err := LoadStore(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	if err := s.Update(func(c *Config) error {
		c.Projects = append(c.Projects, Project{ID: "a", Name: "a"})
		return nil
	}); err != nil {
		t.Fatal(err)
	}

	// fn error: nothing may leak.
	boom := errors.New("boom")
	if got := s.Update(func(c *Config) error {
		c.TOTPSecret = "z"
		c.Projects[0].Name = "x"
		return boom
	}); got != boom {
		t.Fatal(got)
	}

	// save failure: replace the data file with a non-empty directory.
	if err := os.Remove(s.path); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(s.path, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(s.path, "x"), []byte("x"), 0o600); err != nil {
		t.Fatal(err)
	}
	err = s.Update(func(c *Config) error {
		c.TOTPSecret = "secret"
		c.Projects[0].Name = "changed"
		c.Projects = append(c.Projects, Project{ID: "b"})
		return nil
	})
	if err == nil {
		t.Fatal("expected save failure")
	}
	s.View(func(c *Config) {
		if c.TOTPSecret != "" || len(c.Projects) != 1 || c.Projects[0].Name != "a" {
			t.Fatalf("config mutated: %+v", *c)
		}
	})
}
