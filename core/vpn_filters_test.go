package main

import (
	"github.com/dlclark/regexp2"
	"os/exec"
	"strings"
	"testing"
)

// Compare the importer with Mihomo's actual regex engine, including anchors.
func TestReserveNameFiltersKeepTheirMeaning(t *testing.T) {
	dart, err := exec.LookPath("dart")
	if err != nil {
		t.Skip("Dart SDK is needed for the cross-language filter test")
	}
	patterns := []string{`^US`, `(?i)^us|Germany$`, `[^A-Z]`, `\^literal`, `\AUS`, `(?<=^US )fast`, `(US) \1`, `RESERV`, `a.*z`, `^US$`}
	names := []string{"US", "US fast", "us slow", "Germany", "RESERV", "US US", "FR", "^literal", "abcaz", ""}
	for _, pattern := range patterns {
		output, err := exec.Command(dart, "--packages=../.dart_tool/package_config.json", "../test/fixtures/reserve_filter.dart", pattern).CombinedOutput()
		if err != nil {
			t.Fatalf("Dart filter transform failed: %v: %s", err, output)
		}
		original, err := regexp2.Compile(pattern, 0)
		if err != nil {
			t.Fatal(err)
		}
		imported, err := regexp2.Compile(strings.TrimSpace(string(output)), 0)
		if err != nil {
			t.Fatalf("Imported regex failed: %v: %s", err, output)
		}
		for _, name := range names {
			before, err := original.MatchString(name)
			if err != nil {
				t.Fatal(err)
			}
			after, err := imported.MatchString("RESERV / " + name)
			if err != nil {
				t.Fatal(err)
			}
			if before != after {
				t.Errorf("pattern %q name %q: original=%v imported=%v regex=%s", pattern, name, before, after, output)
			}
		}
	}
}
