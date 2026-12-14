package run

import (
	"testing"

	"gitlab.com/koushamad/aviary/guest/linux/internal/proto"
)

func TestAgentEnvironmentPodmanSocket(t *testing.T) {
	u := proto.GuestUser{Name: "agent", UID: 1000, GID: 1000, Home: "/home/agent"}
	env := agentEnvironment(u, nil, "", false, false)
	if env["XDG_RUNTIME_DIR"] != "/run/user/1000" {
		t.Fatalf("XDG_RUNTIME_DIR = %q", env["XDG_RUNTIME_DIR"])
	}
	if env["DOCKER_HOST"] != "unix:///run/user/1000/podman/podman.sock" {
		t.Fatalf("DOCKER_HOST = %q", env["DOCKER_HOST"])
	}
	root := agentEnvironment(proto.GuestUser{Name: "root", Home: "/root"}, nil, "", false, false)
	if _, ok := root["DOCKER_HOST"]; ok {
		t.Fatal("root got DOCKER_HOST")
	}
	given := agentEnvironment(u, map[string]string{"DOCKER_HOST": "tcp://x:1"}, "", false, false)
	if given["DOCKER_HOST"] != "tcp://x:1" {
		t.Fatal("the run's own DOCKER_HOST was replaced")
	}
}
