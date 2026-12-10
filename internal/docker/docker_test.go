package docker

import "testing"

func TestRegistryHost(t *testing.T) {
	for in, want := range map[string]string{
		"https://123456789012.dkr.ecr.us-west-2.amazonaws.com": "123456789012.dkr.ecr.us-west-2.amazonaws.com",
		"http://localhost:5000":                                "localhost:5000",
		"123456789012.dkr.ecr.us-west-2.amazonaws.com":         "123456789012.dkr.ecr.us-west-2.amazonaws.com",
	} {
		if got := registryHost(in); got != want {
			t.Errorf("registryHost(%q) = %q, want %q", in, got, want)
		}
	}
}
