package registry

import "testing"

func desc(digest, arch, variant string) Descriptor {
	d := Descriptor{Digest: digest}
	d.Platform = &struct {
		Architecture string `json:"architecture"`
		Variant      string `json:"variant"`
	}{arch, variant}
	return d
}

func TestPickPlatformMatchesTheEngine(t *testing.T) {
	plain := []Descriptor{desc("arm", "arm64", "v8"), desc("amd", "amd64", "")}
	variants := []Descriptor{desc("amd", "amd64", ""), desc("v2", "amd64", "v2")}
	for _, c := range []struct {
		list     []Descriptor
		platform string
		want     string
	}{
		{plain, "linux/amd64", "amd"},
		{plain, "linux/arm64", "arm"},
		{plain, "linux/amd64/v2", "amd"}, // a lone variantless amd64 serves v2
		{variants, "linux/amd64/v2", "v2"},
		{variants, "linux/amd64/v3", ""},
		{[]Descriptor{desc("v2", "amd64", "v2")}, "linux/amd64", ""},
	} {
		got := ""
		if d := PickPlatform(c.list, c.platform); d != nil {
			got = d.Digest
		}
		if got != c.want {
			t.Errorf("%s in %v: got %q, want %q", c.platform, c.list, got, c.want)
		}
	}
}
